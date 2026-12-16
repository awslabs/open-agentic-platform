// Agent ComponentDefinition with blue-green deployment and pluggable memory
import (
	"strconv"
	"strings"
	"encoding/json"
	"list"
	"regexp"
	"encoding/base64"
)

agent: {
	alias: ""
	annotations: {}
	attributes: workload: definition: {
		apiVersion: "argoproj.io/v1alpha1"
		kind:       "Rollout"
	}
	description: "Declarative agent with blue-green deployment and pluggable memory"
	labels: {}
	type: "component"
}

template: {
	// PLATFORM-OWNED isolation runtime. NOT a parameter: the leading underscore
	// makes this a CUE local, so it is structurally unreachable from a developer's
	// `properties` block. That is what enforces "the platform picks the VMM"
	// rather than a convention a caller could ignore.
	//
	// The value is a Helm placeholder substituted when Argo renders the
	// oam-agent-components chart, BEFORE KubeVela ever parses this CUE -- the same
	// mechanism .kiro/steering/oam-authoring.md §1 prescribes for region/account,
	// and the one agentcore-memory.cue and aws-service-identity.cue already use.
	// The chart's values.yaml carries the default (isolated-sandbox, which is AWS
	// Nitro Sandboxes); a per-cluster override sets global.sandboxRuntimeClass to
	// a Kata class (kata-clh / kata-qemu / kata-fc) through the
	// sandbox_runtime_class annotation on the cluster secret.
	//
	// Deliberate deviation from steering §1: that rule prescribes an OVERRIDABLE
	// default -- a starred placeholder disjoined with `string`. A local is
	// non-overridable on purpose, because the isolation class is a security
	// boundary, not a portability knob.
	//
	// DO NOT write a literal Helm action (a double-brace pair) inside a comment in
	// this file. `vela def render` copies these comments verbatim into the generated
	// ComponentDefinition, and Helm parses that whole file as a Go template before
	// KubeVela ever sees it -- so a brace pair whose contents are not a valid Go
	// template expression fails the render of the ENTIRE oam-agent-components chart
	// with `unexpected <.> in operand`, taking every component and trait with it,
	// not just this one. Describe the pattern in prose instead, as above.
	_sandboxRuntimeClass: "{{ .Values.global.sandboxRuntimeClass }}"

	// PLATFORM-OWNED confidential runtime, a CUE local for the same reason as the
	// one above. Separate from _sandboxRuntimeClass because the two are different
	// security boundaries rather than two spellings of one: confidential-sandbox
	// also encrypts the overlay, denies exec and stdin from the parent instance,
	// and measures the pod's Cedar policy into attestation register PCR17.
	//
	// EMPTY IS THE CORRECT VALUE on a cluster that cannot offer it -- a Kata
	// cluster has no confidential equivalent at all -- and the guard below then
	// rejects sandboxMode: confidential instead of substituting the isolated class.
	_confidentialSandboxRuntimeClass: "{{ .Values.global.confidentialSandboxRuntimeClass }}"


	// The class the pod actually selects: the trust model picks which platform
	// value is read. Written as an indexed list rather than two `if` blocks on one
	// field because the two branches would otherwise unify, and a cluster where
	// the isolated and confidential classes differ (every cluster) would render
	// bottom.
	_isolationClass: [
		if parameter.sandboxMode == "confidential" {_confidentialSandboxRuntimeClass},
		_sandboxRuntimeClass,
	][0]

	// PLATFORM-OWNED list of the RuntimeClass names that are AWS Nitro Sandboxes.
	// Same mechanism and same reasoning as the two class locals above: a Helm
	// placeholder substituted before KubeVela parses this CUE, and a local so no
	// Application can reach it.
	//
	// It exists because the Nitro-only fields below are silently IGNORED by a Kata
	// class rather than rejected by it. Checking the emitted class against this
	// list is what turns "the guarantee quietly does not apply" into a render
	// error. See the chart's values.yaml for the per-cluster annotation.
	_nitroSandboxRuntimeClasses: "{{ .Values.global.nitroSandboxRuntimeClasses }}"

	// Split and trimmed, dropping empties, so an empty or trailing-comma list
	// yields [] rather than [""] -- which would otherwise match an empty class.
	_nitroClasses: [
		for _c in strings.Split(_nitroSandboxRuntimeClasses, ",")
		if strings.TrimSpace(_c) != "" {strings.TrimSpace(_c)},
	]

	_isolationClassIsNitro: list.Contains(_nitroClasses, _isolationClass)

	// SHAPE CHECK on cedarPolicy. The value is base64 and opaque, so a wrong one
	// cannot be detected -- but a value that is not base64 at all can be, and
	// that is the one that actually happens: the placeholder from an example,
	// copied and never replaced. It renders, deploys, and the sandbox agent then
	// rejects the policy at pod start, with an error that says nothing about
	// which manifest supplied it.
	//
	// 64 characters is a floor, not a guess at the real length: a generated
	// policy is thousands of characters, so anything shorter is a stand-in.
	if parameter.cedarPolicy != "" && !regexp.Match("^[A-Za-z0-9+/]{64,}={0,2}$", parameter.cedarPolicy) {
		_cedarPolicyShape: "set" & "cedarPolicy does not look like a base64 Cedar policy. Expected 64+ characters of base64 (A-Z a-z 0-9 + /, optionally = padded) -- this looks like an unreplaced placeholder from an example. Generate the real value with scripts/nitro/gen-cedar-policy.sh, which prints it and the PCR17 your KMS key policy has to pin."
	}

	// SHAPE CHECK on an all-zero image digest. sha256:000...0 is a well-formed
	// digest that cannot exist, and it is in the confidential examples because
	// confidential mode wants a digest rather than a tag. Copied unchanged it is
	// an ImagePullBackOff several minutes after apply, nowhere near the cause.
	if regexp.Match("@sha256:0{64}$", parameter.image) {
		_imageDigestPlaceholder: "set" & "image ends in @sha256:000...0, which is the placeholder digest from the confidential examples, not a real one. Pin the digest you actually built: `skopeo inspect --format '{{.Digest}}' docker://<image:tag>` prints it, as do `crane digest` and (docker only) `docker buildx imagetools inspect`. Use the MANIFEST LIST digest, not a per-platform one -- `podman manifest inspect` prints the latter. Confidential mode wants a digest rather than a tag because the Cedar policy pins it, so a tag is not the fix either."
	}

	// FAIL CLOSED. If the platform never configured an isolation runtime and a
	// developer asks for one, emitting a pod with no runtimeClassName would
	// schedule an ordinary runc container: isolation requested, isolation not
	// delivered, and nothing anywhere reports a problem. Fail the render instead.
	//
	// This covers only the UNCONFIGURED-PLATFORM case. A class that is configured
	// but has no matching node cannot be caught here -- the OAM layer cannot read
	// node labels at render time -- and surfaces at runtime as Pending pods, which
	// leave the Rollout un-progressed and therefore not-Ready rather than
	// fake-green.
	//
	// A NAMED conflict, not a bare _|_, for the reason the confidential guard's
	// own comment below gives: KubeVela prints both sides of a failed
	// unification, so this form carries the remedy, where `_|_` reports only
	// "explicit error in source" and leaves the developer guessing which knob is
	// missing. It also gives scripts/test-isolation-matrix.sh a name to assert
	// on, so that row cannot pass on an unrelated rejection.
	if parameter.sandbox && parameter.sandboxMode == "isolated" && _sandboxRuntimeClass == "" {
		_isolationRuntimeRequired: "set" & "sandbox: true requires global.sandboxRuntimeClass on the oam-agent-components chart (cluster-secret annotation sandbox_runtime_class). This cluster has no isolation runtime configured, and rendering without one would hand out an ordinary shared-kernel pod while the Application asked for a sandbox. Configure a class, or remove sandbox: true."
	}

	// Same fail-closed rule for the confidential model, with its own message
	// because the remedy is different: this cluster may well have a working
	// isolated class and still be unable to offer confidential (any Kata cluster
	// is). Substituting the isolated class here would be the worst outcome
	// available -- the Application would deploy, the pod would run, and the
	// confidentiality the developer asked for would simply not exist.
	//
	// The two strings conflict on purpose. KubeVela prints both sides of a failed
	// unification, so the error carries the explanation; a bare _|_ reports only
	// "explicit error in source" and leaves the developer guessing which of the
	// two classes is missing.
	if parameter.sandbox && parameter.sandboxMode == "confidential" && _confidentialSandboxRuntimeClass == "" {
		_confidentialAvailable: "set" & "sandboxMode: confidential needs global.confidentialSandboxRuntimeClass on the oam-agent-components chart (cluster-secret annotation confidential_sandbox_runtime_class). This cluster offers no confidential isolation runtime: Kata has no equivalent, and EKS Nitro Sandboxes need Kubernetes 1.36+. Use sandboxMode: isolated, or deploy to a cluster that has it."
	}

	// FAIL CLOSED on the NITRO-ONLY fields when the class is not a Nitro class.
	// Same reasoning as sandbox.cue: a Kata class admits a pod carrying a Cedar
	// policy annotation and never reads it, so the agent would render, deploy and
	// report itself as policy-constrained while admitting any container and
	// attesting nothing. `type: agent` has no networkIsolated, so there are two
	// cases here rather than three.
	// Narrowed to NON-confidential modes on purpose. Confidential REQUIRES a
	// cedarPolicy, so on a non-Nitro confidential class both this guard and the
	// one below would fire -- and KubeVela reports only the first conflict it
	// reaches, which would hand the developer "remove cedarPolicy" when the real
	// remedy is "this class cannot do confidential at all". Let the more specific
	// guard own that case.
	if parameter.sandbox && !_isolationClassIsNitro && parameter.sandboxMode != "confidential" && parameter.cedarPolicy != "" {
		_cedarPolicyNeedsNitro: "set" & "cedarPolicy requires an AWS Nitro Sandboxes runtime class, and this cluster's class for sandboxMode: \(parameter.sandboxMode) is not one of global.nitroSandboxRuntimeClasses. The policy is enforced by the Nitro sandbox agent and measured into PCR17; a Kata class ignores the annotation, so the pod would admit any container and attest nothing. Run this agent on a Nitro class, or remove cedarPolicy."
	}

	// The per-pod throttles are Nitro annotations too, and they fail the same way
	// everything else in sandbox.amazonaws.com/ does on Kata: the annotation is
	// accepted, ignored, and the developer believes a limit is in force that is
	// not. Same gate, same reason as cedarPolicy above.
	//
	// Both in ONE guard with one message. They are the same mistake -- "I asked
	// for a Nitro-only knob on a class that is not Nitro" -- and a developer who
	// set both would otherwise fix one, re-render, and be told about the other.
	if parameter.sandbox && !_isolationClassIsNitro && (parameter.sandboxConntrackLimit != _|_ || parameter.sandboxDnsQueriesPerSecond != _|_) {
		_throttlesNeedNitro: "set" & "sandboxConntrackLimit and sandboxDnsQueriesPerSecond require an AWS Nitro Sandboxes runtime class, and this cluster's class for sandboxMode: \(parameter.sandboxMode) is not one of global.nitroSandboxRuntimeClasses. They render as sandbox.amazonaws.com/conntrack-limit and .../dns-packets-per-second, which a Kata class accepts and ignores -- so the limit you asked for would not exist and nothing would say so. Remove them, or run this agent on a Nitro class."
	}

	// The per-pod throttles are Nitro annotations too, and they fail the same way
	// everything else in sandbox.amazonaws.com/ does on Kata: the annotation is
	// accepted, ignored, and the developer believes a limit is in force that is
	// not. Same gate, same reason as cedarPolicy above.
	//
	// Both in ONE guard with one message. They are the same mistake -- "I asked
	// for a Nitro-only knob on a class that is not Nitro" -- and a developer who
	// set both would otherwise fix one, re-render, and be told about the other.
	if parameter.sandbox && !_isolationClassIsNitro && (parameter.sandboxConntrackLimit != _|_ || parameter.sandboxDnsQueriesPerSecond != _|_) {
		_throttlesNeedNitro: "set" & "sandboxConntrackLimit and sandboxDnsQueriesPerSecond require an AWS Nitro Sandboxes runtime class, and this cluster's class for sandboxMode: \(parameter.sandboxMode) is not one of global.nitroSandboxRuntimeClasses. They render as sandbox.amazonaws.com/conntrack-limit and .../dns-packets-per-second, which a Kata class accepts and ignores -- so the limit you asked for would not exist and nothing would say so. Remove them, or run this agent on a Nitro class."
	}

	// Reachable only by pointing confidential_sandbox_runtime_class at a non-Nitro
	// class; the empty-class guard above covers the ordinary Kata-only cluster.
	if parameter.sandbox && parameter.sandboxMode == "confidential" && !_isolationClassIsNitro {
		_confidentialNeedsNitro: "set" & "sandboxMode: confidential requires an AWS Nitro Sandboxes runtime class, and this cluster's global.confidentialSandboxRuntimeClass is not one of global.nitroSandboxRuntimeClasses. Kata has no confidential equivalent: no attestation document, nothing measuring the Cedar policy into PCR17, and the parent instance can read guest memory. Point confidential_sandbox_runtime_class at a Nitro class, or use sandboxMode: isolated."
	}

	// FAIL CLOSED on confidential WITHOUT a Cedar policy, which is the subtlest
	// way to end up with a pod that is confidential in name only.
	//
	// A sandbox with no policy annotation falls back to a PERMISSIVE built-in
	// default: every container admitted, and exec, stdin and process listing all
	// allowed from the parent instance. The memory boundary would still hold, so
	// the pod runs and looks right, while the node operator this mode exists to
	// defend against can read the workload's data by exec'ing into it. Nothing
	// anywhere would report a problem -- the same silent shape as an unconfigured
	// runtime class, and the reason that case already fails closed.
	//
	// It also makes attestation meaningless: PCR17 measures the policy, so with
	// no policy there is nothing for a KMS key policy to pin.
	//
	// Generate it from the FINAL rendered pod spec with
	// scripts/nitro/gen-cedar-policy.sh, and regenerate whenever a pinned field
	// changes -- including a new image digest.
	if parameter.sandbox && parameter.sandboxMode == "confidential" && parameter.cedarPolicy == "" {
		_cedarPolicyRequired: "set" & "sandboxMode: confidential requires cedarPolicy: a base64 Cedar policy generated from this agent's rendered pod spec. The Nitro runtime ENFORCES DEFAULT-DENY: with no policy annotation containerd refuses to create the sandbox (verified on a live node -- 'confidential-sandbox requires the sandbox.amazonaws.com/policy annotation; a policy is required in confidential mode'), so the pod never starts and loops in ContainerCreating with the reason buried in kubelet events. This guard turns that into an immediate error here. Generate it with scripts/nitro/gen-cedar-policy.sh, or use sandboxMode: isolated."
	}

	// FAIL CLOSED when an isolation-only field is set WITHOUT sandbox: true.
	//
	// Every guard and every emission above is gated on `parameter.sandbox &&`, so
	// `sandboxMode: confidential` + `cedarPolicy` with sandbox absent rendered a
	// perfectly ordinary Rollout: no runtimeClassName, no
	// sandbox.amazonaws.com/policy annotation, no hardened securityContext --
	// and no error. That is the worst shape available: the developer asked for
	// the strongest trust model on the platform and got a plain shared-kernel
	// pod, with a manifest that reads as though they had it.
	//
	// These fields have no meaning without a hardware boundary, so asking for
	// one without it is a mistake rather than a default to be filled in.
	if !parameter.sandbox && parameter.sandboxMode != "isolated" {
		_sandboxModeNeedsSandbox: "set" & "sandboxMode is only meaningful with sandbox: true -- it selects WHO is inside the hardware boundary, so there must be a boundary. Without sandbox: true this renders an ordinary shared-kernel pod with no runtimeClassName and no attestation, which is the opposite of what sandboxMode: confidential asks for. Add sandbox: true, or remove sandboxMode."
	}
	if !parameter.sandbox && parameter.cedarPolicy != "" {
		_cedarPolicyNeedsSandbox: "set" & "cedarPolicy is only meaningful with sandbox: true: it is applied as the sandbox.amazonaws.com/policy annotation, which only a Nitro sandbox reads. Without sandbox: true the policy is silently dropped and the pod runs unconstrained. Add sandbox: true, or remove cedarPolicy."
	}




	// Build memory env vars from config
	let _memoryEnv = [
		if parameter.memory != _|_ {
			{
				name:  "MEMORY_PROVIDER"
				value: parameter.memory.provider
			}
		},
		if parameter.memory != _|_ && parameter.memory.config != _|_ {
			{
				name:  "MEMORY_CONFIG"
				value: json.Marshal(parameter.memory.config)
			}
		},
	]

	// HARNESS (optional). Declared here, not next to the declaration ConfigMap,
	// because the Rollout and the outputs both read it. A disabled block behaves
	// like an absent one.
	_harnessEnabled: *false | bool
	if parameter.harness != _|_ {
		_harnessEnabled: parameter.harness.enabled
	}
	// Where the analysis runs and whether it may fail the rollout:
	//   gate                                -> prePromotionAnalysis, no dryRun:
	//                                          a run below the threshold, or with
	//                                          no verdict, aborts the revision
	//   report, autoPromotionEnabled        -> postPromotionAnalysis + dryRun:
	//                                          scored after promotion, never delays it
	//   report, not autoPromotionEnabled    -> prePromotionAnalysis + dryRun:
	//                                          the preview waits for a person while the
	//                                          score is recorded
	// dryRun is what keeps a report-mode result from changing the rollout.
	_harnessMode: *"report" | "gate"
	if _harnessEnabled {
		_harnessMode: parameter.harness.mode
	}
	_harnessPre: _harnessMode == "gate" || !parameter.autoPromotionEnabled
	// Whether this cluster runs the agent harness (the agent-evaluation chart's
	// harness.enabled). A platform value substituted as text, compared as a
	// string, never as a bool: a Helm string "false" is truthy.
	_harnessPlatform: "{{ .Values.global.agentEvaluation.harnessEnabled }}"
	// FAIL CLOSED, the same way as the sandbox-operator guard: a gate on a
	// cluster without the harness has no verdict endpoint, so every revision of
	// the agent would abort after a few polls. A named conflict so the message
	// carries the remedy. Report mode is not blocked: it only loses its score.
	if _harnessEnabled && _harnessMode == "gate" && _harnessPlatform != "true" {
		_harnessPlatformRequired: "set" & "harness.mode: gate needs the agent harness on this cluster: agent_evaluation: true and agent_harness: true in the environment enabled-addons.yaml (the enable_agent_evaluation and enable_agent_harness cluster-secret labels, which set global.agentEvaluation.harnessEnabled). Without it every revision of this agent aborts after a few polls. Use mode: report, or enable the harness on this cluster."
	}
	// GUARDRAILS (optional). Declared here, not next to the parameter, because the
	// Rollout env and the checks below both read it. An absent block behaves like
	// enabled: false outside a required namespace, so an Application that never
	// mentions guardrails renders what it rendered before. In a required namespace an
	// absent block means on, at the namespace minimum profile (_gMinimum below). Only
	// an explicit enabled: false is rejected there.
	_gEnabled: bool
	if parameter.guardrails != _|_ {
		_gEnabled: parameter.guardrails.enabled
	}
	if parameter.guardrails == _|_ {
		_gEnabled: len(_gRequiredHere) > 0
	}
	// The profile in use: the block's own, else the minimum for the namespace.
	_gProfile: string
	if parameter.guardrails != _|_ {
		_gProfile: parameter.guardrails.profile
	}
	if parameter.guardrails == _|_ {
		_gProfile: _gMinimum
	}
	// Platform policy, substituted as text like the harness switch above. The order
	// and the required namespaces arrive as comma separated strings and are split here,
	// the same way extraIngressNamespaces is below. A Helm string "false" is truthy, so
	// the platform switch is compared as a string.
	_gPlatform: "{{ .Values.global.guardrails.enabled }}"
	_gOrder: [for p in strings.Split("{{ .Values.global.guardrails.order }}", ",") if strings.TrimSpace(p) != "" {strings.TrimSpace(p)}]
	_gDefault: "{{ .Values.global.guardrails.defaultProfile }}"
	// The text the gateway returns on a refusal (agent-gateway guardrails.rejectMessage,
	// the same registry value). The agent matches it to tag the trace. It is free text,
	// so Helm base64-encodes it before it is substituted here and CUE decodes it: a
	// quote, backslash or newline in the message cannot end the CUE string or add fields.
	_gRejectMessage: "\(base64.Decode(null, "{{ .Values.global.guardrails.rejectMessage | b64enc }}"))"
	_gRequired: [for pair in strings.Split("{{ .Values.global.guardrails.requiredNamespaces }}", ",") if strings.TrimSpace(pair) != "" {
		let kv = strings.Split(strings.TrimSpace(pair), "=")
		{ns: strings.TrimSpace(kv[0]), profile: strings.TrimSpace(kv[1])}
	}]
	_gRequiredHere: [for r in _gRequired if r.ns == context.namespace {r.profile}]
	// The minimum profile for this namespace: its own entry, else the platform default.
	_gMinimum: list.Concat([_gRequiredHere, [_gDefault]])[0]
	// FAIL CLOSED, like the harness check: guardrails on a cluster without the
	// guardrail routes would send every model call to a route that does not exist.
	if _gEnabled && _gPlatform != "true" {
		_guardrailsPlatformRequired: "set" & "guardrails.enabled: true needs agent guardrails on this cluster: agent_guardrails: true in the environment enabled-addons.yaml, with agent_gateway and agent_core (the enable_agent_guardrails, enable_agent_gateway and enable_agent_core cluster-secret labels, which set global.guardrails.enabled). Without it the agent's model calls have no route. Remove the guardrails block or enable guardrails on this cluster."
	}
	// In a required namespace an absent block is on at the minimum profile. An
	// explicit enabled: false is rejected.
	if parameter.guardrails != _|_ && !_gEnabled && len(_gRequiredHere) > 0 {
		_guardrailsRequired: "set" & "namespace \(context.namespace) requires guardrails (minimum profile \(_gRequiredHere[0])): guardrails.enabled: false is rejected here. Remove the guardrails block to get the minimum profile, or set guardrails: {enabled: true, profile: \(_gRequiredHere[0])} or a stronger profile."
	}
	if _gEnabled {
		// The guarded route and its token are platform env. parameter.env renders after
		// them and Kubernetes keeps the last entry of a name, so a developer entry of
		// the same name would take the agent off the guard. Rejected, not dropped, so
		// the developer learns why their value is not used.
		_gReservedEnv: ["LLM_GATEWAY_URL", "LLM_GATEWAY_AUTH_MODE", "WORKLOAD_TOKEN_PATH", "GUARDRAIL_REJECT_MESSAGE"]
		_gEnvOverrides: [for e in parameter.env if list.Contains(_gReservedEnv, e.name) {e.name}]
		if len(_gEnvOverrides) > 0 {
			_guardrailsReservedEnv: "set" & "env \(strings.Join(_gEnvOverrides, ", ")) is set by the platform when guardrails are on (it routes model calls through the guardrail route and its token, and GUARDRAIL_REJECT_MESSAGE is how the agent recognises a refusal to tag the trace) and cannot be set in env. Remove \(strings.Join(_gEnvOverrides, ", ")) from env."
		}
		if !list.Contains(_gOrder, _gProfile) {
			_guardrailsUnknownProfile: "set" & "guardrails.profile \(_gProfile) is not a profile on this platform. Known profiles, weakest first: \(strings.Join(_gOrder, ", "))."
		}
		if !list.Contains(_gOrder, _gMinimum) {
			_guardrailsMinimumUnknown: "set" & "the platform minimum profile \(_gMinimum) for namespace \(context.namespace) is not in the profile order \(strings.Join(_gOrder, ", ")): fix global.guardrails.defaultProfile and requiredNamespaces."
		}
		if list.Contains(_gOrder, _gProfile) && list.Contains(_gOrder, _gMinimum) {
			// Profile position in the order: weakest is 0.
			_gRank: {for i, p in _gOrder {"\(p)": i}}
			if _gRank[_gProfile] < _gRank[_gMinimum] {
				_guardrailsBelowMinimum: "set" & "guardrails.profile \(_gProfile) is below the minimum \(_gMinimum) for namespace \(context.namespace). A profile can be raised, not lowered: use \(_gMinimum) or stronger (order: \(strings.Join(_gOrder, " < ")))."
			}
		}
	}
	// The model endpoint. With guardrails on it is the profile's route on the agent
	// gateway and modelConfig.llmGatewayUrl is ignored: the URL is not a developer
	// override, because it is what routes the call through the guard. Off, it is the
	// developer's modelConfig value, as before.
	_llmUrl: [
		if _gEnabled {
			"http://agentgateway-proxy.{{ .Values.global.agentGateway.namespace }}.svc.cluster.local:8080/llm/" + _gProfile + "/v1"
		},
		parameter.modelConfig.llmGatewayUrl,
	][0]
	_harnessAnalysis: {
		templates: [{templateName: context.name + "-harness"}]
		analysisRunMetadata: labels: "harness.oap.io/agent": context.name
		args: [
			{name: "agent", valueFrom: fieldRef: fieldPath: "metadata.name"},
			{name: "namespace", valueFrom: fieldRef: fieldPath: "metadata.namespace"},
			{name: "revision", valueFrom: fieldRef: fieldPath: "metadata.annotations['rollout.argoproj.io/revision']"},
			{name: "hash", valueFrom: podTemplateHashValue: "Latest"},
		]
	}
	output: {
		apiVersion: "argoproj.io/v1alpha1"
		kind:       "Rollout"
		metadata: {
			name:      context.name
			namespace: context.namespace
			labels: {
				"app.kubernetes.io/name":      context.name
				"app.kubernetes.io/component": "ai-agent"
			}
		}
		spec: {
			// Only set replicas when asked, so an hpa/cpuscaler trait can own the count
			// without KubeVela reconciling it back and flapping.
			if parameter.replicas != _|_ {
				replicas: parameter.replicas
			}
			strategy: blueGreen: {
				activeService:        context.name + "-stable"
				previewService:       context.name + "-preview"
				autoPromotionEnabled: parameter.autoPromotionEnabled
				// Gate: no automatic timer. Whether it can promote a revision before
				// the pre-promotion run ends is not verified (design P1), so a gate
				// agent never sets it and promotion waits for the analysis.
				if parameter.autoPromotionSeconds != _|_ && _harnessMode != "gate" {
					autoPromotionSeconds: parameter.autoPromotionSeconds
				}
				if _harnessEnabled && _harnessPre {
					prePromotionAnalysis: _harnessAnalysis
				}
				if _harnessEnabled && !_harnessPre {
					postPromotionAnalysis: _harnessAnalysis
				}
				if parameter.scaleDownDelaySeconds != _|_ {
					scaleDownDelaySeconds: parameter.scaleDownDelaySeconds
				}
				// Gate: an aborted preview gets no scale-down deadline. Argo Rollouts
				// v1.9 fast-tracks any ReplicaSet that carries one
				// (rollout/bluegreen.go isBlueGreenFastTracked), and the active
				// Service then switches to it without checking the pre-promotion
				// analysis (rollout/service.go reconcileActiveService). With the
				// default 30 s, a retry within that window promoted a failed or
				// unscored revision with no new AnalysisRun. 0 closes that path; the
				// cost is that an aborted preview stays scaled up until the next
				// revision replaces it.
				if _harnessEnabled && _harnessMode == "gate" {
					abortScaleDownDelaySeconds: 0
				}
			}
			selector: matchLabels: {
				"app.kubernetes.io/name": context.name
			}
			template: {
				metadata: {
					labels: {
						"app.kubernetes.io/name": context.name
					}

					// Nitro Sandbox pod annotations. They belong on the POD TEMPLATE,
					// never on the Rollout's own metadata: Kubernetes does not copy a
					// controller's annotations into the pods it creates, so a
					// sandbox.amazonaws.com/ key placed there is accepted and then
					// silently ignored. The EKS user guide calls this out for
					// Deployments; a Rollout has the same shape.
					//
					// Emitted only when a policy is supplied, so an isolated agent's
					// output is unchanged. The Cedar policy is OPTIONAL in isolated mode
					// (the Nitro runtime refuses to create the sandbox at all (default-deny, verified on a live node).
					//
					// Attaching it does NOT invalidate the policy it carries: a
					// confidential policy pins container admission fields -- image
					// digest, args, env, mounts, capabilities, security settings -- not
					// pod annotations, so a policy generated from the rendered pod
					// template still matches the pod the annotation lands on.
					if parameter.sandbox && parameter.cedarPolicy != "" {
						annotations: "sandbox.amazonaws.com/policy": parameter.cedarPolicy
					}

					// Per-pod shared-resource throttles. A Nitro Sandbox gets a
					// default budget for the node resources every sandbox shares,
					// and an agent is an unusually heavy consumer of two of them:
					// it holds outbound connections to the model gateway and to
					// every MCP server it is wired to, and it resolves those names
					// repeatedly. The defaults (4096 simultaneous outbound
					// connections per IP family; 100 DNS queries per second) are
					// generous, but they are per POD and invisible -- exceeding
					// them shows up as dropped connections and resolution
					// failures inside the guest, not as a Kubernetes event. These
					// are the dials, declared so a fan-out agent does not have to
					// leave the abstraction to reach them.
					//
					// Nitro-specific, and harmless on Kata: an unknown annotation
					// is ignored, so the same Application stays portable.
					if parameter.sandbox && parameter.sandboxConntrackLimit != _|_ {
						annotations: "sandbox.amazonaws.com/conntrack-limit": "\(parameter.sandboxConntrackLimit)"
					}
					if parameter.sandbox && parameter.sandboxDnsQueriesPerSecond != _|_ {
						annotations: "sandbox.amazonaws.com/dns-packets-per-second": "\(parameter.sandboxDnsQueriesPerSecond)"
					}
				}
				spec: {
					serviceAccountName: context.name

					// Isolation: this single field is the whole node-placement
					// mechanism. Kubernetes' built-in RuntimeClass admission
					// controller force-merges the class's scheduling.nodeSelector
					// and scheduling.tolerations onto the pod, and applies its
					// overhead.podFixed for scheduling and kubelet accounting --
					// so nothing here needs to know about the sandbox node pool,
					// its taint, or the microVM's memory cost. That holds for both
					// runtimes: the Nitro classes carry
					// eks.amazonaws.com/nitro-sandbox as their nodeSelector and
					// charge memory plus one nitro-sandbox slot as overhead, the Kata
					// classes carry katacontainers.io/kata-runtime and a matching
					// toleration, and this pod spec names neither.
					if parameter.sandbox {
						runtimeClassName: _isolationClass
					}

					// enableServiceLinks: false is REQUIRED on the confidential path,
					// not hardening. The real generator
					// (eks-nitro-sandbox-genpolicy --profile confidential) refuses a
					// manifest that leaves it unset:
					//   "manifest does not set enableServiceLinks: false ... break
					//    exact env matching"
					// because the kubelet injects a <SVC>_PORT variable per Service in
					// the namespace, so the env set the policy pins is not knowable at
					// generation time. Without this, gen-cedar-policy.sh --profile
					// confidential exits 1 for every rendered pod, and the only way
					// past it is --allow-additional-env, which is exactly the env
					// pinning confidential mode is for.
					if parameter.sandbox && parameter.sandboxMode == "confidential" {
						enableServiceLinks: false
					}

					containers: [{
						name:  context.name
						image: parameter.image
						// Auto-instrument for tracing. This lived only in the generated YAML,
						// so every regeneration silently deleted it and broke tracing
						// (issue #50). It belongs in the image via AGENT_OBSERVABILITY_ENABLED
						// rather than a hardcoded Python command, but until then it lives here,
						// where regeneration preserves it.
						if parameter.observability.mode == "decentralized" {
							command: ["opentelemetry-instrument", "python", "-m", "app.main"]
						}
						ports: [{
							name:          "a2a"
							containerPort: 8083
							protocol:      "TCP"
						}]
						env: list.Concat([[
							{name: "AGENT_NAME", value: context.name},
							{name: "AGENT_DESCRIPTION", value: parameter.description},
							{name: "MODEL_ID", value: parameter.modelConfig.modelId},
							if parameter.modelConfig.temperature != _|_ {
								{name: "MODEL_TEMPERATURE", value: "\(parameter.modelConfig.temperature)"}
							},
							{name: "SYSTEM_PROMPT", value: parameter.systemMessage},
							{name: "PORT", value: "8083"},
							{name: "LLM_GATEWAY_URL", value: _llmUrl},
							{name: "LLM_GATEWAY_API_KEY", value: parameter.modelConfig.llmGatewayApiKey},
							// With guardrails on the model route is behind the gateway's JWT policy, so
							// the image sends its projected agentgateway token as the bearer
							// (LLM_GATEWAY_AUTH_MODE) and re-reads the file as the kubelet rotates it.
							// Same names, path and value as the gateway-identity trait, so an
							// Application that also carries the trait merges to one entry each.
							if _gEnabled {
								{name: "WORKLOAD_TOKEN_PATH", value: "/var/run/secrets/agentgateway/token"}
							},
							if _gEnabled {
								{name: "LLM_GATEWAY_AUTH_MODE", value: "workload-token"}
							},
							// The gateway's reject text, so the agent can tell a guardrail refusal from
							// any other 403 and keep the violation tag. One platform value feeds the
							// gateway and this env, so they cannot differ.
							if _gEnabled {
								{name: "GUARDRAIL_REJECT_MESSAGE", value: _gRejectMessage}
							},
							// The agent gateway the image calls for MCP servers and sub-agents. From the
							// same platform value as the NetworkPolicy below, so moving the gateway moves both.
							{name: "GATEWAY_URL", value: "http://agentgateway-proxy.{{ .Values.global.agentGateway.namespace }}.svc.cluster.local:8080"},
							// Platform-owned, not a parameter. "false": the agent presents its OWN ServiceAccount
							// identity to MCP servers, which mcpAccess grants match on. "true": it forwards the
							// user's token (main's behaviour, the passthrough the MCP spec forbids).
							{name: "PROPAGATE_CALLER_TOKEN", value: "{{ .Values.global.agentIdentity.propagateCallerToken }}"},
							// Platform-owned, not parameters: together these scope the agent's
							// Langfuse trace tag to one cluster, as agent:<cluster>/<ns>/<name>.
							// Every cluster's traces land in the one hub Langfuse project, so
							// without the cluster the same Application on dev and prod would
							// share a tag -- one evaluation rule would match both, and their
							// scores would be one indistinguishable series.
							// The agent is not told its own namespace otherwise, and the tag
							// needs it.
							//
							// TWO SHAPES, because in confidential mode this one value
							// decided whether the Application was portable at all.
							//
							// A confidential Cedar policy pins the container's
							// environment, and this is the ONLY cluster-dependent field
							// in the rendered pod template -- measured, not assumed:
							// rendering the same confidential Application against two
							// clusters differs in exactly this one line and nothing else
							// (scripts/test-isolation-features.sh, row F11). So with the
							// literal below, one Application's policy was valid on the
							// cluster it was generated against and wrong on every other,
							// which steering §1 forbids and which made hub-and-spoke
							// impossible for confidential agents.
							//
							// Taking it from a ConfigMap the component itself emits makes
							// the POD TEMPLATE identical on every cluster -- the reference
							// is the same string everywhere -- while the differing value
							// lives in an object the policy does not pin. The agent still
							// reads CLUSTER_NAME from its environment and nothing about
							// the trace tag changes.
							//
							// What this gives up: a compromised parent instance could
							// alter that ConfigMap and change the cluster recorded in the
							// trace tag. That is trace mislabelling, not a confidentiality
							// break -- the alternative was pinning NO environment at all,
							// which would have unpinned LLM_GATEWAY_URL and the Langfuse
							// keys too.
							//
							// Non-confidential agents keep the literal, so their rendered
							// output stays byte-identical to before this feature existed.
							if parameter.sandboxMode != "confidential" {
								{name: "CLUSTER_NAME", value: "{{ .Values.global.clusterName }}"}
							},
							if parameter.sandboxMode == "confidential" {
								{
									name: "CLUSTER_NAME"
									valueFrom: configMapKeyRef: {
										name: context.name + "-cluster-info"
										key:  "clusterName"
									}
								}
							},
							{name: "AGENT_NAMESPACE", value: context.namespace},
							// Observability env vars — mode-dependent
							{name: "OTEL_SERVICE_NAME", value: context.name},
							{name: "OTEL_TRACES_EXPORTER", value: "otlp"},
							if parameter.observability.mode == "centralized" {
								{name: "OTEL_EXPORTER_OTLP_ENDPOINT", value: "http://otel-collector.otel.svc.cluster.local:4318"}
							},
							if parameter.observability.mode == "decentralized" {
								{name: "OTEL_PYTHON_DISTRO", value: "aws_distro"}
							},
							if parameter.observability.mode == "decentralized" {
								{name: "OTEL_PYTHON_CONFIGURATOR", value: "aws_configurator"}
							},
							if parameter.observability.mode == "decentralized" {
								{name: "OTEL_EXPORTER_OTLP_PROTOCOL", value: "http/protobuf"}
							},
							if parameter.observability.mode == "decentralized" {
								{name: "OTEL_RESOURCE_ATTRIBUTES", value: "service.name=" + context.name}
							},
							if parameter.observability.mode == "decentralized" {
								{name: "AGENT_OBSERVABILITY_ENABLED", value: "true"}
							},
							// Langfuse: direct OTLP from agent (Strands StrandsTelemetry)
							{name: "LANGFUSE_PUBLIC_KEY", value: parameter.langfuse.publicKey},
							{name: "LANGFUSE_SECRET_KEY", value: parameter.langfuse.secretKey},
							{name: "LANGFUSE_BASE_URL", value: parameter.langfuse.baseUrl},
						], _memoryEnv, [
							if len(parameter.mcpServers) > 0 {
								{
									name:  "MCP_SERVER_NAMES"
									value: strings.Join([for s in parameter.mcpServers {s.name}], ",")
								}
							},
							if len(parameter.agents) > 0 {
								{
									name:  "A2A_AGENT_NAMES"
									value: strings.Join([for a in parameter.agents {a.name}], ",")
								}
							},
							for e in parameter.env {e},
						]])
						if _gEnabled {
							volumeMounts: [{
								name:      "agentgateway-token"
								mountPath: "/var/run/secrets/agentgateway"
								readOnly:  true
							}]
						}
						livenessProbe: {
							httpGet: {
								path: "/health"
								port: 8083
							}
							initialDelaySeconds: 10
							periodSeconds:       30
						}
						readinessProbe: {
							httpGet: {
								path: "/ready"
								port: 8083
							}
							initialDelaySeconds: 5
							periodSeconds:       10
							// /ready connects any not-yet-connected MCP server
							// (blocking, in a worker thread), so allow headroom.
							timeoutSeconds: 10
						}
						if parameter.resources != _|_ {
							resources: parameter.resources
						}

						// The microVM constrains what a compromised agent reaches on
						// the HOST; it does nothing about privileges inside the guest.
						// agent-sandbox-operator/values.yaml is explicit that the coder
						// sandboxes get their isolation from "the Kata micro-VM boundary
						// plus the restricted securityContext baked into the
						// SandboxTemplate pod spec" -- this component uses no
						// SandboxTemplate, so it supplies that second half itself.
						// Without this, sandbox: true would wrap a root container with
						// full capabilities in a VM and call it isolated.
						//
						// readOnlyRootFilesystem is deliberately NOT set: agent images
						// write to /tmp (model SDK caches, OTel buffers, Python
						// bytecode), so enabling it needs an emptyDir mount and
						// per-image verification. Tracked as a follow-up.
						//
						// runAsUser is REQUIRED here, not optional hardening.
						// runAsNonRoot does not ask "is the image non-root"; it asks the
						// kubelet to PROVE the user is non-root, and the kubelet cannot
						// prove that from a non-numeric `USER`. So an image that is
						// already non-root still fails to start with
						//   container has runAsNonRoot and image has non-numeric user
						//   (appuser), cannot verify user is non-root
						// This is not a corner case: the default image for this very
						// component (public.ecr.aws/z0a4o2j5/strands-agent) declares
						// `USER appuser`, so without an explicit numeric UID `sandbox: true`
						// could not start the platform's OWN default agent.
						//
						// Setting this cannot weaken the boundary: runAsNonRoot stays on and
						// rejects uid 0 at admission, so the parameter can only select WHICH
						// non-root user, never root.
						if parameter.sandbox {
							securityContext: {
								allowPrivilegeEscalation: false
								runAsNonRoot:             true
								runAsUser:                parameter.sandboxRunAsUser
								capabilities: drop: ["ALL"]
								seccompProfile: type: "RuntimeDefault"
							}
						}
					}]
					// The projected ServiceAccount token the agent sends to the agent gateway.
					// Identical to the gateway-identity trait's volume (name, audience, expiry,
					// path), so the trait and this block never produce two volumes.
					// The audience here (global.agentIdentity.workloadAudience) and the trait's
					// default audience (agentgateway) must stay equal, or the two volumes differ.
					if _gEnabled {
						volumes: [{
							name: "agentgateway-token"
							projected: sources: [{
								serviceAccountToken: {
									audience:          "{{ .Values.global.agentIdentity.workloadAudience }}"
									expirationSeconds: 3600
									path:              "token"
								}
							}]
						}]
					}

					// Pod-level mirror of the container hardening above. Both levels
					// are set because they are enforced by different things:
					// Pod Security admission evaluates the POD's securityContext when
					// deciding whether a namespace at `restricted` admits the pod at
					// all, while the container context governs the running process.
					// Setting only the container would leave a restricted namespace
					// rejecting an otherwise-correct sandboxed agent.
					// runAsUser is mirrored too, so a `restricted` namespace evaluating the
					// POD context sees a complete, admissible spec rather than one that
					// satisfies runAsNonRoot only at the container level.
					if parameter.sandbox {
						securityContext: {
							runAsNonRoot: true
							runAsUser:    parameter.sandboxRunAsUser
							seccompProfile: type: "RuntimeDefault"
						}
					}
				}
			}
		}
	}

	outputs: {
		// Dedicated ServiceAccount — the agent's single identity anchor. The
		// gateway-identity and aws-service-identity traits attach their
		// capabilities to this SA (name == context.name).
		serviceAccount: {
			apiVersion: "v1"
			kind:       "ServiceAccount"
			metadata: {
				name:      context.name
				namespace: context.namespace
				labels: "app.kubernetes.io/name": context.name
			}
		}

		// Stable service (active)
		stableService: {
			apiVersion: "v1"
			kind:       "Service"
			metadata: {
				name:      context.name + "-stable"
				namespace: context.namespace
				labels: "app.kubernetes.io/name": context.name
			}
			spec: {
				selector: "app.kubernetes.io/name": context.name
				ports: [{
					name: "a2a", port: 8083, targetPort: 8083, protocol: "TCP"
					appProtocol: "kgateway.dev/a2a"
				}]
				type: "ClusterIP"
			}
		}

		// Preview service (for blue-green)
		previewService: {
			apiVersion: "v1"
			kind:       "Service"
			metadata: {
				name:      context.name + "-preview"
				namespace: context.namespace
				labels: "app.kubernetes.io/name": context.name
			}
			spec: {
				selector: "app.kubernetes.io/name": context.name
				ports: [{
					name: "a2a", port: 8083, targetPort: 8083, protocol: "TCP"
					appProtocol: "kgateway.dev/a2a"
				}]
				type: "ClusterIP"
			}
		}

		// Agent card ConfigMap
		agentCard: {
			apiVersion: "v1"
			kind:       "ConfigMap"
			metadata: {
				name:      context.name + "-card"
				namespace: context.namespace
				labels: {
					"app.kubernetes.io/name": context.name
					"agent.dev/type":         "agent-card"
				}
			}
			data: {
				name:        context.name
				description: parameter.description
				model:       parameter.modelConfig.modelId
			}
			if parameter.memory != _|_ {
				data: memoryProvider: parameter.memory.provider
			}
			// The isolation tier and the pool it claims from, published for the
			// same reason the model and memory provider are: an operator looking at
			// one ConfigMap can tell what a deployed agent actually does. It matters
			// more here than for the others, because sandboxTemplate is a NAME with
			// no render-time check -- a typo surfaces as claims that fail, and this

			if parameter.mcpServers != _|_ && len(parameter.mcpServers) > 0 {
				data: mcpServers: strings.Join([for s in parameter.mcpServers {s.name}], ",")
			}
			if len(parameter.agents) > 0 {
				data: agents: strings.Join([for a in parameter.agents {a.name}], ",")
			}
		}

		// The one cluster-dependent value a confidential agent needs, kept OUT of
		// the pod template so the template is identical on every cluster and one
		// Cedar policy is valid on all of them. See the CLUSTER_NAME env above.
		//
		// Emitted only in confidential mode: every other agent takes the literal,
		// so this adds no object and changes no output for them.
		//
		// Namespaced beside the agent rather than shared, because a shared
		// platform ConfigMap would have to exist in every namespace an agent is
		// deployed to, and nothing creates it there. This is a KubeVela output, so
		// it arrives with the agent and is deleted with it.
		if parameter.sandbox && parameter.sandboxMode == "confidential" {
			clusterInfo: {
				apiVersion: "v1"
				kind:       "ConfigMap"
				metadata: {
					name:      context.name + "-cluster-info"
					namespace: context.namespace
					labels: "app.kubernetes.io/name": context.name
				}
				data: clusterName: "{{ .Values.global.clusterName }}"
			}
		}

		// Ingress only from the gateway. The gateway sets X-Forwarded-User from the
		// validated token (caller-identity-policy.yaml), and this agent trusts that
		// header, so a pod that reached the Service directly could name any user. A
		// supervisor would then pass that user on through the gateway in
		// X-Delegated-User, reaching every agent it delegates to
		// (docs/agent-delegation/DESIGN.md section 5).
		//
		// The namespace is platform configuration (global.agentGateway.namespace), not
		// gatewayNamespace: a developer who could widen it would open that path to the
		// sub-agents of other teams. kubernetes.io/metadata.name is set by the API
		// server from the namespace name, so another namespace cannot carry it.
		//
		// Enforced only on clusters that enforce NetworkPolicy, which is part of the
		// cluster contract the base platform provides (aws-samples/appmod-blueprints#1239).
		//
		// global.agentGateway.extraIngressNamespaces (comma-separated, platform-owned,
		// empty by default) admits further namespaces for callers that cannot go
		// through the gateway yet, such as the aiops-agent's chat-ui and incident-bridge.
		// Any pod in a listed namespace can name any user toward these agents, so the
		// list is a platform decision, never an Application's.
		let _extraIngress = [for ns in strings.Split("{{ .Values.global.agentGateway.extraIngressNamespaces }}", ",") if strings.TrimSpace(ns) != "" {strings.TrimSpace(ns)}]
		// The agent harness calls <agent>-preview directly, not through the gateway,
		// so an agent whose own harness block is enabled admits one more source: the
		// harness runner pods (harness.oap.io/run: "true", set by the reconciler on
		// every runner Job's pod template) in the agent-evaluation namespace
		// (global.agentEvaluation.namespace, platform-owned). Both selectors sit in
		// one `from` entry, so a pod must match both; the reconciler's own pod does
		// not carry the label. The runner code sends no X-Forwarded-User, so it runs
		// as an anonymous caller. The policy itself does not enforce that: it admits
		// any pod with the label in that namespace, so whoever can create a pod there
		// (the reconciler's ServiceAccount included) can send X-Forwarded-User. This
		// is an exception to "gateway only" (docs/agent-delegation/DESIGN.md
		// section 5). Without an enabled harness block the policy has only the
		// gateway rule.
		let _harnessIngress = [if _harnessEnabled {
			from: [{
				namespaceSelector: matchLabels: "kubernetes.io/metadata.name": "{{ .Values.global.agentEvaluation.namespace }}"
				podSelector: matchLabels: "harness.oap.io/run":                "true"
			}]
			ports: [{protocol: "TCP", port: 8083}]
		}]
		gatewayOnlyIngress: {
			apiVersion: "networking.k8s.io/v1"
			kind:       "NetworkPolicy"
			metadata: {
				name:      context.name + "-gateway-only"
				namespace: context.namespace
				labels: "app.kubernetes.io/name": context.name
			}
			spec: {
				podSelector: matchLabels: "app.kubernetes.io/name": context.name
				policyTypes: ["Ingress"]
				ingress: list.Concat([[{
					from: [for ns in list.Concat([["{{ .Values.global.agentGateway.namespace }}"], _extraIngress]) {namespaceSelector: matchLabels: "kubernetes.io/metadata.name": ns}]
					ports: [{protocol: "TCP", port: 8083}]
				}], _harnessIngress])
			}
		}

		// Evaluation declaration. One ConfigMap naming WHAT this agent wants
		// evaluated; the agent-evaluation addon's reconciler owns everything else
		// (D4). There is no account, region, endpoint or key in it.
		//
		// Because this is a KubeVela output, deleting the Application or setting
		// enabled: false deletes it, and the reconciler then removes the agent
		// from its evaluation rules on the next pass. That is what handles
		// cleanup with no finalizer.
		//
		// RESOLVE THE OPTIONAL FIELD BEHIND ITS OWN GUARD, then branch on a plain
		// bool. `if parameter.evaluation != _|_ && parameter.evaluation.enabled`
		// reads as a short-circuit and is not one: CUE still resolves
		// `parameter.evaluation.enabled` while `evaluation` is unset, and marshalling
		// `outputs` then fails for EVERY agent that does not set the block --
		//   cannot reference optional field: evaluation
		// The webhook denies such an Application outright; one admitted under an
		// older definition fails its workflow step instead, while ArgoCD still
		// reports Synced/Healthy because the Application resource itself is fine
		// and only the Deployment is missing.
		//
		// This is why `evaluation` needs the extra hop and the two older patterns
		// above do not: `mcpServers` is `*[] | [...]`, always concrete, and
		// `parameter.memory.config != _|_` only tests existence rather than reading
		// a value. `evaluation?` is optional with no default AND its `enabled` is
		// read as the condition, which is the combination that breaks.
		_evaluationEnabled: *false | bool
		if parameter.evaluation != _|_ {
			_evaluationEnabled: parameter.evaluation.enabled
		}
		// FAIL CLOSED ON AN UNSUPPORTED COMBINATION, rather than admitting an
		// Application that can never be scored.
		//
		// Phase 1 evaluates traces in Langfuse, which only receives them in
		// `centralized` observability mode. A `decentralized` agent sends its
		// traces to CloudWatch instead, so an evaluation rule has nothing to
		// match: the Application is healthy, the ConfigMap is correct, the rule
		// exists, and no score is ever produced. That is the same silent shape as
		// the trace-tag drift, and it belongs at admission where the developer
		// sees it immediately.
		//
		// Unifying with the one supported value is what rejects it: for any other
		// mode this is bottom, so the render fails and the webhook denies the
		// Application. The annotation key below is named for the error message it
		// produces. Remove this when Phase 2 (AgentCore Evaluations) can score
		// the decentralized path.
		if _evaluationEnabled {
			evaluationSpec: {
				apiVersion: "v1"
				kind:       "ConfigMap"
				metadata: {
					name:      context.name + "-evaluation"
					namespace: context.namespace
					labels: {
						// The reconciler lists on this label alone, so it must be
						// present for the agent to be evaluated at all.
						"evaluation.oap.io/agent": context.name
						"app.kubernetes.io/name":  context.name
					}
					annotations: {
						// Carries the unification, so the constraint is part of the
						// rendered output and cannot be skipped by lazy evaluation
						// the way a hidden field could.
						"evaluation.oap.io/observability-mode": "centralized" & parameter.observability.mode
					}
				}
				data: {
					agent: context.name
					// NO `backend` KEY. It used to carry observability.mode so a
					// future AgentCore path could branch on it, but nothing ever
					// read it and the mode is now constrained to `centralized`
					// above -- so it could only ever have held one value. The
					// backend is the reconciler's own concern, selected by which
					// implementation the addon runs, not something an agent
					// declares.
					//
					// The agent's model alias, so reports can compare quality by model.
					model:      parameter.modelConfig.modelId
					strictness: parameter.evaluation.strictness
					coverage:   parameter.evaluation.coverage
					// Names and per-evaluator overrides exactly as given. The
					// reconciler resolves them against the platform catalog, because
					// CUE renders without cluster reads and cannot see it.
					evaluators: json.Marshal(parameter.evaluation.evaluators)
					if parameter.evaluation.sampling != _|_ {
						sampling: "\(parameter.evaluation.sampling)"
					}
					// Absent means "use the platform default judge".
					if parameter.evaluation.judge != _|_ {
						judge: parameter.evaluation.judge.modelId
					}
				}
			}
		}

		// HARNESS DECLARATION (optional). Only a declaration: the agent-evaluation
		// reconciler finds it by the harness.oap.io/agent label and runs the
		// dataset against <agent>-preview for each new revision. It is a KubeVela
		// output, so disabling the harness or deleting the Application removes it
		// and the reconciler prunes that agent's runs. Same optional-field guard
		// as evaluation, see the comment above _evaluationEnabled.
		if _harnessEnabled {
			// The Rollout's analysis runs this template once per revision. It asks
			// the agent-evaluation verdict endpoint to run the harness Job for the
			// revision and to answer pass, fail, insufficient, error or pending.
			// Report mode adds dryRun so a failed metric is recorded and never
			// changes the rollout. The platform namespace and port are platform
			// values (global.agentEvaluation), never the developer's. The Helm raw
			// strings in the url print the Argo placeholders unchanged.
			harnessAnalysisTemplate: {
				apiVersion: "argoproj.io/v1alpha1"
				kind:       "AnalysisTemplate"
				metadata: {
					name:      context.name + "-harness"
					namespace: context.namespace
					labels: {
						"harness.oap.io/agent":   context.name
						"app.kubernetes.io/name": context.name
					}
				}
				spec: {
					args: [{name: "agent"}, {name: "namespace"}, {name: "revision"}, {name: "hash"}]
					if _harnessMode == "report" {
						dryRun: [{metricName: "oap-harness"}]
					}
					metrics: [{
						name:     "oap-harness"
						interval: "15s"
						// 160 x 15 s = 40 minutes. The endpoint's own cap
						// (runTimeoutSeconds + slotWaitSeconds) is shorter and answers
						// error before the count runs out.
						count:                   160
						inconclusiveLimit:       160
						consecutiveSuccessLimit: 1
						// Platform value (global.agentEvaluation.harnessConsecutiveErrorLimit,
						// a string like every global). Errors are polls the endpoint did not
						// answer, e.g. during a reconciler restart (Recreate, on every
						// harness value change); the run errors after limit+1 in a row, so
						// the limit must cover the reconciler's start-up time. Errors use
						// polls too: count x interval - (limit+1) x interval must stay at or
						// above runTimeoutSeconds + slotWaitSeconds (a render test checks it).
						consecutiveErrorLimit: strconv.Atoi("{{ .Values.global.agentEvaluation.harnessConsecutiveErrorLimit }}")
						successCondition:        "result.state == 'pass'"
						failureCondition:        "result.state in ['fail', 'insufficient', 'error']"
						provider: web: {
							method:         "POST"
							url:            "http://agent-evaluation-harness-api.{{ .Values.global.agentEvaluation.namespace }}.svc.cluster.local:{{ .Values.global.agentEvaluation.harnessApiPort }}/v1/verdict?namespace={{ `{{` }}args.namespace{{ `}}` }}&agent={{ `{{` }}args.agent{{ `}}` }}&revision={{ `{{` }}args.revision{{ `}}` }}&hash={{ `{{` }}args.hash{{ `}}` }}"
							timeoutSeconds: 20
						}
					}]
				}
			}
			harnessSpec: {
				apiVersion: "v1"
				kind:       "ConfigMap"
				metadata: {
					name:      context.name + "-harness"
					namespace: context.namespace
					labels: {
						// The reconciler lists on this label alone.
						"harness.oap.io/agent":   context.name
						"app.kubernetes.io/name": context.name
					}
				}
				// No preview target here: the reconciler derives it from the
				// agent name (<agent>-preview, port 8083) and checks that Service.
				data: {
					agent:     context.name
					dataset:   parameter.harness.dataset
					checks:    json.Marshal(parameter.harness.checks)
					threshold: "\(parameter.harness.threshold)"
					mode:      parameter.harness.mode
					// What the agent can act with. The platform datasets assume an
					// agent without tools or sub-agents, so the reconciler warns
					// (an Event) when either is listed; CUE itself cannot warn.
					if len(parameter.mcpServers) > 0 {
						mcpServers: strings.Join([for s in parameter.mcpServers {s.name}], ",")
					}
					if len(parameter.agents) > 0 {
						agents: strings.Join([for a in parameter.agents {a.name}], ",")
					}
				}
			}
		}

		// HTTPRoute for AgentGateway registration (optional)
		if parameter.registerWithGateway {
			gatewayRoute: {
				apiVersion: "gateway.networking.k8s.io/v1"
				kind:       "HTTPRoute"
				metadata: {
					name:      context.name
					namespace: context.namespace
					labels: "app.kubernetes.io/name": context.name
				}
				spec: {
					parentRefs: [{
						name:      "agentgateway-proxy"
						namespace: parameter.gatewayNamespace
					}]
					rules: [{
						matches: [{
							path: {
								type:  "PathPrefix"
								value: "/" + context.name
							}
						}]
						filters: [{
							type: "URLRewrite"
							urlRewrite: path: {
								type:               "ReplacePrefixMatch"
								replacePrefixMatch: "/"
							}
						}]
						backendRefs: [{
							name:      context.name + "-stable"
							port:      8083
							namespace: context.namespace
						}]
					}]
				}
			}
		}

	}

	parameter: {
		// Required fields
		description:   string
		systemMessage: string

		// +usage=Agent container image. Defaults to the PLATFORM's agent image, so
		// an ordinary Application never names one ("imageless").
		//
		// The default is a platform value rather than a literal pinned here, for
		// the same reason region and account are (.kiro/steering/oam-authoring.md
		// §1): which registry a cluster can pull from is ambient environment
		// config. A cluster that mirrors the agent image into its own ECR sets
		// global.agentImage once on the oam-agent-components chart, instead of
		// every Application overriding `image` or the CUE default being edited to
		// name one account's private registry.
		//
		// This matters for continuous agent evaluation specifically: the scoped
		// `agent:<cluster>/<ns>/<name>` trace tag that evaluation rules filter on
		// is emitted by the IMAGE. An image predating that tag is configured for
		// evaluation and silently never scored, so a cluster needs to be able to
		// point at an image that has it without touching any Application.
		image: *"{{ .Values.global.agentImage }}" | string

		// Optional fields with defaults
		// +usage=Number of replicas. Omitted means 1, and omitting it also lets an
		// autoscaler own the count.
		//
		// IMPORTANT: more than one replica is only safe when conversation state lives
		// outside the pod. Agents cache one Agent object per session in memory
		// (app/agent.py `_agents`), and there is no A2A session affinity available in
		// this stack, so a follow-up request that lands on another pod starts from
		// nothing. Verified: same contextId, one pod answered "Teal" and another said it
		// had no such information. Set a memory provider first (the agentcore-memory component,
		// trait, MEMORY_PROVIDER=agentcore), which attaches a session manager that
		// rehydrates state on any pod. The previous default of 3 was unsafe for exactly
		// this reason. A2A tasks (tasks/get, tasks/cancel, tasks/resubscribe) stay
		// pod-local even with memory, so an agent whose callers use them needs one replica.
		replicas?: int

		// Blue-green deployment settings
		autoPromotionEnabled:  *true | bool
		autoPromotionSeconds:  *10 | int
		scaleDownDelaySeconds: *30 | int

		// Isolation
		// +usage=Run this agent inside a hardware-isolated microVM (its own kernel,
		// its own memory) with a hardened securityContext, instead of a
		// shared-kernel container on a general node pool.
		// Default false renders exactly today's pod.
		//
		// WHICH isolation runtime delivers it -- AWS Nitro Sandboxes
		// (isolated-sandbox, the platform default) or Kata (kata-clh / kata-qemu /
		// kata-fc) -- is a PLATFORM choice, set per cluster via
		// global.sandboxRuntimeClass, and is deliberately NOT expressible here: the
		// runtime is ambient environment config, which a portable OAM Application
		// must never carry (.kiro/steering/oam-authoring.md §1). The developer-facing
		// choice is the TRUST MODEL, below.
		//
		// PRECONDITION: the image must run as non-root AND declare a NUMERIC uid, or
		// supply one via sandboxRunAsUser below. "not root" alone is not sufficient --
		// see that parameter for why. See docs/sandbox-agents/NITRO-DESIGN.md.
		sandbox: *false | bool

		// +usage=Trust model for the sandbox. Ignored unless sandbox is true.
		//
		//   isolated     (default) The node is TRUSTED; the workload is not. Protects
		//                the node and every other pod from a compromised agent. The
		//                platform keeps full observability: kubectl exec, stdin, logs
		//                and stats all work.
		//   confidential The NODE is untrusted too. A cluster administrator cannot
		//                read the agent's memory, the overlay filesystem is
		//                encrypted, and exec and stdin are DENIED from the host. The
		//                guest attests its measurements to AWS KMS, so a secret can
		//                be released only to the exact code and policy you expect.
		//
		// This IS portable and so it IS a developer parameter: it states a property
		// of the workload ("my data must survive an untrusted node operator"), not a
		// property of the cluster. The platform still owns the class each model maps
		// to.
		//
		// confidential REQUIRES cedarPolicy below, and a cluster that configures
		// global.confidentialSandboxRuntimeClass. Kata cannot provide it: on a
		// Kata-only cluster this fails the render rather than handing back an
		// ordinary microVM that cannot attest anything.
		sandboxMode: *"isolated" | "confidential"

		// +usage=Base64-encoded Cedar policy for the sandbox, attached to the pod as
		// the sandbox.amazonaws.com/policy annotation. Ignored unless sandbox is true.
		//
		// REQUIRED for sandboxMode: confidential, OPTIONAL for isolated. The policy is
		// what the sandbox enforces from INSIDE the guest -- which images may load,
		// which containers may run, whether exec, stdin and log reads are permitted,
		// and which mounts are allowed -- so it holds even when the parent instance is
		// compromised. In confidential mode it is also measured into attestation
		// register PCR17, which is what a KMS key policy pins.
		//
		// Generate it with scripts/nitro/gen-cedar-policy.sh, which renders THIS
		// Application, extracts the pod template and runs eks-nitro-sandbox-genpolicy
		// over it. It must be generated from the FINAL spec, after every mutating
		// webhook, and regenerated whenever a pinned field changes -- a new image
		// digest alone is enough. A stale policy does not degrade: the pod is denied.
		//
		// Base64, so it is also safe to paste into YAML; it stays a single line and
		// carries no characters that need quoting.
		//
		// A useful isolated-mode case: generate with --deny-exec to stop operators
		// shelling into an agent that handles regulated data, without taking on
		// confidential mode's attestation and image-pinning work.
		//
		// SCOPE OF ONE POLICY: every cluster, but ONE REGION IF THIS AGENT USES
		// aws-service-identity. The pod template is identical across clusters and
		// across regions -- nothing in this component reads either, and
		// test-isolation-features.sh rows F11 and F14 hold it that way. But the
		// aws-service-identity trait injects AWS_REGION and AWS_DEFAULT_REGION
		// from global.awsRegion, and a confidential policy pins the environment,
		// so an agent carrying that trait needs one policy per region. An agent
		// that calls AWS KMS needs the trait, which is most confidential agents.
		// Without the trait, one policy covers every cluster in every region.
		cedarPolicy: *"" | string

		// +usage=Maximum simultaneous outbound connections per IP family for a
		// sandboxed agent (Nitro default 4096, range 64-65536). Ignored unless sandbox
		// is true. Raise it for an agent that fans out to many MCP servers or holds
		// long-lived streams; exceeding the limit appears as dropped connections
		// inside the guest, with nothing reported at the Kubernetes layer.
		sandboxConntrackLimit?: int & >=64 & <=65536

		// +usage=Maximum DNS queries per second for a sandboxed agent (Nitro default
		// 100, maximum 512). Ignored unless sandbox is true. An agent that resolves
		// its gateway and MCP endpoints per request can exceed the default under load
		// and see resolution failures rather than a throttling signal.
		sandboxDnsQueriesPerSecond?: int & >=1 & <=512

		// +usage=Numeric UID a sandboxed agent's container runs as. Ignored unless sandbox is true.
		// REQUIRED, not cosmetic: runAsNonRoot does not ask "is this image non-root", it asks
		// the kubelet to PROVE the user is non-root, and the kubelet cannot prove that from a
		// named `USER`. Without a numeric uid even an already-non-root image fails with
		// "image has non-numeric user (...), cannot verify user is non-root".
		// The default matches this component's own default image
		// (public.ecr.aws/z0a4o2j5/strands-agent runs as appuser, uid 1000); override it for
		// an image that uses a different uid. This cannot be used to gain root -- runAsNonRoot
		// stays on and rejects uid 0 at admission, so it only selects WHICH non-root user.
		sandboxRunAsUser: *1000 | int

		// AgentGateway registration
		registerWithGateway: *true | bool
		// +usage=Namespace of the agentgateway-proxy Gateway the route attaches to. Defaults to the platform's gateway namespace. Does not change which namespace may reach the agent: that is platform configuration
		gatewayNamespace: *"{{ .Values.global.agentGateway.namespace }}" | string

		// Model configuration
		// Gateway is Bifrost (OpenAI-compatible endpoint at /v1). llmGatewayApiKey
		// is the Bifrost virtual key (presented by the agent via the x-bf-vk header).
		modelConfig: {
			modelId:          *"claude-sonnet" | string
			llmGatewayUrl:    *"http://bifrost.bifrost.svc.cluster.local:8080/v1" | string
			llmGatewayApiKey: *"" | string
			// Omitted unless set; newer models reject non-default values.
			temperature?: number & >=0 & <=1
		}

		// Langfuse direct OTLP (Strands StrandsTelemetry sends traces directly)
		langfuse: {
			publicKey: *"" | string
			secretKey: *"" | string
			baseUrl:   *"" | string
		}

		// Observability mode
		// centralized: Agent → OTel Collector → Langfuse (traces) + AMP (metrics)
		// decentralized: Agent → ADOT → CloudWatch GenAI Console (traces + logs + metrics)
		observability: {
			mode: *"centralized" | "decentralized"
		}

		// +usage=Online evaluation of this agent's live traces by an LLM judge.
		// Requires the agent-evaluation addon on the cluster, and
		// observability.mode: centralized -- an Application that turns evaluation
		// on with decentralized observability is REJECTED at admission rather
		// than admitted and never scored, because the judge reads traces from
		// Langfuse and the decentralized path sends them to CloudWatch instead.
		// Scoring the decentralized path is Phase 2 (AgentCore Evaluations).
		//
		// The developer chooses WHICH evaluators run, HOW STRICT they are, HOW MANY
		// traces are scored and optionally WHICH judge. What each evaluator means --
		// its prompt, scale and thresholds -- is platform-owned, so judge prompts
		// stay reviewed in one place and every agent is held to the same definition
		// of "safe" or "helpful".
		evaluation?: {
			// +usage=Turn evaluation on for this agent.
			enabled: *false | bool
			// +usage=Judge model, as a Bifrost model alias. Defaults to the platform
			// judge. Must be one of the aliases the platform allows; an unknown one is
			// reported as a Kubernetes Event on this agent's evaluation ConfigMap and
			// no rule is created, rather than silently falling back to the default.
			judge?: modelId: string
			// +usage=How high a score must be to pass: low, medium or high. The
			// platform catalog defines the threshold for each evaluator at each level,
			// so `high` is stricter for safety than for helpfulness.
			// Costs nothing: it changes the reported threshold, not the judge calls.
			strictness: *"medium" | "low" | "high"
			// +usage=How many traces are scored: low, medium or high. The platform
			// defines the sampling rate for each level. Each scored trace costs one
			// judge call per evaluator, so this is the cost dial.
			coverage: *"medium" | "low" | "high"
			// +usage=Exact fraction of traces scored, 0-1. Overrides coverage.
			// Prefer coverage: the three preset rates group into far fewer Langfuse
			// rules, and the project has a cap on them.
			sampling?: number & >0 & <=1
			// +usage=Evaluators from the platform catalog: a name, or
			// {name, strictness} to override strictness for one evaluator. Names are
			// checked by the reconciler, which owns the catalog: CUE renders without
			// cluster reads, so it cannot see catalog entries teams add.
			//
			// A bare name is a platform catalog entry. The <namespace>/<name> form is
			// reserved for team-defined evaluators (D4, "Planned follow-up") and is
			// not accepted yet, so widening #EvaluatorName is part of that follow-up.
			evaluators: *["goal-completion", "helpfulness"] | [...(#EvaluatorName | {
				name:        #EvaluatorName
				strictness?: "low" | "medium" | "high"
			})]
		}

		// +usage=Per-revision exam of this agent on a fixed dataset. Each new
		// revision is scored on <agent>-preview by an Argo Rollouts AnalysisRun (the
		// component emits the AnalysisTemplate) and the result is published as
		// oap_agent_harness_* metrics.
		//   mode: report  the score is recorded and never changes the rollout
		//                 (the analysis runs with dryRun)
		//   mode: gate    a score below the threshold, or no verdict, aborts the
		//                 revision before it is promoted
		// Requires the agent-evaluation addon on the cluster with harness.enabled.
		//
		// A dataset is a platform catalog name. The <namespace>/<name> form is
		// reserved for team-owned datasets and is not accepted yet.
		harness?: {
			// +usage=Turn the harness on for this agent.
			enabled: *false | bool
			// +usage=Platform dataset name, e.g. example-smoke-v1.
			dataset: #DatasetName
			// +usage=How each case is judged. First cut: expected-answer only.
			checks: *["expected-answer"] | [#HarnessCheck, ...#HarnessCheck]
			// +usage=Fraction of cases that must pass. Report mode: recorded next to the score. Gate: the pass bar; a ratio below it aborts the revision.
			threshold: *0.8 | number & >0 & <=1
			// +usage=report: record the score, never change the rollout. gate: abort a revision below the threshold or with no verdict.
			mode: *"report" | "gate"
		}

		// +usage=Send this agent's model calls through the agent gateway's guardrail route for a profile. The profile is checked against the platform's order: it cannot be lower than the minimum for the namespace, an absent block in a namespace the platform requires guardrails for is on at that namespace's minimum profile, and an explicit enabled: false is rejected there. Needs agent_guardrails on the cluster. With guardrails on, modelConfig.llmGatewayUrl is ignored. There is no threshold or tools key: the profile owns what is detected.
		guardrails?: {
			// +usage=Turn guardrails on for this agent.
			enabled: *false | bool
			// +usage=Profile name from the platform order (weakest to strongest, for example observe, standard, strict).
			profile: *"standard" | =~"^[a-z0-9]([a-z0-9]|-[a-z0-9])*$"
		}
		// Same shape as #EvaluatorName, and a valid ConfigMap value and label value.
		#DatasetName:  =~"^[a-z0-9]([a-z0-9]|-[a-z0-9])*$" & strings.MaxRunes(63)
		#HarnessCheck: "expected-answer"

		// Lowercase alphanumeric with internal hyphens. `--` is excluded because it
		// separates an evaluator from its judge alias in the Langfuse object name
		// (<evaluator>--<alias>), so a catalog name containing it would be ambiguous.
		#EvaluatorName: =~"^[a-z0-9]([a-z0-9]|-[a-z0-9])*$"

		// Memory configuration — pluggable providers
		// mem0 providers: milvus, qdrant, opensearch, pgvector, redis, chroma, s3vectors
		// native provider: agentcore (uses Strands session manager directly, not mem0)
		memory?: {
			provider: "milvus" | "qdrant" | "opensearch" | "pgvector" | "redis" | "chroma" | "s3vectors" | "agentcore"
			config: {
				// mem0 vector store providers
				// milvus:     url, collectionName
				// qdrant:     url, apiKey?
				// opensearch: url, indexName
				// pgvector:   host, port, user, password, dbName
				// redis:      url, password?
				// chroma:     host, port
				// s3vectors:  bucket, region
				// agentcore:  memoryId (from the agentcore-memory component), region,
				//             retrievalTopK and retrievalRelevanceScore (numbers written
				//             as strings, e.g. "5" and "0.3"; an unparsable value falls
				//             back to the default, 10 and 0.2, with a warning)
				{[string]: string}
			}
		}

		// MCP servers
		mcpServers: *[] | [...{
			name: string
		}]

		// +usage=Agents this agent may delegate to, by component name (supervisor pattern,
		// docs/agent-delegation/DESIGN.md). Each must be registered on this cluster's gateway.
		// The agent fetches each one's A2A card through the gateway and gets one tool per
		// agent; the workflow goal is the systemMessage. Calls carry this agent's own
		// identity, act for the user, and are allowed by the gateway's agentAccess rules.
		agents: *[] | [...{
			name: =~"^[a-z0-9]([-a-z0-9]*[a-z0-9])?$"
		}]

		// Additional environment variables
		env: *[] | [...{
			name:  string
			value: string
		}]

		// Resource limits
		resources?: {
			requests?: {
				cpu?:    string
				memory?: string
			}
			limits?: {
				cpu?:    string
				memory?: string
			}
		}
	}
}
