# A kro/ACK backend for OAP's AWS resources, next to Crossplane

Status: proposal, not implemented. Nothing in this document changes a chart yet.

Related issues:
[awslabs/open-agentic-platform#67](https://github.com/awslabs/open-agentic-platform/issues/67)
(migrate Crossplane flows to the kro/ACK managed capability) and
[aws-samples/appmod-blueprints#1393](https://github.com/aws-samples/appmod-blueprints/issues/1393)
(do not install Crossplane on kro-ack clusters once no addon needs it). Migration plan this
design follows for its flags, batches and switching model:
[aws-samples/appmod-blueprints#1348](https://github.com/aws-samples/appmod-blueprints/pull/1348)
(open design PR, batches L0 to L11). Overlapping open PR:
[#202](https://github.com/awslabs/open-agentic-platform/pull/202) (Langfuse blob store on
S3 through ACK, see the langfuse row in 4.1). A companion design
on the appmod-blueprints side covers the KubeVela traits, the cluster providers and the
Crossplane install itself:
[aws-samples/appmod-blueprints#1405](https://github.com/aws-samples/appmod-blueprints/pull/1405)
(`docs/platform/ack-crossplane-backend-design.md`). Section numbers cited as "companion
design" refer to that file.

Labels used below: **measured** means read in the code, in an upstream CRD or on a running
cluster; **inferred** means deduced from those; **to verify** means it must be checked
before the code is written.

## 1. Summary

- OAP charts write their AWS resources as Crossplane managed resources: IAM roles and Pod
  Identity associations (`iam.aws.upbound.io`, `eks.aws.upbound.io`), AgentCore Browser,
  Code Interpreter and Memory (`bedrockagentcore.aws.upbound.io`, through the
  `crossplane-agentcore` chart), and Bedrock Guardrails (`provider-aws-bedrock`).
- This design adds a second backend, **kro + ACK**, selected per cluster. It is an
  addition, not a removal: **Crossplane stays supported and stays the default on the
  kind-crossplane provider**, with every feature it has today and a render identical to
  `main`.
- The backend is computed per batch in the OAP registry: `global.awsBackend` for the
  identities and `global.agentcoreBackend` for AgentCore, each `ack | crossplane`. A value is
  `ack` only when the cluster secret's `provider` label is in an allowlist (`kro-ack` today)
  **and** the cluster carries the flag of the matching #1348 batch
  (`enable_oap_ack_identities`, `enable_oap_ack_agentcore`). The flag is absent by default,
  so every cluster stays on `crossplane` until its batch is validated. A `provider` value
  that no cluster provider writes stops the render with an error naming the value; it never
  falls back to Crossplane silently (section 3.1).
- An IAM Policy that an `accessFor` attachment consumes always renders on the same backend
  as that attachment: a third value, `global.oamIamBackend`, is the value the companion
  design defines for the OAM IAM contract. It follows the appmod L5 flag
  (`enable_oam_ack`), whatever the L2 and L7 flags say, and moves in lockstep with appmod
  at every stage (section 3.4).
- Each OAM definition follows one backend value, and each backend has its own definition
  set, with the same names and one shared parameter contract, as agreed on the companion
  design (section 4.5). So `agentcoreBackend: ack` requires `oamIamBackend: ack` on the
  same cluster, and the render stops with a clear error otherwise (section 3.6, rule 1).
- On a cluster with `enable_agent_core`, the reverse holds too: `oamIamBackend: ack`
  requires `agentcoreBackend: ack` (section 3.6, rule 2). Without `enable_agent_core`,
  the `agentcore-*` definitions are not installed when `oamIamBackend` is `ack`. So on
  AgentCore installs, which every shipped environment overlay is, L5 reaches each stage
  only with L7 (section 8.2).
- Each batch has written criteria for ACK becoming the default on kro-ack installs and for
  removing its flag (section 8.2), and the IAM role selectors that OAP charts emit carry
  least-privilege requirements (section 7.1).
- On `ack`, identities become ACK `iam` Role and `eks` PodIdentityAssociation objects, and
  the three AgentCore claims become a kro ResourceGraphDefinition (RGD) that keeps their
  current `kind` and `spec.parameters`, backed by ACK `bedrockagentcorecontrol`. As in
  #1348 L7, the RGDs ship in a new `ack-agentcore` chart with its own registry entry, and
  `crossplane-agentcore` renders nothing when `agentcoreBackend` is `ack`.
- Bedrock Guardrails have no ACK kind today. The recommendation is an idempotent Job that
  calls the Bedrock API on `ack` clusters, rendered by the `ack-agentcore` chart, with
  Crossplane unchanged on kind-crossplane.
- A cluster switches only at a fresh install, with the flag set in fleet-config before the
  install, as in #1348. Handing existing resources over in place (Crossplane `Observe` +
  `Orphan`, then ACK adoption) is described as a future option, not part of the plan.
- Work is split into three OAP PRs, each mapped to its #1348 batch: OAP-1 (L1 plumbing and
  chart identities, L2), OAP-2 (identity OAM definitions, L2) and OAP-3 (all of L7: the
  `ack-agentcore` chart, the `agentcore-*` OAM components and the removal of the Crossplane
  AgentCore provider, which switch together; plus Guardrails).

## 2. Motivation

### 2.1 kro-ack clusters already run ACK

The appmod-blueprints `kind-kro-ack` cluster provider creates EKS clusters with the managed
**kro** and **ACK** capabilities, and writes `provider: kro-ack` on the cluster secret
(measured). Spokes created by kro inherit that label. On those clusters the managed ACK
capability already exposes everything this design needs, with nothing to turn on
(measured on a test hub and spoke, ACK capability version `46.235.0-eks-1`):

| ACK group | Kinds used here |
|---|---|
| `iam.services.k8s.aws` | Role, Policy |
| `eks.services.k8s.aws` | PodIdentityAssociation |
| `bedrockagentcorecontrol.services.k8s.aws` | Browser, CodeInterpreter, Memory (15 kinds in total) |
| `prometheusservice.services.k8s.aws` | RuleGroupsNamespace |

The capability has no per-service switch: it installs every controller it supports.

OAP already uses ACK and kro in two charts (measured): `agent-sandbox-lambda` writes an ACK
`iam` Role and `eks` PodIdentityAssociation
(`gitops/addons/charts/agent-sandbox-lambda/templates/shim/00-controller-pod-identity.yaml`)
and ships a `kro.run` RGD
(`gitops/addons/charts/agent-sandbox-lambda/templates/image/10-rgd-and-image.yaml`);
`dark-factory` writes ACK `eks` PodIdentityAssociation objects
(`gitops/addons/charts/dark-factory/templates/10-rbac.yaml`).

### 2.2 Crossplane memory on spokes

On a kro-ack spoke, Crossplane is installed only because OAP and a few appmod traits write
upbound objects there. Its cost (rounded, measured on test installs):

| Where | Crossplane footprint |
|---|---|
| kro-ack spoke, current minimal provider set | about 0.6 vCPU and 2.5 GiB of declared requests; about 2.7 to 2.9 GiB of recommended memory |
| kro-ack spoke, previous provider set | about 16 pods and about 2.7 GiB of recommended memory |
| kro-ack hub, `provider-aws-bedrockagentcore` alone | about 0.1 vCPU and 320 MiB of declared requests; about 750 MiB recommended |

On a spoke this is roughly half of the recommended memory of the whole cluster (inferred
by subtraction). ACK objects are reconciled by the EKS-managed control plane, so the same
number of objects costs no pod on the cluster.

Two further, unquantified gains on `ack` clusters (measured in
`gitops/addons/charts/crossplane-agentcore/values.yaml`): no version skew between the
appmod upbound provider family and OAP's newer members (`skipDependencyResolution: true`),
and no need for the bedrockagentcore provider's memory tuning (`GOMEMLIMIT`, `GOGC`), which
the values file documents after repeated OOMKills.

### 2.3 Non-goals

- Removing Crossplane from OAP or from kind-crossplane.
- Removing Crossplane from a kro-ack **hub**. The hub still runs other Crossplane users
  outside OAP; that is a larger change tracked on the appmod side.
- Changing the OAM component API that teams write (`agentcore-browser`,
  `agentcore-code-interpreter`, `agentcore-memory`, `eks-read-access`).

## 3. Backend selection: `global.awsBackend` and `global.agentcoreBackend`

### 3.1 Rule

The rule is an **allowlist AND a batch flag**:

- `ack` only when the `provider` label is in the list of providers known to have an ACK
  capability (today `[kro-ack]`) **and** the cluster secret carries the label of the
  matching #1348 batch flag set to `true`: `enable_oap_ack_identities` (#1348 L2) for
  `awsBackend`, `enable_oap_ack_agentcore` (#1348 L7) for `agentcoreBackend`. The flag
  comes from a key in a fleet-config `enabled-addons.yaml` or `addon-overrides.yaml`
  overlay, turned into the label by `fleet-secret`; an absent or `false` key emits no
  label, so the default is `crossplane`, including on kind-kro-ack.
- `crossplane` for every other **known** case: flag absent, `kind-crossplane`, `terraform`,
  `byoc`, no `provider` label and an empty value. No label and an empty value stay on
  `crossplane` because every install made before appmod writes the label for all providers
  has none (today only kind-kro-ack writes it, measured on appmod-blueprints `main`).
- **Failure** for any other value, for example `Kind-Crossplane`, `kro_ack` or a provider
  name that OAP does not know yet: the render stops with an error that names the value and
  the known list. A silent fallback to `crossplane` is not safe once appmod#1393 removes
  Crossplane from kro-ack spokes: the upbound objects would be created and never
  reconciled, with no error anywhere. The cluster providers write a fixed set of values,
  so an unknown value is a bug to report, not a case to guess.
- `terraform` and `byoc` enter the list in the PR that delivers their ACK prerequisites
  (3.3), not before. Writing the label alone does not switch a cluster to `ack`. This is
  outside #1348's scope: its backend-flag requirement 2 says the flag must never switch a
  `kind-crossplane`, `byoc` or `terraform` cluster, so the PR that adds `terraform` or
  `byoc` also amends that requirement in #1348.

The allowlist still fails safe for the known values: `kind-crossplane`, `terraform`,
`byoc`, no label and an empty value keep the Crossplane render, which is the render every
existing non-kro-ack install has on `main`. Only a value outside the known list fails. The
companion appmod design takes the same decision for its own `awsBackend`. Adding a cluster
provider therefore adds its value to the known list of both repos in the same release
(the value can render `crossplane` until its ACK prerequisites exist, 3.3).

The allowlist matches the label **value** `kro-ack`, not the provider name `kind-kro-ack`
(which is not a known value, so it fails). That value is a contract between
appmod-blueprints and OAP: renaming it on the appmod side would make every kro-ack cluster
fail its OAP render, so a rename changes both lists in the same release.

### 3.2 Expression

Computed in the OAP registry, next to the other per-cluster values:

```yaml
# gitops/addons/registry/_defaults.yaml, or each entry's valuesObject
global:
  # known values: no label, "", kro-ack, kind-crossplane, terraform, byoc
  # ACK-capable values (allowlist): kro-ack
  awsBackend: '{{ $p := index .metadata.labels "provider" | default "" }}{{ if not (has $p (list "" "kro-ack" "kind-crossplane" "terraform" "byoc")) }}invalid-provider-{{ $p }}{{ else if and (has $p (list "kro-ack")) (eq (index .metadata.labels "enable_oap_ack_identities" | default "") "true") }}ack{{ else }}crossplane{{ end }}'
  agentcoreBackend: '{{ $p := index .metadata.labels "provider" | default "" }}{{ if not (has $p (list "" "kro-ack" "kind-crossplane" "terraform" "byoc")) }}invalid-provider-{{ $p }}{{ else if and (has $p (list "kro-ack")) (eq (index .metadata.labels "enable_oap_ack_agentcore" | default "") "true") }}ack{{ else }}crossplane{{ end }}'
  # section 3.4: follows the appmod L5 flag, the flag of the accessFor attachment
  oamIamBackend: '{{ $p := index .metadata.labels "provider" | default "" }}{{ if not (has $p (list "" "kro-ack" "kind-crossplane" "terraform" "byoc")) }}invalid-provider-{{ $p }}{{ else if and (has $p (list "kro-ack")) (eq (index .metadata.labels "enable_oam_ack" | default "") "true") }}ack{{ else }}crossplane{{ end }}'
```

Every chart that reads one of these values validates it in a shared helper and calls
`fail` on anything other than `ack` or `crossplane`, with a message that names the
cluster secret's `provider` label and the known list:

```yaml
{{- define "oap.backend" -}}
{{- if hasPrefix "invalid-provider-" . -}}
{{- fail (printf "unknown cluster provider %q: the cluster secret's provider label must be one of kro-ack, kind-crossplane, terraform, byoc, or absent" (trimPrefix "invalid-provider-" .)) -}}
{{- else if not (has . (list "ack" "crossplane")) -}}
{{- fail (printf "backend value %q is not ack or crossplane: it is computed by the OAP registry entry" .) -}}
{{- end -}}
{{- . -}}
{{- end -}}
```

The sentinel is `invalid-provider-<value>`, so the message names the bad label value. The
companion design uses the same form (its sections 4.2 and 4.3), so every backend value of
both repos follows one rule; each repo still has its own helper. An empty value never reaches the helper from
the registry: absent and empty labels are known values and render `crossplane`. Each
chart's own `values.yaml` sets
`global.awsBackend`, `global.agentcoreBackend` and `global.oamIamBackend` to `crossplane`
(where the chart reads them), so a standalone `helm install` without the registry renders
the Crossplane path instead of failing on an empty or missing value; the registry always
overrides them.

The failure is in the chart, not in the ApplicationSet template, on purpose: a Go
template error in an ApplicationSet stops generation for every cluster of that
ApplicationSet (inferred from the ApplicationSet controller's behaviour, to verify), while
a chart `fail` gives one Application with a `ComparisonError` on the one misconfigured
cluster, and leaves the objects already applied in place (Argo CD does not sync an Application
whose manifests fail to render, inferred). The CUE definitions get the value through the `oam-agent-components` chart, so
the same helm `fail` covers them. Upstream, the appmod providers write fixed strings and
the `kro-clusters` chart validates the `provider` of kro spokes against the same list
(companion design, section 4.2); the OAP check is the backstop for clusters whose secret
is written another way.

This is the "effective backend" form of #1348 (`and (eq provider "kro-ack")
(eq enable_<flag> "true")`), with `has ... (list ...)` so that `terraform` and `byoc` can join
the allowlist later. In sections 4 to 8, "on `ack`" means the value that governs the object:
`awsBackend` for chart identities and the observability PodIdentityAssociation,
`oamIamBackend` for every IAM Policy an `accessFor` attachment consumes (3.4),
`agentcoreBackend` for AgentCore Browser, Code Interpreter,
Memory and the `crossplane-agentcore` chart as a whole (its bedrock provider and Guardrail
objects included, section 6). The Guardrails Job, the binder change and the AMP rules are
governed by neither value yet: they are written "on `ack` (value chosen in OAP-3, open
question 11)". A computed value rather than an
ApplicationSet selector keeps the Crossplane entries selected on every cluster, as #1348
explains.

- `index` rather than a field access, because the ApplicationSets render under
  `missingkey=error` (comment in `gitops/addons/registry/_defaults.yaml`).
- The registry already reads this label:
  `gitops/addons/registry/observability.yaml` derives the otel-collector `podIdentity`
  value from `provider`. Computing `awsBackend` in OAP means appmod does not have to push a
  new annotation, and there is one place to keep consistent.
- The same expression goes into every registry entry that needs it, and a test freezes it
  so the entries cannot disagree, as
  `applications/agent-evaluation/tests/test_guardrails_enablement.py` does for
  `guardrails.enabled`. Holding the expressions once in `_defaults.yaml` does not work
  with the chart that renders the registry (measured on appmod-blueprints `main`,
  `platform-charts/appset-chart/templates/application-set.yaml`): it copies each entry's
  own `valuesObject` into that entry's Application and has no shared `valuesObject`, and
  a top-level `_defaults.yaml` key that is not an entry (a map with `namespace`) reaches
  no Application. YAML anchors do not cross value files either. So the copies and the
  equality test stay. If the appmod appset chart gains a shared `valuesObject` merged
  into every entry, the expressions move to `_defaults.yaml` and the equality test is
  dropped in the same change (open question 17).
- appmod-blueprints computes its own `identityBackend` from the same label with the same
  allowlist; it has no batch flag and selects the identity mechanism of the appmod platform
  addons. On `main` it maps anything other than `kro-ack` to `crossplane`; the companion
  design (section 4.3) rewrites it in appmod-1 in the same form as the values here, with the
  same known-value list and the unknown-provider sentinel. The appmod KubeVela traits
  and components do not reuse it: the companion design gives them `awsBackend` and
  `oamIamBackend`, computed with the same lists from the #1348 L5 flag `oam_ack` (label
  `enable_oam_ack`, key proposed there, as #1348 names none for L5). When `terraform` or
  `byoc` is added, every list changes in the same release.
- Every copy of the expression in both repos uses the same two literal lists (known values,
  ACK allowlist). A render test in OAP parses every backend expression of the OAP registry
  and fails when a list differs from the canonical one, as the companion design does for
  appmod (its section 4.3).
- A registry test renders the three expressions for `kind-crossplane`, absent, `""`,
  `kro-ack`, `terraform`, `byoc` and a mistyped value, each with the flag absent and set,
  and fails if anything other than `kro-ack` with the flag set renders `ack`, or if the
  mistyped value renders anything other than the `invalid-provider-<value>` sentinel. A chart test
  checks that the sentinel makes `helm template` fail with the message above, and that the
  chart renders the Crossplane path with no registry values.

### 3.3 Provider prerequisites (appmod side)

| Provider | `provider` label today | ACK capability | Needed before the provider enters the allowlist |
|---|---|---|---|
| kind-kro-ack | `kro-ack` | yes, hub and spokes | nothing |
| kind-crossplane | none | yes on the hub, but Crossplane by decision | never enters the list; writing `provider: kind-crossplane` makes the choice explicit, and `crossplane` is rendered either way |
| terraform | none | no (Argo CD capability only) | ACK (and kro) capabilities with their roles and role selectors; the same PR adds `terraform` to the OAP and appmod allowlists |
| byoc | none | depends on the user's cluster | decided in the byoc PR; recommendation: refuse the install when the required CRDs are missing. The same PR adds `byoc` to both allowlists |

Spokes composed by Crossplane (appmod `PlatformCluster`) carry no `provider` label and stay
on `crossplane`.

### 3.4 A Policy and its `accessFor` attachment stay on one backend

Four OAM components emit an IAM Policy that an agent's role attaches by name through the
appmod `aws-service-identity` trait's `accessFor` (measured on `main`):
`eks-read-access`, `agentcore-browser`, `agentcore-code-interpreter` and
`agentcore-memory` (`platform/oam/definitions/components/`). A fifth producer is in appmod,
not in OAP: the workshop `aiops-agent` chart does not use the OAP `eks-read-access`
definition but emits its own upbound `Policy` from a `k8s-objects` component also named
`eks-read-access`, which its `eks-read-mcp` component attaches with
`accessFor: [eks-read-access]`
(appmod `workshop/aiops-agent/chart/files/aiops-agent-app.yaml:253-285`). The companion
design switches that producer with the L5 flag in appmod-1, on the same `oamIamBackend`
value (its section 4.1). On `crossplane` the trait
emits a `RolePolicyAttachment` whose `policyArnRef` names an upbound Policy; on `ack` it
emits an ACK Role whose `policyRefs` names an ACK Policy in the same namespace (companion
design, section 8). A reference resolves only inside its own backend.

The producer and the attachment are governed by different batches: the attachment by the
appmod L5 flag, and, in the previous revision of this document, the Policies by L2
(`eks-read-access`) and L7 (`agentcore-*`). With mixed flags they could land on two
backends. Example: L2 set and L5 unset gives an ACK `eks-read-access` Policy and a
`RolePolicyAttachment` that waits forever for an upbound Policy of that name.

**Rule: an attachable Policy follows its consumer.** The companion design defines the OAM
IAM contract and its single switch (its section 4.1): the trait's role, attachments and
Pod Identity association, and every Policy an OAM component of either repo publishes for
`accessFor`, all follow one value, `oamIamBackend`, computed from the #1348 L5 flag
`oam_ack` (label `enable_oam_ack`). appmod owns that flag. OAP computes the same value,
`global.oamIamBackend`, with the same expression and the same label, and renders every IAM
Policy that `accessFor` can reference on it, never on the producer's batch flag. The
AgentCore Browser, Code Interpreter and Memory of the `agentcore-*` components follow
`agentcoreBackend`; section 3.6 makes that value equal to `oamIamBackend` on every cluster
that runs AgentCore, so one definition set serves both, and on a cluster without AgentCore
with `oamIamBackend: ack` it does not install the `agentcore-*` definitions, so no
`agentcore-*` Policy renders on another backend than its attachment. The Policy document does not
reference the AgentCore object: it builds the resource ARN from the resource name (with
the account and the Region), not from the status of the resource object (measured in
`agentcore-browser.cue` and `agentcore-memory.cue`; same wording as the companion design),
and the IAM policy name is the same on both backends (`scripts/check-iam-names.sh`,
check N2).

**Lockstep with appmod.** `global.oamIamBackend` is not an OAP batch: it has no OAP flag
and no OAP stage. At every stage of the L5 flag (section 8.2) it changes in the same
release as appmod's `oamIamBackend`, with the same expression: same known-value list, same
ACK allowlist, same label key, and, when appmod removes the L5 flag, the same
allowlist-only expression in the same release. An OAP release that pins an appmod release
carries the matching expression; a difference between the two is a bug, caught by the
tests below.

Consequences:

- With L5 unset, the four Policies stay upbound even when L2 is set, so Crossplane and
  its `iam` provider stay on that cluster. L7 set with L5 unset is a render error (3.6).
  #1348 L9 already requires every batch flag before Crossplane is removed (3.5).
- With L5 set and L2 unset, the Policies are ACK objects next to upbound chart
  identities. That is supported: only the attachment references the Policy object. L5 set
  with L7 unset is supported only on a cluster without `enable_agent_core` (3.6).
- The `IAMRoleSelector` for the `iam` group that a component instance emits (section 7)
  follows `oamIamBackend`, not the producer's batch.
- The L5 label key `enable_oam_ack` is a contract between the two repos, like the `kro-ack`
  value: a rename changes both registries in the same release.

Cross-repo tests, against the appmod `gitops/addons/registry/platform.yaml` at the pinned
appmod commit, mirrored by the appmod render test of the companion design's section 4.1:

- **Where they start.** They start in appmod-1, not in OAP-1. appmod-1 is the first PR
  where both keys exist: it adds appmod's `oamIamBackend` (or the KubeVela entry's
  `awsBackend` on the L5 flag) and pins OAP at OAP-1 or later, which adds
  `global.oamIamBackend`. On today's appmod `main` neither key exists, so the same test in
  OAP-1 could only fail or skip. OAP-1 carries no cross-repo test; OAP carries the same
  test from OAP-2 on, with appmod pinned at a commit that includes appmod-1. This keeps
  OAP-1 free of any appmod dependency.
- **Which appmod expression.** In appmod the KubeVela entry's `awsBackend` and
  `oamIamBackend` are the same expression on the same flag (companion design, section
  4.1). The test reads appmod's `oamIamBackend` key when it exists, else the KubeVela
  entry's `awsBackend` key, names the key it read in its output, and fails when neither is
  found, so it cannot pass with nothing to compare.
- **Same label key.** The test extracts the label keys read by OAP's `oamIamBackend` and
  by that appmod expression and fails unless they are the same single key.
- **Same value.** It renders both expressions for every `provider` value of 3.2 (known and
  unknown) with the L5 label absent, `"true"` and `"false"`, and fails on any row where
  they differ. It runs again on the allowlist-only form once the flag is removed (8.2),
  with the L5 label absent and with `enable_oam_ack: "false"`: absent must give the same
  value in both repos, and `"false"` on `kro-ack` must make both renders fail (companion
  design, section 4.4, stage 3). A flag removed in one repo only is caught by either row.

Mixed-flag matrix. Render on `provider: kro-ack` with `enable_agent_core: "true"`, with the
shipped Applications that use `eks-read-access` and `agentcore-memory` through `accessFor`,
unchanged: `platform/oam/examples/example-agent-agentcore-memory.yaml` plus an
`eks-read-access` component, and the appmod workshop `aiops-agent` Application rendered
from appmod `workshop/aiops-agent/chart` at the pinned appmod commit (its `eks-read-mcp`
attaches the chart's own `eks-read-access` Policy, its agent attaches the OAP
`agentcore-memory` component `aiops-agent-memory`). Rows marked "render error" are the
first two rules of 3.6:

| L2 `enable_oap_ack_identities` | L5 `enable_oam_ack` | L7 `enable_oap_ack_agentcore` | Policies | Attachment | AgentCore objects |
|---|---|---|---|---|---|
| unset | unset | unset | upbound | `RolePolicyAttachment` | upbound |
| set | unset | unset | upbound | `RolePolicyAttachment` | upbound |
| unset | set | set | ACK | Role `policyRefs` | ACK (`ack-agentcore`) |
| set | set | set | ACK | Role `policyRefs` | ACK |
| any | unset | set | render error (3.6, rule 1) | | |
| any | set | unset | render error (3.6, rule 2) | | |

The same render without `enable_agent_core` adds one row:

| L2 | L5 | L7 | Policies | Attachment | AgentCore objects |
|---|---|---|---|---|---|
| any | set | unset | ACK (`eks-read-access`, workshop) | Role `policyRefs` | none: the `agentcore-*` definitions are not installed, and the Application that uses `agentcore-memory` is refused with the error of 3.6 |

On `kind-crossplane` every combination renders the first row. Each row renders the
OAP components and the appmod traits together; the `scripts/check-iam-names.sh` harness
already renders both repos offline. The test fails when an attachment names a Policy object
that the same render does not contain in the attachment's API group (check N1 extended to
ACK `policyRefs`), when a row differs from the table, or when an error row renders. No PR
ships every producer, so the matrix is asserted in stages, one per PR; the stages and the
per-PR checks are in Appendix A.

The L5 flag is not enabled before the last stage passes on a pinned appmod/OAP pair: until
then it is set only on test installs, and no overlay, seed or documentation of either repo
sets it (companion design, section 4.1). The pinned pair (an appmod and an OAP commit) is
recorded in the OAP-3 PR body and in the body of the appmod PR that moves L5 to stage 2
(companion design, section 4.1), and checked by the L5 row of 8.2.

### 3.5 Clusters without Crossplane (#1348 L9)

OAP installs no Crossplane itself and reads neither `enable_crossplane` nor
`enable_crossplane_aws` today (measured with `git grep` on `main`). When appmod L9 removes
Crossplane from a kro-ack spoke, it must set **both** `enable_crossplane: "false"` and
`enable_crossplane_aws: "false"` on that spoke's secret, in the workshop and in the
Backstage spoke entries (companion design, section 10). It does so in two steps: step 1
sets `enable_crossplane: "false"` (Crossplane is uninstalled), step 2 later sets
`enable_crossplane_aws: "false"` (the bridge Pod Identity goes). The `crossplane` and
`crossplane-base` entries select on `enable_crossplane In [true]` alone, and
`enable_crossplane_aws` only gates the bridge Pod Identity (companion design, section 10).
So Crossplane is installed on a cluster only when its secret carries
`enable_crossplane: "true"`, whatever `enable_crossplane_aws` says. An **absent** label
means not installed: on the default kro spoke path the fleet-secret chart writes
`enable_<addon>: "true"` only for addons set to `true` and writes nothing for
`crossplane: false`, so a spoke under the L9 overlay carries neither label (companion
design, section 10). Only the fallback path stamps an explicit `"false"`.

On an L9 cluster every OAP object must render on ACK; an upbound object would be applied
and never reconciled. So:

- For OAP, the L9 entry condition is that `awsBackend`, `oamIamBackend` and
  `agentcoreBackend` are all `ack` on that cluster (or the addon is off), and that the
  Guardrails value chosen in OAP-3 is not Crossplane when guardrails are on.
- OAP-1 adds `global.crossplaneInstalled` to the registry, computed with the same test as
  the appmod selector `enable_crossplane In [true]`: `true` only when `enable_crossplane`
  is `"true"`, `false` when it is `"false"` or absent, whatever `enable_crossplane_aws`
  says. A chart that would render an `*.upbound.io` object while it is `false` fails the
  render with a message that names the batch flag to set, as for an unknown provider.
  Expression:
  `crossplaneInstalled: '{{ if eq (index .metadata.labels "enable_crossplane" | default "") "true" }}true{{ else }}false{{ end }}'`.
- **Render change for clusters without the label.** On `main` OAP ignores the label, so a
  cluster whose secret lacks `enable_crossplane` gets upbound objects today; with this rule
  it gets a render failure instead, unless every batch it uses is on `ack`. That is the
  intended behaviour (nothing reconciles those objects there), and the supported flows that
  need Crossplane carry the label: the environment overlays of both repos, OAP's and
  appmod-blueprints', set `crossplane: true` for `control-plane`, `dev` and `prod`
  (`gitops/overlays/environments/{control-plane,dev,prod}/enabled-addons.yaml` in each
  repo), which the fleet-secret chart turns into `enable_crossplane: "true"`; the appmod fallback path stamps it from the RGD
  default `"true"`. A cluster outside those flows that runs Crossplane must set the
  label; the OAP-1 PR body and release notes say so.
- The L9 test renders every OAP entry with every batch flag set and expects no
  `*.upbound.io` object in three cases: both labels absent on a kro-ack spoke with the L9
  overlay (default path), both labels `"false"` (fallback path, finished L9), and
  `enable_crossplane: "false"` with `enable_crossplane_aws: "true"` (between step 1 and
  step 2). In each case, with one batch flag unset, it expects a render failure. With
  `enable_crossplane: "true"` (and `enable_crossplane_aws` absent, `"true"` or `"false"`)
  it expects the normal render, because that cluster still runs Crossplane.

### 3.6 One value per definition: `agentcoreBackend: ack` requires `oamIamBackend: ack`

Each `agentcore-*` component holds two kinds of object: its AgentCore resource, which
follows `agentcoreBackend` (L7), and its workload Policy, which follows `oamIamBackend`
(L5, 3.4). With one definition set per backend and no branch inside a definition
(section 4.5), a component can follow only one value. Three rules make that value
unambiguous:

1. **`agentcoreBackend: ack` requires `oamIamBackend: ack` on the same cluster.** Every
   chart that reads `agentcoreBackend` (`crossplane-agentcore`, `ack-agentcore`,
   `oam-agent-components`) checks the pair in the shared helper and fails otherwise, with
   a message that names both flags: `enable_oap_ack_agentcore` is set, so
   `enable_oam_ack` must be set on this cluster too.
2. **On a cluster with `enable_agent_core`, `oamIamBackend: ack` requires
   `agentcoreBackend: ack`.** Otherwise the `agentcore-*` definitions (Crossplane set,
   chosen by `agentcoreBackend`) would emit an upbound Policy next to an ACK attachment,
   which never resolves (3.4). `oam-agent-components` receives the same
   `enable_agent_core` test as the `crossplane-agentcore` selector, and fails with a
   message that names `enable_oap_ack_agentcore`.
3. **On a cluster without `enable_agent_core` and with `oamIamBackend: ack`,
   `oam-agent-components` does not render the three `agentcore-*` definitions.** L5 alone
   is allowed there, for `eks-read-access` and the appmod producers. An Application that
   uses an `agentcore-*` component is refused: KubeVela reports that the component
   definition is not found, and names the component. The release notes of the PR that
   ships this rule (OAP-1) tell the user to enable `agent_core` together with L7. Without
   this rule, the Crossplane `agentcore-*` set would render an upbound Policy that the
   trait's ACK Role names in `policyRefs`, which never resolves. The workload would then
   likely lose its whole role, `eks-read-access` included (inferred: ACK does not sync a
   Role with an unresolved reference; to verify), where on `main` only the AgentCore calls
   fail.

So on an AgentCore cluster the `agentcore-*` definition set is chosen by `agentcoreBackend`,
which then always equals `oamIamBackend`, and the component's Policy is on the attachment's
backend by construction. `eks-read-access` follows `oamIamBackend`, and the
`decentralized-observability-identity` trait follows `awsBackend`. Rule 1 comes from the
review of this design; rules 2 and 3 follow from it and from the no-branch shape. The render
test of 3.2 adds every flag pair of rules 1 and 2, expects their two error messages, and
checks that rule 3 renders no `agentcore-*` definition.

Consequence for the rollout, as the companion design's L5 row states it (section 4.4): on
installs whose fleet-config enables `agent_core`, L5 reaches stage 2 only with L7 (the seed
writes `enable_oam_ack` there together with `enable_oap_ack_agentcore`, and L7 reaches
stage 2 only with L5), and L5 stage 3 requires L7 at stage 2 or later. In the other
direction, L7 stage 3 requires L5 at stage 3 in the same release or earlier (rule 1):
once the L7 flag is removed, `agentcoreBackend` is `ack` on every `kro-ack` cluster, so
`oamIamBackend` must already be `ack` there. Every shipped environment overlay of OAP and of the
appmod workshop enables `agent_core`, so on those installs L5 waits for L7 in practice.

After install: a cluster installed with L5 and without `agent_core` that enables
`agent_core` later fails the render (rule 2) until the L7 label is set. The user sets
`oap_ack_agentcore: true` in the same fleet-config change that enables `agent_core`. The
cluster had no AgentCore objects, so the ACK path creates them as at a fresh install, and
nothing is handed over between backends.

## 4. Charts in scope

Paths are relative to `gitops/addons/charts/` on `main`, except the CUE sources.

The OAM definitions have a source of truth outside the chart (measured): the `.cue` files
under `platform/oam/definitions/components/` and `platform/oam/definitions/traits/`.
`platform/oam/generate.sh` renders them into `oam-agent-components/templates/`
(`oam-agent-components/README.md`), and CI (`.github/workflows/isolation-matrix.yml`)
watches the `.cue` paths. A change to an OAM definition is made in the `.cue` file, and the
template is regenerated; editing the template alone is overwritten by the next run.

### 4.1 Identities (Role + PodIdentityAssociation)

| Chart | File | Upbound kinds | On `ack` |
|---|---|---|---|
| otel-collector | `otel-collector/templates/pod-identity.yaml` | Role, PodIdentityAssociation | ACK Role + PodIdentityAssociation |
| bifrost | `bifrost/templates/pod-identity.yaml` | Role, PodIdentityAssociation | ACK Role + PodIdentityAssociation |
| langfuse | `langfuse/templates/pod-identity.yaml` | Role, PodIdentityAssociation | ACK Role + PodIdentityAssociation. Open PR #202 adds `langfuse/templates/s3-blob-store.yaml`: a kro `S3BucketApp` instance when `s3.manageBucket` is true, the default (the appmod RGD creates the ACK Bucket and its `IAMRoleSelector`; the chart renders neither), and, on every provider, a second upbound Role and two PodIdentityAssociations (`langfuse-s3`, `langfuse-worker-s3`) for the S3 pod role. It also edits `gitops/addons/registry/observability.yaml`. If #202 merges first, OAP-1 converts that Role and those PodIdentityAssociations too |
| agent-gateway | `agent-gateway/templates/guardrail-iam.yaml` (guardrails on) | Role, PodIdentityAssociation | ACK Role + PodIdentityAssociation. Not in the #1348 L2 flag table today: OAP-1 adds `guardrail-iam` to that table under `oap_ack_identities` |
| oam-agent-components | `oam-agent-components/templates/cw-observability-role.yaml` | Role, PodIdentityAssociation | ACK Role + PodIdentityAssociation |
| oam-agent-components | source `platform/oam/definitions/traits/decentralized-observability-identity.cue`, generated `oam-agent-components/templates/decentralized-observability-identity.yaml` | PodIdentityAssociation | ACK PodIdentityAssociation |
| oam-agent-components | source `platform/oam/definitions/components/eks-read-access.cue`, generated `oam-agent-components/templates/eks-read-access.yaml` | Policy | ACK Policy, on `oamIamBackend` (the attachment's value, 3.4), not on `awsBackend` |
| oam-agent-components | sources `platform/oam/definitions/components/agentcore-browser.cue`, `agentcore-code-interpreter.cue`, `agentcore-memory.cue`, generated `agentcore-browser.yaml`, `agentcore-code-interpreter.yaml`, `agentcore-memory.yaml` | Policy | ACK Policy, in the ACK set chosen by `agentcoreBackend`, which 3.6 keeps equal to `oamIamBackend` on AgentCore clusters |
| crossplane-agentcore | `crossplane-agentcore/templates/03-pod-identity.yaml` | Role, PodIdentityAssociation | follows `awsBackend` while the Crossplane AgentCore provider is rendered (#1348 L2); not rendered once `agentcoreBackend` is `ack`, which removes the provider |
| crossplane-agentcore | `crossplane-agentcore/templates/04-bedrock-provider.yaml` (guardrails on) | Role, PodIdentityAssociation | not rendered when `agentcoreBackend` is `ack` (the whole chart is empty), or on the Guardrails value chosen in OAP-3 (open question 11); replaced by the Guardrails Job identity in `ack-agentcore` (section 6) |

Field mapping (measured on the upstream CRDs):

| Topic | Upbound | ACK |
|---|---|---|
| Region | `spec.forProvider.region` | `services.k8s.aws/region` annotation, or the capability's region |
| Credentials | `providerConfigRef` | none; the role is chosen by an `IAMRoleSelector` per namespace and API group |
| External name | `crossplane.io/external-name` | `spec.name` (PodIdentityAssociation: no `spec.name`, see section 8.1) |
| Role policies | Role + RolePolicyAttachment + RolePolicy | one Role with `policies[]`, `policyRefs[]`, `inlinePolicies{}` |
| PodIdentityAssociation | `clusterName`, `roleArn`/`roleArnRef` | `namespace`, `serviceAccount` (required), `clusterName`, `roleARN`/`roleRef` (same namespace only) |

Where the ACK objects live: the chart identities are rendered **on the hub, in the target
cluster's namespace**, where appmod already routes the `iam` and `eks` API groups to
cluster-management roles. This is the pattern appmod already uses for its own ACK pod
identities. A chart that runs on a spoke therefore needs its identity rendered by a hub
entry (for example a `<chart>-identity` registry entry with a hub destination). The
alternative, ACK objects on the spoke, is rejected: the spoke has no role selectors for
those namespaces, and the capability role alone cannot create these roles.

### 4.2 AgentCore Browser, Code Interpreter and Memory

Today (measured): `crossplane-agentcore/templates/10-xrds.yaml` defines three XRDs in the
`agentplatform.aws.example.com` group, `11-compositions.yaml` composes one upbound object
each, and `20-claims.yaml` renders the chart's default claims (`AgentCoreMemory`,
`AgentCoreBrowser`, `AgentCoreCodeInterpreter`). The provider itself comes from
`01-provider.yaml`. The OAM components render upbound objects directly in CUE
(`agentcore-browser.cue`, `agentcore-code-interpreter.cue` and `agentcore-memory.cue` under `platform/oam/definitions/components/`, generated into the chart).

On `ack`, as in #1348 L7, the AgentCore claims move to a **new `ack-agentcore` chart** with
**its own registry entry**, and the `crossplane-agentcore` entry keeps its selector:

- The `ack-agentcore` entry is selected by a pure AND: `enable_agent_core`,
  `provider In [kro-ack]` and `enable_oap_ack_agentcore`. It cannot remove anything from
  another provider.
  The `enable_oap_ack_agentcore` term exists only while the L7 flag exists. The release
  that removes the flag (8.2, stage 3) drops that term in the same change, so the entry
  becomes `enable_agent_core` and `provider In [kro-ack]`: from that release
  `agentcoreBackend` is `ack` on every `kro-ack` cluster and `crossplane-agentcore` renders
  nothing there, so an entry that still required the label would leave a fresh install
  without it with no AgentCore objects at all, and no error.
- The existing `crossplane-agentcore` entry keeps its selector and receives the computed
  `agentcoreBackend`. When the value is `ack`, the chart renders nothing: no provider, no
  XRDs, Compositions or claims (an empty Application stays Healthy; `allowEmpty: true` is
  the OAP default, per #1348). Its render with `crossplane` is unchanged.

The `ack-agentcore` chart renders one kro RGD per kind that **keeps the current interface**.
The Memory sample below is the case with strategies; where the strategy names are turned
into `spec.memoryStrategies[]` (RGD template or CUE) is open question 15:

```yaml
apiVersion: kro.run/v1alpha1
kind: ResourceGraphDefinition
metadata:
  name: agentcorememory.kro.run
spec:
  schema:
    apiVersion: v1alpha1
    kind: AgentCoreMemory            # same kind and spec.parameters as the XRD
    spec:
      parameters:
        name: string
        region: string
        description: string | default=""
        eventExpiryDuration: integer | default=30
        # names of the long-term strategies the component requested
        # (semantic, userPreference, summary); empty for no strategies
        strategies: '[]string | default=[]'
        tags: 'map[string]string | default={}'
    status:
      id: ${memory.status.id}
      arn: ${memory.status.ackResourceMetadata.arn}
      # For the agentcore-memory component (below): the upbound Memory's id path, set
      # from ACK status.id as soon as ACK writes it and kept through every later status
      # (UPDATING included); readiness is a separate field, not an empty id.
      atProvider:
        id: '${memory.status.?id.orValue("")}'
      # usable memory AND every requested strategy ACTIVE with an id (4.2, readiness)
      ready: '${memory.status.?status.orValue("") in ["ACTIVE", "UPDATING"] && schema.spec.parameters.strategies.all(n, memory.status.?strategies.orValue([]).exists(x, x.name == n && x.status == "ACTIVE" && x.?strategyID.orValue("") != ""))}'
  resources:
    - id: memory
      template:
        apiVersion: bedrockagentcorecontrol.services.k8s.aws/v1alpha1
        kind: Memory
        metadata:
          name: ${schema.metadata.name}
          annotations:
            services.k8s.aws/region: ${schema.spec.parameters.region}
        spec:
          name: ${schema.spec.parameters.name}
          description: ${schema.spec.parameters.description}
          eventExpiryDuration: ${schema.spec.parameters.eventExpiryDuration}
          # memoryStrategies: one entry per name in schema.spec.parameters.strategies,
          # mapped as in the CUE block at the end of this section (open question 15)
          tags: ${schema.spec.parameters.tags}
```

What stays the same for teams: `kind`, `spec.parameters`, the `id` and `arn` status
fields, and the `status.atProvider` paths that the OAM components read (below). The
`networkMode` enums are the AgentCore API's on both backends: a Browser accepts `PUBLIC`
and `VPC`, a CodeInterpreter `PUBLIC`, `SANDBOX` and `VPC` (measured in the AgentCore
Control API reference, `BrowserNetworkConfiguration` and
`CodeInterpreterNetworkConfiguration`). The Browser XRD on `main` listed `SANDBOX`, which
the API rejects on Crossplane too; this revision drops it from
`crossplane-agentcore/templates/10-xrds.yaml`, so the Browser XRD and the Browser RGD both
accept `PUBLIC` (`VPC` needs a `vpcConfig` that neither exposes yet). One cluster
annotation, `agent_core_network_mode`, sets `networkMode` for both the Browser and the
CodeInterpreter claims (`gitops/addons/registry/agentcore.yaml`, `20-claims.yaml`), so a
cluster that sets it to `SANDBOX` now has its Browser claim refused at admission by the
XRD, where the AgentCore API refused it before; the CodeInterpreter claim still accepts it.
`networkConfiguration` is required on the ACK Browser. What changes:

- The API group becomes `kro.run`, distinct from `agentplatform.aws.example.com`, so both
  charts can coexist (#1348 L7). The managed kro controller only watches that group
  (comment in `agent-sandbox-lambda/values.yaml`). The only producer of these claims found
  in OAP is `20-claims.yaml`; the `ack-agentcore` chart renders the equivalent default
  instances.
- Claims are namespaced on `main` (`namespace: {{ .Release.Namespace }}`, which is
  `crossplane-system` per `gitops/addons/registry/agentcore.yaml`). The `ack-agentcore`
  entry has its own destination namespace, which must be routed to the AgentCore
  management role by an `IAMRoleSelector` for `bedrockagentcorecontrol` (section 7).
  Proposed: a dedicated namespace (for example `agentcore`), because `crossplane-system` on
  a cluster without Crossplane is misleading; decided in OAP-3 (open question 6).
- There is no connection secret. The claims write `<project>-memory-conn`,
  `<project>-browser-conn` and `<project>-code-interpreter-conn` (`20-claims.yaml`), and
  nothing else in OAP references them (measured with `git grep`). Readers outside OAP are
  unknown; the OAP-3 PR body asks for them.
- Immutability (measured on the upstream CRDs, `x-kubernetes-validations` "Value is
  immutable once set"): `name` on all three kinds; `description`, `networkConfiguration`,
  `executionRoleARN` and `certificates` on Browser and CodeInterpreter; also `recording`,
  `browserSigning` and `enterprisePolicies` on Browser; `encryptionKeyARN` on Memory. The
  API server rejects a change to one of these fields, ACK does not recreate the resource,
  and the kro instance reports the error while the AWS resource stays as it is. A change
  needs a new object name (delete, then create). Today the claim's `description` embeds
  the cluster and project names (`20-claims.yaml`), so renaming either one takes that path.

The OAM components keep their API, and the Applications that use them stay unchanged. On
`ack` the cluster installs the ACK set of the `agentcore-*` definitions, with the same
names and the same parameter contract as the Crossplane set (section 4.5); the set is
chosen by `agentcoreBackend`, in the same PR (OAP-3) as the removal of the Crossplane
AgentCore provider: #1348 L7 requires them to switch together, because a cluster without
the provider would leave the components' upbound resources without a controller. The
workload Policy of each component is in the same set: section 3.6 guarantees that
`oamIamBackend`, the value of its `accessFor` attachment (3.4), is `ack` wherever that set
is installed on an AgentCore cluster. Each instance of the ACK set also emits local
`IAMRoleSelector`s with a `resourceLabelSelector` for that instance (section 7), for
`bedrockagentcorecontrol` and for `iam`.

**Outputs and health checks stay compatible.** Consumers read the component output by the
upbound status paths, and ACK exposes other fields (measured on `main` and on the
`bedrockagentcorecontrol-controller` v1.22.0 and `iam-controller` v1.14.0 CRDs):

| Component | Path read today | Read by | ACK field |
|---|---|---|---|
| `agentcore-memory` | `status.atProvider.id`; each `MemoryStrategy`'s `status.atProvider.memoryStrategyId` | `valueFrom: output.status.atProvider.id` in `platform/oam/examples/example-agent-agentcore-memory.yaml:28` and in appmod `workshop/aiops-agent/chart/files/aiops-agent-app.yaml:64`; the component's `healthPolicy` and `customStatus` | `Memory` `status.id`; `status.status`; strategies inline, each in `status.strategies[]` with `strategyID` and `status` (no `MemoryStrategy` object) |
| `agentcore-browser` | `status.atProvider.browserId` | `healthPolicy`, `customStatus` | `Browser` `status.id` |
| `agentcore-code-interpreter` | `status.atProvider.codeInterpreterId` | `healthPolicy`, `customStatus` | `CodeInterpreter` `status.id` |
| `eks-read-access` (on `oamIamBackend`, 3.4) | `status.atProvider.arn` | `healthPolicy` | `Policy` `status.ackResourceMetadata.arn` |

A `valueFrom` in an Application cannot be switched by the platform, so pointing the ACK
definition's output at an ACK object directly would leave the memory id empty and the
agent's input unset. The rule is therefore:

- On `ack`, the `output` of each `agentcore-*` component is an instance of the matching
  `ack-agentcore` RGD in the Application's namespace, not the ACK object. Its status
  exposes the upbound path, filled from the ACK field: `atProvider.id` (Memory),
  `atProvider.browserId` (Browser), `atProvider.codeInterpreterId` (CodeInterpreter).
  kro accepts nested status objects built from CEL (measured in the kro documentation,
  "Structured Status Fields"; to verify on the managed kro version, open question 15).
- **The id is not a readiness signal.** Each `atProvider` path is filled from ACK
  `status.id` with the optional form (`status.?id.orValue("")`) and is never cleared
  after ACK writes it, as the upbound `atProvider.id` stays set once the Memory exists.
  Gating the id on a status would empty the `valueFrom` of the unchanged Applications,
  and so the agent's `memoryId`, during every `UPDATING` of the Memory and whenever a
  strategy is added (`CREATING`). The AgentCore Control API lists `CREATING`, `ACTIVE`,
  `FAILED`, `DELETING` and `UPDATING` for a Memory, `CREATING`, `ACTIVE`, `DELETING` and
  `FAILED` for a memory strategy, and `CREATING`, `CREATE_FAILED`, `READY`, `DELETING`,
  `DELETE_FAILED` and `DELETED` for a Browser and a CodeInterpreter (measured in the API
  reference, `Memory`, `MemoryStrategy`, `GetBrowser`, `GetCodeInterpreter`).
- **Readiness is a separate RGD status field**, `ready`:
  - Memory: `status.status` in `ACTIVE` or `UPDATING` (an update keeps a usable memory,
    as on `crossplane`, where the component stays Healthy while the Memory updates), and
    every strategy name the component requested is in `status.strategies[]` with a
    `strategyID` and status `ACTIVE`, written for example
    `schema.spec.parameters.strategies.all(n, memory.status.?strategies.orValue([]).exists(x, x.name == n && x.status == "ACTIVE" && x.?strategyID.orValue("") != ""))`.
    A strategy in `CREATING` makes the component unhealthy without touching the id, as
    a pending `MemoryStrategy` does on `crossplane` through `_pending`.
  - Browser and CodeInterpreter: `status.status == "READY"`.
- **Each set has its own health policy**: in the ACK set, `isHealth` is
  `atProvider.<id> != "" && status.ready`; in the Crossplane set it is today's text, byte
  for byte (the Memory one keeps its `_pending` MemoryStrategy check). The `customStatus`
  reads `atProvider.<id>` in both sets.
- The ACK `eks-read-access` definition emits an ACK `Policy` directly (no RGD: its output
  is read only by its own health policy), and its health policy reads
  `status.ackResourceMetadata.arn`; the Crossplane one keeps `status.atProvider.arn`.
- The RGD template copies onto the ACK object the label that the component instance's
  local `IAMRoleSelector` matches (section 7), so the selector still covers only that
  instance. To verify: the managed kro capability's RBAC lets it create
  `bedrockagentcorecontrol` objects in application namespaces.
- The components need the `ack-agentcore` RGDs installed, as on `crossplane` they need the
  provider from `crossplane-agentcore`; both come from entries selected by
  `enable_agent_core`.

The output, status and health checks of this section are listed for the OAP-3 PR body in
Appendix A.

`agentcore-memory` turns its separate `MemoryStrategy` objects into the
`spec.memoryStrategies[]` list of the ACK `Memory`, which the RGD instance renders from
the strategies the component passes (where the mapping below lives, in the CUE or in the
RGD template, is open question 15):

```cue
memoryStrategies: [for s in parameter.strategies {
    if s == "semantic" {semanticMemoryStrategy: {name: s, namespaces: ["/facts/{actorId}/"]}}
    if s == "userPreference" {userPreferenceMemoryStrategy: {name: s, namespaces: ["/preferences/{actorId}/"]}}
    if s == "summary" {summaryMemoryStrategy: {name: s, namespaces: ["/summaries/{actorId}/{sessionId}/"]}}
}]
```

The namespaces above are illustrative; the PR keeps whatever the CUE renders today.

### 4.3 Guardrails and AMP rules

| File | Upbound kind | ACK equivalent |
|---|---|---|
| `crossplane-agentcore/templates/05-guardrails.yaml` | `bedrock` Guardrail, GuardrailVersion | **none** (section 6) |
| `crossplane-agentcore/templates/04-bedrock-provider.yaml` | `provider-aws-bedrock` | not rendered when `agentcoreBackend` is `ack` (the whole chart is empty), or on the Guardrails value chosen in OAP-3 (open question 11) |
| `agent-gateway/templates/guardrail-amp-rules.yaml` | `amp` RuleGroupNamespace | on `ack` (value chosen in OAP-3, open question 11): `prometheusservice` RuleGroupsNamespace (fields to compare) |
| `agent-gateway/templates/guardrail-binder.yaml`, `agent-gateway/files/bind-guardrails.py` | reads `bedrock.aws.upbound.io` Guardrail (`status.atProvider.guardrailId`) and GuardrailVersion (`status.atProvider.version`) through the Kubernetes API, and binds only a version built from the current spec (observed description equals the desired one) | on `ack` (value chosen in OAP-3, open question 11), must get the id, the version and the same "built from the current spec" check from the new source (section 6) |

### 4.4 Option compared: conditional templates or a kro RGD

| Criterion | Conditional templates per chart | kro RGD with the current interface |
|---|---|---|
| Identities | two flat objects per chart, same AWS name | an extra layer with no benefit |
| AgentCore claims | the claims would disappear | keeps the claim API |
| OAM CUE | rejected: an ACK branch inside each definition puts two engines in one file (section 4.5) | an extra layer with no benefit |
| Extra controllers | none | none (managed kro) |
| Tests | helm render per backend | helm render plus an RGD dry run |

**Recommendation:** conditional templates for the chart identities; one definition set per
backend for the OAM definitions (section 4.5); a kro RGD only for the three AgentCore
claims, which are the one public API worth keeping.

### 4.5 OAM definitions: one set per backend, one shared contract

The review of the companion design settled the shape of the OAM definitions
(aws-samples/appmod-blueprints#1405: option (b), with the shared contract of option (c);
the companion design's sections 2 and 8 change to match): no branch inside a definition.
Each backend has its own set of definitions, with the same names, and a cluster installs
one set. OAP uses the same shape:

- **Sources.** For each definition `<name>`:
  - `platform/oam/definitions/contract/<name>.cue`: the developer `parameter` block,
    written as `close({...})`, and the AWS and IAM names derived from it (memory name,
    role and policy names, the rule `scripts/check-iam-names.sh` checks). Both sets import
    it, so both produce the same names and a cluster keeps its AWS resources when it
    changes set at a fresh install.
  - `platform/oam/definitions/crossplane/<name>.cue`: today's outputs, health policy and
    custom status, unchanged. The current `components/` and `traits/` sources split into
    `contract/` and `crossplane/`; the rendered Crossplane set is byte-identical to
    `main` (section 9).
  - `platform/oam/definitions/ack/<name>.cue`: the ACK outputs, health policy and custom
    status only. A definition with no ACK objects (`agent`, `mcp-server`, `sandbox`,
    `gateway-identity`) has no backend split and stays as it is.
- **Generation.** `platform/oam/generate.sh` joins `contract/<name>.cue` with
  `crossplane/<name>.cue` or `ack/<name>.cue`, runs `cue vet` on each joined file, then
  `vela def render`, into `oam-agent-components/templates/crossplane/` and
  `oam-agent-components/templates/ack/`. `cue vet` catches an implementation that adds a
  developer parameter to the closed contract, which `vela def render` alone does not.
- **Which set a cluster installs.** Each generated file starts with one guard on the one
  value that governs the definition: `oamIamBackend` for `eks-read-access`,
  `agentcoreBackend` for the three `agentcore-*` components (3.6), `awsBackend` for the
  `decentralized-observability-identity` trait. One ComponentDefinition or
  TraitDefinition per name renders on any cluster.
- **Spike first.** The companion design asked for a spike on one component before the
  full rewrite; in OAP the first commit of OAP-2 is that spike on `eks-read-access`, the
  smallest definition with an ACK object.

The render checks for this shape (one definition per name, parameter parity between the
two sets, Crossplane set equal to `main`, `cue vet` with a mutation that adds a parameter
in one backend file) are listed for the OAP-2 and OAP-3 PR bodies in Appendix A.

## 5. Gaps with no ACK equivalent

Checked against the managed capability and the latest upstream controller releases
(measured):

| Resource | Status | Handling |
|---|---|---|
| Bedrock Guardrail, GuardrailVersion | `bedrock.services.k8s.aws` has only InferenceProfile | section 6 |
| AgentCore OAuth2CredentialProvider, TokenVaultCMK | not among the 15 `bedrockagentcorecontrol` kinds | not rendered by OAP today; documented as Crossplane-only |
| AgentCore MemoryStrategy | no separate kind | `spec.memoryStrategies[]` of Memory; not a gap |
| Amazon Managed Grafana workspace | no ACK `grafana` group | gap on the appmod side only; OAP renders no `grafana.aws.upbound.io` object |

## 6. Guardrails: options

Guardrails are off by default. They turn on only when `enable_agent_guardrails`,
`enable_agent_gateway` and `enable_agent_core` are all `true`
(`gitops/addons/registry/agentcore.yaml`). The chart then installs `provider-aws-bedrock`
and two kinds: Guardrail and an immutable GuardrailVersion per catalog revision. The
agent-gateway binder reads the guardrail id and version through the Kubernetes API, and
binds a version only when it was built from the current spec (`agent-gateway/files/bind-guardrails.py`).

| Option | What runs permanently on an `ack` cluster | Pros | Cons |
|---|---|---|---|
| A. Reduced Crossplane: keep Crossplane core and `provider-aws-bedrock` only when guardrails are on | Crossplane core, RBAC manager, provider family, bedrock provider: about 1.4 GiB of declared requests (inferred) | no new code | keeps Crossplane on clusters that otherwise do not need it; needs a "bedrock only" Crossplane install mode on the appmod side |
| B. Idempotent Job (or CronJob) that calls `CreateGuardrail`, `UpdateGuardrail` and `CreateGuardrailVersion`, rendered only on `ack` (value chosen in OAP-3, open question 11) | nothing; one short-lived pod per sync | no Crossplane dependency; the Job, its identity and the catalog it reads are rendered by `ack-agentcore` (the catalog keeps the `crossplane-agentcore/values.yaml` format) | idempotence and drift handling are ours; reconciliation is periodic, not continuous; deletion needs an Argo CD `PreDelete` hook, whose support in the managed Argo CD version is to verify (fallback: a ConfigMap that owns a finalizer, or a documented manual delete); the Job must publish the guardrail id, the version number and the description it built the version from (for example in a ConfigMap), and the binder must read them and keep its "built from the current spec" check |
| C. Wait for a Guardrail kind in the ACK bedrock controller | nothing | the right long-term target | no date; blocks the goal |

**Recommendation: B on `ack` (value chosen in OAP-3, open question 11), Crossplane unchanged on kind-crossplane, and C when
ACK ships the kind.** Guardrails are off by default and the objects change rarely, so a
full Crossplane stack for two kinds is out of proportion. If B is rejected, A applies on
`ack` clusters with guardrails on.

When `agentcoreBackend` is `ack`, `crossplane-agentcore` renders nothing (#1348 L7), its
Guardrail objects and bedrock provider included. So the chart that carries Guardrails on
such a cluster is `ack-agentcore`, never `crossplane-agentcore`: it renders the Job of
option B and, if B is rejected, the reduced `provider-aws-bedrock` and the Guardrail objects
of option A. `agent-gateway`, which already holds `guardrail-iam.yaml` and
`guardrail-binder.yaml`, is an alternative home for the same objects.

The Job gets its own identity (ACK Role and PodIdentityAssociation, same scope as today's
bedrock provider role), rendered by the same chart.

## 7. Permissions on `ack` clusters

Placement follows #1348 (L1b, L2 and L7). Each selector below has one owner, and a scope
(namespace, API group) is never matched twice unless a `resourceLabelSelector` separates
the resources, the one-selector-per-scope rule of #1348.

- Chart identities rendered on the hub in the target cluster's namespace use the existing
  `iam` and `eks` role selectors. Nothing new.
- Resources emitted by OAM definitions in an application namespace (the identity
  definitions in L2, the `agentcore-*` components in L7) use **local** `IAMRoleSelector`s,
  with a `resourceLabelSelector` per instance, emitted by the OAP components themselves in
  OAP-2 and OAP-3 (#1348 L2 "Placement" and L7). There is no per-namespace selector for
  these groups. Open PR #202 fits this rule: its selector, created by kro from the appmod
  S3BucketApp RGD (not by the chart), covers only the `s3` group and only the Bucket the
  instance labels, so it overlaps none of the `iam`, `eks` or `bedrockagentcorecontrol`
  selectors above.
- AgentCore needs a cluster-management role for `bedrockagentcorecontrol`, created in
  #1348 L1b (Taskfile path proposed, ACK-created path as alternative, decided in maintainer
  review), when L0 gives the D5 go. Proposed name, from #1348 L1b:
  `<prefix>-cluster-mgmt-bedrockagentcore`, scoped to Browser, Code Interpreter and Memory
  resources. Its selector in the namespace of the `ack-agentcore` instances comes with it.
  The exact IAM action names are to verify in the Service Authorization Reference.

### 7.1 Least privilege for the role selectors OAP emits

OAP-2 and OAP-3 emit `IAMRoleSelector` objects for application namespaces. A selector
decides which IAM role the ACK controller uses for the objects it matches, so it is part
of the permission model, not plumbing. Requirements, which each of those PRs states in its
body and tests where a render can show it:

1. **What is admitted in application namespaces.** OAP follows the companion design,
   section 8.1, requirements 4 and 5, which hold on every delivery path and whoever
   submits the request:
   - requirement 4: an admission rule on `core.oam.dev` `Application` objects accepts only
     the component, trait, policy and workflow step types on the allowed list; every
     definition the `oam-agent-components` chart ships, including those of this document,
     joins that list as a platform definition;
   - requirement 5: an admission rule on `IAMRoleSelector` and ACK `iam` `Role` objects in
     application namespaces, keyed on the API groups a selector lists, applied whoever
     creates them. The role each API group must name is the one item 2 below gives.

   RBAC is a second layer, as in the companion's requirements 1 and 2: tenant roles in
   application namespaces grant no write verb on `IAMRoleSelector`, on
   `iam.services.k8s.aws` kinds or on `eks.services.k8s.aws` `PodIdentityAssociation`, and
   none on the AgentCore kinds either: `bedrockagentcorecontrol.services.k8s.aws` objects
   and the `kro.run` AgentCore instances (`AgentCoreMemory`, `AgentCoreBrowser`,
   `AgentCoreCodeInterpreter`) that the ACK definitions create. Those are created only
   through the platform definitions that requirement 4 admits, with the labels the
   definition sets. The
   selectors and ACK `Role`s the OAP definitions emit are written to pass requirement 5,
   and the OAP-2 and OAP-3 tests check it (below). A `resourceLabelSelector` separates
   instances from each other; it is not an authorization boundary, because whoever writes
   a resource also writes its labels.
2. **Which role a selector may name.** Never the cluster-management `iam` role used for
   platform identities on the hub. The role comes from platform configuration (registry
   value from the cluster secret), never from a parameter an application sets, and it is a
   dedicated, bounded role per API group, as companion requirement 5 lists them:
   - `iam` (and `eks`): the application role the companion design proposes
     (`<prefix>-cluster-mgmt-iam-apps`, delivered by its appmod-1 and appmod-1b PRs),
     which may create and update only roles under the name or path prefix reserved for
     application roles, and managed policies only at the reserved policy ARNs (a policy
     path kept for application policies), and may attach only those policies and the
     named list of AWS managed policies the platform's RGDs attach (`iam:PolicyARN`,
     never `arn:aws:iam::aws:policy/*`); the OAP definitions attach no AWS managed policy
     (measured: no `arn:aws:iam::aws:policy` in `platform/oam/definitions`), and the
     companion's requirement 6 gives the actions and the list;
   - `bedrockagentcorecontrol`: the AgentCore management role of #1348 L1b (section 7,
     `<prefix>-cluster-mgmt-bedrockagentcore`, name proposed there). It must be scoped to
     the Browser, Code Interpreter and Memory resources the instances create, under a
     name prefix reserved for them (to verify when L1b defines its policy).
3. **Permissions boundary.** Every IAM role created through such a selector must carry the
   platform's permissions boundary, and the bounded role enforces it with an
   `iam:PermissionsBoundary` condition on role creation and on role policy changes, and
   cannot remove or change the boundary. Policy writes cannot carry that condition: in the
   Service Authorization Reference, `CreatePolicy` supports only the `aws:RequestTag`,
   `aws:ResourceTag` and `aws:TagKeys` keys and `CreatePolicyVersion` only
   `aws:ResourceTag`. They are scoped by resource to the reserved policy ARNs instead, and
   every ACK `Policy` the OAP definitions emit sets `spec.path` to the reserved path (its
   name keeps the shared rule, `scripts/check-iam-names.sh`). Through the roles that
   application namespaces can reach (the apps role and the pipeline role), a
   reserved-path policy can only be attached to a bounded role, so the boundary still caps
   what it grants; platform roles outside their reach (the hub cluster-management `iam`
   role, the capability role) are not bound by this. The boundary itself is defined on the
   appmod side, in the open issue
   aws-samples/appmod-blueprints#1330; OAP only consumes its ARN from
   platform configuration.
4. **Policy content.** The Policy documents OAP emits are fixed by the definitions (their
   actions and resource types are written in the `.cue` sources); application parameters
   only select names within the install's scope, as today.

Tests: a render check that no emitted selector names the cluster-management role, that the
role comes from a platform value, that each selector names the role of item 2 for every API
group it lists (`iam` and `bedrockagentcorecontrol` cases), and that every selector has a
`resourceLabelSelector`. A server-side dry run of the `agentcore-*` examples on `ack` against
the companion's requirement 5 rule accepts them.
The application role comes from appmod-1 and appmod-1b and the boundary from #1330
(companion design, section 8.1); the AgentCore management role stays in #1348 L1b. OAP-2
and OAP-3 do not start before the roles and the boundary they need exist (section 11).

## 8. Switching model

**Plan: fresh installs only**, as in #1348 (decision D6 and "Switching on and rolling
back"):

- **Test switch.** A fresh environment with the batch flag set in fleet-config before the
  install.
- **Default switch.** Once the batch is validated, new `kind-kro-ack` installs get the
  flag as the companion design, section 4.4 (stage 2) defines it, so existing installs
  never flip on an upgrade. Criteria per batch, and when the flag goes away: section 8.2.
- **No in-place switch of a live cluster.** OAP Applications default to `prune: true`
  (`gitops/addons/registry/_defaults.yaml`). Setting the flag on a live cluster would make
  Argo CD delete the upbound Role (hence the IAM role) while ACK creates the same name: a
  window without credentials and two controllers on one IAM name.
- **Rollback.** Flag never set: restore the previous addons revision; the flag-absent
  render equals `main`. Flag set: remove the key from fleet-config and reinstall a fresh
  environment.

### 8.1 Future option, not planned: in-place handover

Described so that a later PR can build on it; no OAP PR in section 11 implements it. AWS
resources would not move; only their Kubernetes owner would change. Per chart, one cluster
first:

1. **Observe, then orphan.** On `ack`, the chart renders its upbound objects one last
   time with `managementPolicies: ["Observe"]`, `deletionPolicy: Orphan` and
   `argocd.argoproj.io/sync-options: Prune=false`. Crossplane stops writing, and deleting
   the object will not touch AWS. Check each managed resource shows the new policy.
2. **Adopt with ACK.** The ACK objects carry
   `services.k8s.aws/adoption-policy: adopt-or-create` and the same AWS names. Where the
   identifier is not the name, `services.k8s.aws/adoption-fields` gives it:
   PodIdentityAssociation by `clusterName`, `namespace` and `serviceAccount`; a managed
   Policy by ARN; Browser, Code Interpreter and Memory by the `id` read from the upbound
   object's status before the switch. Without the id, `adopt-or-create` could create a
   duplicate (to verify). Upstream eks-controller supports the PodIdentityAssociation
   lookup from v1.16.0 (`ListPodIdentityAssociations`); that the eks controller inside the
   managed capability includes it is to verify, otherwise adoption fails on the existing
   association.
3. **Check.** `ACK.Adopted=True`, `ACK.ResourceSynced=True`, the same AgentCore ids, and no
   `Create*` call for those names in CloudTrail.
4. **Clean up on that cluster.** Delete the orphaned upbound objects, then the provider,
   Compositions and XRDs **on that cluster only**. The charts keep rendering them on
   `crossplane`.

Rollback. In both cases, first set `services.k8s.aws/deletion-policy: retain` on the ACK
objects, then switch the cluster back to `crossplane`.

- **Before step 4** (the upbound objects still exist): set `managementPolicies` back to
  `["*"]` and `deletionPolicy` back to its previous value. Crossplane resumes on the same
  objects; nothing is created.
- **After step 4** (the upbound objects were deleted): a re-rendered upbound object must
  carry `crossplane.io/external-name` with the identifier read from the ACK status
  (`status.id` for Browser, CodeInterpreter and Memory, `status.associationID` for a
  PodIdentityAssociation, the role or policy name for IAM). On `main` several objects set
  no external name (measured with `git grep external-name`): the AgentCore Memory, Browser
  and CodeInterpreter, every upbound PodIdentityAssociation, the bifrost and agent-gateway
  roles, and the CUE `MemoryStrategy` objects. Without one, Crossplane calls Create, which
  gives a duplicate AgentCore resource or a conflict on the existing association. So the
  `crossplane` path gains an optional external-name value per object, rendered only when
  set: the default render stays identical to `main`. The exact external-name format of
  each upbound kind is to verify in the PR that implements this option.

Crossplane must still be installed for either case, so removing it from a cluster is the
last step and belongs to appmod#1393.

During the overlap, `Observe` (rather than `Orphan` alone) keeps two controllers from
writing the same resource. This option would also need `Prune=false` on every upbound
object before the flag is set, because of the `prune: true` default above.

### 8.2 When ACK becomes the default, and when a flag is removed

Without written criteria the flags would stay forever and kro-ack would never move to ACK
by default. OAP follows the batch flag lifecycle of the companion design, section 4.4
(aws-samples/appmod-blueprints#1405), for both stage 2 (default on for new `kind-kro-ack`
installs) and stage 3 (flag removed): where and when the flag is written, the entry
criteria, the handling of an explicit `"false"` and the release-note text are defined
there and are not restated here. This applies to OAP's own batches L2 and L7 and to the
Guardrails value of OAP-3, with OAP's own render matrix (section 10) and least-privilege
checks (7.1) in place of appmod's, and the agreement of the OAP maintainers for any
default change. The `kind-kro-ack` install writes the OAP flags (L2, L7) at stage 2 too;
the companion design, section 4.4, names the PR that changes its seed for them.

What OAP adds:

- **`global.oamIamBackend` has no OAP stage.** It is appmod's L5 value (3.4): it reaches
  stage 2 and stage 3 in the same release as appmod's L5 flag, and its expression at each
  stage is a copy of appmod's, including whatever appmod renders for an explicit
  `"false"` once the flag is removed. The cross-repo tests of 3.4 run on each form.
- **Per-batch additions**, in the table below.

| Batch | Flag | Stage 2 adds | Flag removal adds |
|---|---|---|---|
| L2 identities | `enable_oap_ack_identities` | the chart identities of 4.1 work on ACK live; the appmod seed change for this flag (companion §4.4) | none |
| L5 (appmod) OAM IAM contract, OAP Policies | `enable_oam_ack` (appmod key) | stage 4 of the mixed-flag matrix (3.4, Appendix A.2) passed on the pinned appmod/OAP pair of the release; the companion design's L5 row (section 4.4): stage 2 ships in the same release in appmod and OAP, and on installs whose fleet-config enables `agent_core`, L5 reaches stage 2 only with L7 (the seed writes `enable_oam_ack` there together with `enable_oap_ack_agentcore`, and L7 reaches stage 2 only with L5, 3.6) | the companion design's L5 row: stage 3 ships in the same release in appmod and OAP, and requires L7 at stage 2 or later, and L7 stage 3 requires L5 at stage 3 in the same release or earlier (rule 1, 3.6); the cross-repo tests of 3.4 fail when one repo reads the L5 flag and the other does not |
| L7 AgentCore | `enable_oap_ack_agentcore` | the #1348 L0 D5 go and the AgentCore management role of L1b; on installs whose fleet-config enables `agent_core`, L7 reaches stage 2 only with L5, and L5 reaches stage 2 with L7 and not before (companion design's L5 row, section 4.4; rule 1, 3.6); the Guardrails value of OAP-3 at stage 2 in the same release when guardrails are on; the appmod seed change for this flag (companion §4.4) | L7 stage 3 requires L5 at stage 3 in the same release or earlier (rule 1; companion design's L5 row, section 4.4); the `enable_oap_ack_agentcore` term removed from the `ack-agentcore` entry selector in the same release (4.2); test: a fresh `kro-ack` install with `enable_agent_core` and without the L7 label, with the L5 label set (or L5 already at stage 3), selects `ack-agentcore` and renders its instances once, `crossplane-agentcore` renders nothing, and `enable_oap_ack_agentcore: "false"` fails the render (companion §4.4, stage 3); mutation: keeping the term fails the fresh-install case |
| Guardrails Job and AMP rules | chosen in OAP-3 (open question 11) | option B accepted (section 6) | none |

terraform and byoc go through the same stages after they enter the allowlist (3.3).

## 9. Non-regression contract

"The batch flag" of an object is the flag of the value that governs it: L2
(`enable_oap_ack_identities`) for objects on `awsBackend`, L7 (`enable_oap_ack_agentcore`)
for objects on `agentcoreBackend`, and the appmod L5 flag (`enable_oam_ack`) for the
attachable Policies on `oamIamBackend` (3.4), whatever L2 and L7 say. For example, on
kro-ack with L5 set and L2 absent, the `eks-read-access` render is the ACK render.

1. With the batch flag of each object absent, on every known provider value, and with
   `provider: kind-crossplane` or no `provider` label whatever the flags, the helm and CUE
   render of every touched chart is byte-identical to `main`.
2. With a provider in the allowlist (`kro-ack` today) **and** the batch flag set, the
   render is the ACK render for that batch. Only
   objects from the gaps in section 5 may stay upbound, and a test lists exactly which.
   `terraform` and `byoc` render as `crossplane`, flag or not, until their provider is added
   to the allowlist.
3. A `provider` value outside the known list fails the render of every chart that reads a
   backend value, with a message that names the value (3.1). It never renders `crossplane`
   silently.
4. An IAM Policy and the `accessFor` attachment that references it render on the same
   backend for every allowed combination of the L2, L5 and L7 flags, with or without
   `enable_agent_core`; the combinations that 3.6 forbids fail the render with a message
   that names the flags, and on a cluster without `enable_agent_core` and with
   `oamIamBackend: ack` the `agentcore-*` definitions are not installed (3.4, 3.6).
5. On a cluster whose secret does not carry `enable_crossplane: "true"` (label `"false"` or
   absent), whatever `enable_crossplane_aws` says, no OAP chart renders an `*.upbound.io`
   object: it renders ACK or fails (3.5).
6. No chart template on the Crossplane path is moved or renamed; ACK templates are added
   next to it, under a condition, or in the new `ack-agentcore` chart. The OAM CUE sources
   split into `contract/` and `crossplane/` (4.5), and the generated Crossplane set renders
   byte-identical to `main`.
7. No feature is removed from kind-crossplane: XRDs, Compositions, claims, the
   bedrockagentcore and bedrock providers, Guardrails, and the upbound identities all keep
   rendering there. The Browser XRD drops `networkMode: SANDBOX`, which the AgentCore API
   rejects (4.2); no working install used it.
8. One ComponentDefinition or TraitDefinition per name renders on any cluster, and the two
   sets of a definition expose the same parameters (4.5).

## 10. Tests for both backends

Every PR in section 11 renders each touched chart or definition for every `provider` value
of 3.2 with the batch flag of each object (section 9) absent and set, compares each render
that must not change with `main` byte for byte, expects the render errors of 3.2 and 3.6,
runs the mixed-flag matrix of 3.4 when it touches an attachable Policy and the L9 render
test of 3.5 when it touches an upbound object, tries mutations and lists them in its body,
and is validated live on a fresh kind-kro-ack install and a kind-crossplane install before
merge. The live gate of a PR asks only for what that PR and the PRs before it ship, so no
gate waits on a later PR. terraform and byoc are tested by render only until their
prerequisites exist. Once a batch reaches stage 2 (8.2), the live checks run continuously,
with the same steps on every supported provider and only the install step differing. The
per-PR lists (render cases, mutations, live cases) are in Appendix A, to carry in the OAP-1,
OAP-2 and OAP-3 PR bodies.

## 11. PR split (OAP)

| PR | #1348 batch and flag | Content |
|---|---|---|
| OAP-1 | L1 (plumbing) and L2, `oap_ack_identities` | `global.awsBackend`, `global.agentcoreBackend` and `global.oamIamBackend` (known list, allowlist and flag, unknown-provider sentinel) in the registry, the shared `oap.backend` helper that fails on the sentinel and on the pairs 3.6 forbids, the `enable_agent_core` value passed to `oam-agent-components` and its rule 3 gate on the `agentcore-*` definitions (3.6), and `global.crossplaneInstalled` with its fail check (3.5); ACK identities under `awsBackend` in otel-collector, bifrost, langfuse, agent-gateway (`guardrail-iam`, added to the #1348 L2 flag table by this PR), oam-agent-components (`cw-observability-role`) and `crossplane-agentcore/templates/03-pod-identity.yaml`; hub-side rendering of spoke identities; `.github/workflows/isolation-matrix.yml` paths extended (or a job added) to cover bifrost, langfuse, otel-collector, crossplane-agentcore and the registries (#1348 L1). No dependency on an appmod PR |
| OAP-2 | L2, `oap_ack_identities`; the `eks-read-access` definitions follow the appmod L5 flag (3.4) | the definition-set layout of 4.5 (`contract/`, `crossplane/`, `ack/`, `generate.sh` with `cue vet`, guarded output directories), first as a spike on `eks-read-access`; ACK sets of the `decentralized-observability-identity` trait (chosen by `awsBackend`) and of `eks-read-access` (chosen by `oamIamBackend`), each instance with its local `IAMRoleSelector` and `resourceLabelSelector` (section 7, requirements of 7.1); chart templates regenerated with `platform/oam/generate.sh`. Starts after appmod-1, the application role of 7.1 (appmod-1 and appmod-1b) and the boundary (#1330) exist |
| OAP-3 | all of L7, `oap_ack_agentcore` (Guardrails Job and AMP rules: no #1348 flag yet, open question 11) | new `ack-agentcore` chart (AgentCore RGDs and default instances) and its registry entry, selected by `enable_agent_core`, `provider In [kro-ack]` and `enable_oap_ack_agentcore`; `crossplane-agentcore` renders nothing when `agentcoreBackend` is `ack`; ACK sets of `agentcore-browser`, `agentcore-code-interpreter` and `agentcore-memory` (chosen by `agentcoreBackend`, 3.6), each with `memoryStrategies` as a list, an output that is an `ack-agentcore` RGD instance exposing the upbound `status.atProvider` path (4.2), its workload Policy and local `IAMRoleSelector`s per instance (7.1), templates regenerated with `platform/oam/generate.sh`; Guardrails Job (rendered by `ack-agentcore`, section 6) and binder change, and AMP rules on ACK `prometheusservice`, on `ack` (value chosen in OAP-3, open question 11) |

Entry conditions of OAP-3, from #1348 L7: #1348 L0 gives the D5 go (the
`bedrockagentcorecontrol` CRDs are served and not disabled), #1348 L1b delivers the
AgentCore management role, and L2 (OAP-1 and OAP-2) is done. Without the D5 go, the
Crossplane AgentCore provider stays on every kind-kro-ack cluster where `enable_agent_core`
is set, and OAP-3 is not started. Because all of L7 is in OAP-3, the `agentcore-*`
components and the provider removal cannot be merged apart.

The appmod-blueprints side (KubeVela `aws-service-identity` and `component-policy` traits,
provider labels, and not installing Crossplane on kro-ack spokes for appmod#1393) is in the
companion design; the AgentCore management role and the hub-namespace selectors of new ACK
groups are #1348 L1b. OAP-1
merged alone switches nothing: with no flag in fleet-config, every cluster, kind-kro-ack
included, stays on `crossplane`. A cluster moves to `ack` only at a fresh install whose
fleet-config sets the batch flag (section 8).
If #202 merges first, OAP-1 rebases on it (same langfuse chart and
registry file) and converts its S3 pod role.

## 12. Open questions

1. ACK `bedrockagentcorecontrol` v1alpha1 behaviour: adoption by `id` (only for the
   future option of section 8.1), updates of
   `memoryStrategies`, condition semantics. No ACK AgentCore object has been run yet.
2. Exact `bedrock-agentcore` IAM action names for the cluster-management role.
3. Readers of the claims' connection secrets outside OAP (none inside OAP).
4. How the agent-gateway binder gets the guardrail id, the version and the "built from
   the current spec" check on `ack` (ConfigMap written by the Job, or a status field).
5. Field-by-field comparison of upbound `amp` RuleGroupNamespace and ACK
   `prometheusservice` RuleGroupsNamespace.
6. The destination namespace of the `ack-agentcore` instances (dedicated namespace
   proposed, section 4.2). The namespace must be fixed before #1348 L1b, which creates its
   selector on the hub and, for OAP installs, on the spokes.
7. Whether option B (Guardrails Job) is acceptable to maintainers, or option A is
   preferred.
8. Argo CD `PreDelete` hook support in the managed Argo CD version, for option B.
9. Whether the eks controller inside the managed ACK capability includes the
   PodIdentityAssociation adoption lookup (upstream v1.16.0 and later); only needed for the
   future option of section 8.1.
10. Whether the managed kro version accepts a map default in the RGD simple schema
    (`tags: 'map[string]string | default={}'`); the OAP-3 RGD dry run answers it.
11. Which flag governs the Guardrails Job and the AMP rules on `prometheusservice`: the
    #1348 flag table has none for them (`oap_ack_agentcore` covers AgentCore Memory, Browser
    and CodeInterpreter only). OAP-3 proposes one and adds it to that table. Until then,
    `oap_ack_agentcore` is not set on a cluster with guardrails on (interim rule):
    `crossplane-agentcore` renders nothing on `ack`, its Guardrail objects included, and the
    OAP-3 test below makes the render fail rather than drop them silently.
12. The L5 flag key. appmod owns it: `oam_ack` (label `enable_oam_ack`), proposed by the
    companion design because #1348 names no L5 key yet. OAP's `oamIamBackend` reads the
    same label; if #1348 picks another key, both repos change in the same release and the
    same-key test of 3.4 enforces it.
13. Whether an ApplicationSet Go template error stops generation for every cluster of the
    ApplicationSet in the Argo CD version in use; the answer only confirms why the unknown
    provider fails in the chart (3.2) rather than in the ApplicationSet.
14. Whether OAP's stage 2 needs a continuous end-to-end run on top of the companion
    design's section 4.4 criteria (section 10 proposes it once a batch is at stage 2).
15. Managed kro and the AgentCore RGDs used as component outputs (4.2): whether the managed
    kro version accepts the nested `status.atProvider` object, the optional-field CEL
    (`?id.orValue`) and the `all`/`exists` strategy check that fill it, and whether the
    strategy mapping can live in the RGD template or must be
    passed as an already built list. The OAP-3 RGD dry run answers both.
16. Choosing the backend by provider name (the allowlist of 3.1) or by what the provider
    supplies (a capability label such as `capability_ack: "true"` written by the provider,
    from the provider contract proposed on #1348). Open on the companion design too (its
    open point 11), so both repos change in the same release; until then the name lists
    of 3.2 stay, pinned by the canonical-list test. The latest proposal on the companion
    design (aws-samples/appmod-blueprints#1405, 2026-12-30) is to write `capability_ack`
    in appmod-0, when every provider starts writing its `provider` label, and to test that
    label in the backend expressions from the start, keeping the name list only for the
    unknown-provider error of 3.2.
17. A shared `valuesObject` in the appmod appset chart, merged into every registry entry,
    so the backend expressions live once in `_defaults.yaml` and the equality test of 3.2
    goes (appmod owns that chart).

## Appendix A. To carry in the OAP-1, OAP-2 and OAP-3 PR bodies

The design keeps the contracts (sections 3 to 9) and the matrix (3.4). The lists below are
the per-PR checks that follow from them; each PR body copies its own list, states the
tested scope per provider, and records the mutations it tried.

### A.1 Every PR

- Render cases: `provider` = `kind-crossplane`, absent, `""`, `kro-ack`, `terraform`,
  `byoc` and a mistyped value, each with the batch flag of each object (section 9) absent
  and set (the matrix render script of #1348 L1). Every render except `kro-ack` with the
  flag set and the mistyped value equals `main` byte for byte; the mistyped value fails
  with the message of 3.2; the flag pairs of 3.6 fail with theirs.
- Mutations, at least one per path: inverted condition, upbound object removed, ACK object
  removed, AWS name changed, `kind-crossplane` or an unknown value sent to ACK or to
  Crossplane instead of failing, flag ignored, `kro-ack` with the flag sent to Crossplane,
  the `eks-read-access` or workshop Policy on its producer's value instead of
  `oamIamBackend` (for `agentcore-*` on AgentCore clusters the two values are equal by
  3.6, so that mutation cannot be seen there), a pair that 3.6 forbids rendered without
  error, the `agentcore-*` definitions rendered without `enable_agent_core` and with
  `oamIamBackend: ack`.
- Live, before merge: a fresh kind-kro-ack install with the batch flag set and a
  kind-crossplane install, every touched Argo CD Application `Synced/Healthy`, plus the
  PR's own live cases below.

### A.2 Mixed-flag matrix of 3.4, staged by producer

No PR ships every producer, and the OAP PRs are ordered (OAP-3 starts only after OAP-2,
section 11); the companion design's appmod-1 ships the attachment side and the workshop
producer. Each stage asserts the rows of 3.4 for the producers present at the commits it
tests and records the others as not yet covered; the stages are the companion design's
(section 4.1):

| Stage | Where | Commits tested | Producers asserted |
|---|---|---|---|
| 1 | appmod-1 | appmod head, OAP pinned at OAP-1 or later and before OAP-2 (OAP-1 adds `global.oamIamBackend`) | appmod `component-iam-policy` and the workshop `aiops-agent` `eks-read-access` |
| 2 | OAP-2 | OAP head, appmod pinned at a commit with appmod-1 | stage 1, plus the OAP `eks-read-access` component |
| 3 | OAP-3 | OAP head, appmod pinned as in stage 2 | stage 2, plus the `agentcore-browser`, `agentcore-code-interpreter` and `agentcore-memory` Policies |
| 4 | OAP-3, and the appmod PR that moves L5 to stage 2 | the pinned appmod/OAP pair: OAP-3 head (or later) and the appmod commit it pins | every producer, on the shipped Applications of 3.4 |

Stage 4 gates the L5 stage 2 switch (8.2), not the merge of OAP-2.

### A.3 OAP-1

- The test that freezes the three registry expressions across entries and checks that
  only `kro-ack` with the flag set renders `ack`, and that a mistyped value fails the
  chart render; the canonical-list test (3.2); the pair checks of 3.6 in the shared helper;
  rule 3 of 3.6: without `enable_agent_core` and with `oamIamBackend: ack`, no
  `agentcore-*` definition renders, and with either changed they render as on `main`.
- No cross-repo test: it starts in appmod-1 (3.4).
- L9 render test (3.5); flag-absent render equals `main` on every known provider value;
  the matrix render script fails on duplicate (namespace, group) `IAMRoleSelector` pairs
  without `resourceLabelSelector` (#1348 L1).
- Mutations: changed AWS name, missing condition, flag ignored, duplicate selector, a
  forbidden 3.6 pair rendered.

### A.4 OAP-2

- Templates match `platform/oam/generate.sh` output (no hand edit); `cue vet` on each
  joined contract and backend file; `vela def vet` and a server-side dry run in a throwaway
  namespace; render of both sets; one definition per name on every cluster; parameter
  parity between the two sets of each definition; the Crossplane set equals `main`.
- Cross-repo same-key and same-value tests of `oamIamBackend` against the appmod registry
  pinned at a commit with appmod-1 (3.4).
- Mixed-flag matrix at stage 2 (A.2); selector checks of 7.1; no duplicate selector scope.
- Live: a workload with `eks-read-access` through `accessFor` on kind-kro-ack, with L2 set
  and L5 unset, and with L5 set on a cluster without `enable_agent_core` (3.6), which
  needs a non-default overlay because every shipped environment overlay sets
  `agent_core: true`; its role gets the policy, and an Application with `agentcore-memory`
  is refused (3.6, rule 3). No stage 4 case: the workshop `aiops-agent` check is in OAP-3.
- Mutations: a parameter added in one backend file (fails `cue vet`), both sets rendered
  on one cluster, the ACK `eks-read-access` health policy reading `atProvider.arn`.

### A.5 OAP-3

- RGD dry run against the managed kro; `vela def vet` and a server-side dry run for the
  `agentcore-*` components; unknown strategy rejected; a Browser `networkMode` outside
  `PUBLIC` rejected by the RGD schema (the XRD enum is already pinned by
  `applications/agent-evaluation/tests/test_agentcore_network_mode_enum.py`).
- `guardrails.enabled=false` renders no Job and no role; on `crossplane`, XRDs,
  Compositions, claims, both providers, Guardrail and GuardrailVersion identical to `main`,
  and the same with the flag absent on `kro-ack`;
  with the flag set, `crossplane-agentcore` renders nothing and no
  `bedrockagentcore.aws.upbound.io` object is rendered by any chart or component; the
  `ack-agentcore` entry is not selected on `kind-crossplane` or without the flag; the
  binder binds only a version built from the current spec on both backends;
  `oap_ack_agentcore` set with guardrails enabled either renders the Job or fails the
  render, and never renders zero guardrail objects silently.
- Output and health (4.2): the unchanged `example-agent-agentcore-memory.yaml` and the
  unchanged appmod workshop `aiops-agent` Application, at the pinned appmod commit, render
  on both sets, and on `ack` their `valueFrom` path exists in the schema of the RGD the
  output instance belongs to. An RGD status evaluation test feeds fixed ACK `Memory`
  objects to the status expressions and checks `atProvider.id` and `ready`: no `status`
  yet gives `""` and `false` without a CEL error; `CREATING` with an id gives the id and
  `false`; `ACTIVE` with every strategy `ACTIVE` gives the id and `true`; `UPDATING`
  gives the same id and `true`; `ACTIVE` with one requested strategy `CREATING` (or
  missing from `status.strategies[]`) gives the same id and `false`; no strategy
  requested and `ACTIVE` gives `true`; a Browser in `CREATING` then `READY` gives the id
  in both and `ready` `false` then `true`.
- Mixed-flag matrix at stage 3, then stage 4 on the pinned pair (A.2); selector checks of
  7.1; README lists the Crossplane-only kinds.
- Live: an OAM application with `agentcore-browser` and `agentcore-memory` that starts and
  calls the service; the agent receives a non-empty memory id, the component is Healthy
  only after its strategies are `ACTIVE`, and adding a strategy to a running Memory keeps
  the agent's `memoryId` unchanged while the component is unhealthy; the unchanged appmod
  workshop `aiops-agent` Application becomes Healthy on the stage 4 pair with no
  AccessDenied.
- Mutations: an RGD without the `atProvider` status, an id gated on
  `status.status == "ACTIVE"` (fails the `UPDATING` and strategy-`CREATING` cases),
  `ready` without the strategy check, a component whose `ack` output is the ACK `Memory`
  itself, each fail.
