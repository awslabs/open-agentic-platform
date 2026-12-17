# Agent guardrails: setup and operation guide
This guide explains how the OAP agent guardrails work and how to adopt them. It has two
audiences:
- **Agent teams** who want their agent's model calls screened for unsafe content
  (sections 1, 2, 4, 5).
- **Platform operators** who enable and run guardrails on a cluster (sections 1, 3, 4, 5).
The design, the decisions taken and the upstream facts behind them are in
[docs/architecture/agent-guardrails.md](../architecture/agent-guardrails.md), section 9
in particular. Phase 1 was tested on a live hub and one spoke (results in section 7 of the
design). The two items the live runs did not close are noted where they come up: the
`ApplyGuardrail` audit trail and the agent token reaching Bifrost.

## 1. What it is and when to use it
With guardrails on, an agent's model calls go to the agent gateway instead of straight to
Bifrost. The gateway sends each request to Amazon Bedrock `ApplyGuardrail` and, if the
request violates the agent's profile, refuses it before the model sees it. Bifrost records
no call for a refused request.

```
agent -> agentgateway (/llm/<profile>, promptGuard) -> Bifrost -> Bedrock
```

| | |
|---|---|
| What is checked | the request side only, in Phase 1: user and assistant messages and tool results (`scope: [Messages, ToolOutput]`). Responses are not checked and streaming is not affected |
| Who decides what a profile detects | the platform maintainers, in the profile catalog. An agent team picks a profile name |
| Default | off. The `guardrails` block and the cluster flag are both opt-in |
| Cost | one `ApplyGuardrail` call per model call, not sampled. See section 3.5 |

Use it when an agent takes input you do not control (users, tools, retrieved documents) and
you need a platform-enforced answer to "was this prompt acceptable?". It does not authorize
tool calls and it does not inspect model output.

## 2. For agent teams
### 2.1 Turn it on
Add a `guardrails` block to your `agent` component. This is the whole change on your side
([example](../../platform/oam/examples/example-agent-guardrails.yaml)):

```yaml
spec:
  components:
    - name: my-agent
      type: agent
      properties:
        # ... your existing properties ...
        guardrails:
          enabled: true
          profile: standard   # observe | standard | strict, as the platform defines them
```

| Field | Default | Validation (CUE at admission) |
|---|---|---|
| `enabled` | `false` | bool. `false` or no block renders nothing, except in a namespace the platform requires guardrails for. There an absent block means on, at the namespace minimum profile, and only an explicit `enabled: false` is rejected |
| `profile` | `standard` (the namespace minimum when the block is absent in a required namespace) | must be a profile the platform lists. It can be raised and never lowered below the namespace minimum |

There is no threshold, tool list or `onViolation` key. The profile owns what is detected.
With guardrails on, `modelConfig.llmGatewayUrl` is ignored: the model URL becomes
`http://agentgateway-proxy.<gateway-namespace>.svc.cluster.local:8080/llm/<profile>/v1`.
The platform also sets `LLM_GATEWAY_AUTH_MODE`, `WORKLOAD_TOKEN_PATH` and
`GUARDRAIL_REJECT_MESSAGE` (the gateway's rejection text, see section 3.4). An `env` entry
named `LLM_GATEWAY_URL`, `LLM_GATEWAY_AUTH_MODE`, `WORKLOAD_TOKEN_PATH` or
`GUARDRAIL_REJECT_MESSAGE` is rejected at
render time with a message naming the variable, because it would replace the platform's
value. With guardrails off, `env` is unchanged.

Prerequisites: the cluster runs agent guardrails (section 3.1) and your agent image is
v1.8.0 or later. An older image sends no token on model calls and the gateway answers 401. The chart default stays v1.7.0 until the public v1.8.0 image is published, so until then point the cluster or the agent at a v1.8.0 image (section 3.3), or guarded model calls get 401.

### 2.2 Profiles
| Profile | Meaning in the starter catalog | Who may use it |
|---|---|---|
| `observe` | content filters at LOW, recorded and never rejected (`Audit`) | only agents the platform lists in `guardrailAccess` |
| `standard` | content filters and prompt attack at MEDIUM, email, phone, card number, AWS keys and password anonymized. Names and addresses are not anonymized. No denied topics | every agent |
| `strict` | content filters and prompt attack at HIGH. AWS keys, password and card number are blocked, other PII is anonymized. One example denied topic, kept as a validation fixture | every agent |

The catalog follows the design maintainer's recommendation, and @shapirov103 can overrule it.
Denied topics are product-specific, so only `strict` carries the example. The platform maintainers own the final contents.
Ask your platform operator what a profile detects on your cluster.

### 2.3 What a refusal looks like
| Situation | What the agent gets |
|---|---|
| The request violates the profile | HTTP 403 with the platform's rejection message ("The request was blocked by the platform guardrail." by default). Bifrost records no call |
| The guard could not decide (Bedrock throttled or unreachable, or the guardrail is not bound yet) | a failed request, HTTP 503 with the message "failed to process LLM request". Every profile fails closed, so the request is refused rather than sent unchecked. Seen live |
| No token, or a token the gateway does not accept | HTTP 401 |
| `observe` without a grant | HTTP 403 from the route's access rule |
| A profile that masks PII | the request reaches the model with the matched text replaced |

### 2.4 The token
With guardrails on, the `agent` component mounts its projected `agentgateway`
ServiceAccount token and sets `LLM_GATEWAY_AUTH_MODE=workload-token`. The v1.8.0 image sends
the token as the bearer on every model call and re-reads the file, so a rotated token is
picked up without a restart. You do not add the `gateway-identity` trait for this. The
volume is the same one the trait mounts, so an agent with both gets one volume.
The token does reach Bifrost on the `/llm` routes, because `credentialPassthrough` is on
(pass 1 saw it on every forwarded call). Bifrost runs with `is_vk_mandatory: false`, so it ignores the token.
Differs from design, accepted: driven by `credentialPassthrough`. Revisit when Bifrost sets
`is_vk_mandatory: true` (Phase 2 bypass chain): the `/llm` routes must then stop forwarding the
agent token and send the per-workload virtual key.

### 2.5 `observe` grants
`observe` records findings without rejecting. Because it is weaker than the default, an
agent may use it only when the platform lists it, in the environment's
`gitops/overlays/environments/<env>/agent-gateway/values.yaml`:

```yaml
guardrailAccess:
  observe:
    agents:
      - my-namespace/my-agent   # <namespace>/<agent>, a bare name fails the render
```

### 2.6 See what is happening
The Agent Guardrails dashboard in Grafana shows allowed, blocked and `error_blocked`
requests by profile and by agent, refusals caused by guard failures, latency and the
configuration in use. The cluster-wide mix of masked, audited and fail-open requests has its own
panel. It has no agent, because the gateway's guard counter carries none. Series are
`oap_agent_guardrail_*` with `hop="model"`. An agent with no traffic has no series. A
violation is a product signal for you. A guard failure (`error_blocked`) is a platform
problem, not a sign your agent misbehaved.

In Langfuse, the trace of a refused request carries `guardrail:blocked` and
`guardrail:profile:<profile>` next to the existing `source:` and agent tags. Filter on
`guardrail:blocked` to list violations. A guard failure carries `guardrail:error`
instead, so it is not counted as a violation. The tags hold no prompt or refusal text.

To find blocked calls in Langfuse:

1. Open the project that receives the cluster's agent traces and go to Traces.
2. Add a Tags filter with `guardrail:blocked`. Add `guardrail:profile:<profile>` to narrow to one profile.
3. Use `guardrail:error` on its own to list calls the guard could not evaluate. These are platform problems.

The agent adds the tags only when its image is v1.8.0 or later and it calls a guarded route. If the
tag never appears, check the image first (section 3.3). The platform sets the agent's
`GUARDRAIL_REJECT_MESSAGE` from the same value as the gateway's rejection message, so it
matches unless the gateway's `guardrails.rejectMessage` was set by hand outside the registry.

## 3. For platform operators
### 3.1 Enable the flag per environment
In `gitops/overlays/environments/<env>/enabled-addons.yaml`:

```yaml
enabledAddons:
  agent_guardrails: true
  agent_gateway: true     # required
  agent_core: true        # required
  oam_components: true    # the agent component that carries the block
```

The flag becomes the `enable_agent_guardrails` cluster-secret label. One registry expression
turns it into `guardrails.enabled` on `agent-gateway`, `crossplane-agentcore` and
`oam-agent-components`, and it is true only when `enable_agent_gateway` and
`enable_agent_core` are also true. A test pins that the three agree. It is `false` in every
overlay by default. With the flag off nothing guardrail-related renders and an agent that
sets `enabled: true` is rejected at admission with a message naming the flag.


Before you turn the flag on, check these on the cluster:

| Prerequisite | How to check |
|---|---|
| `agent_gateway` and `agent_core` are enabled, and the gateway runs agentgateway v1.6.0 or later (v1.7.0 is the tested version). The registry upgrade to v1.7.0 is a separate pull request (branch `feat/agentgateway-v1.7.0`) that lands before guardrails | the `agent-gateway` and `crossplane-agentcore` Applications are Synced and Healthy |
| Bedrock Guardrails is available in the account and Region, and the Standard tier is acceptable (section 3.5) | `aws bedrock list-guardrails --region <region>` returns without an error |
| The model Bifrost serves is enabled for the account | `aws bedrock list-foundation-models --region <region>` lists it |
| The agent image is v1.8.0 or later and the cluster pulls it (section 3.3) | a guarded agent does not get 401 |
| Pod Identity is available (the gateway and the provider each get a role) | the `eks-pod-identity-agent` add-on is installed |
| Amazon Managed Prometheus and Grafana, if you want the metrics, alerts and dashboard (section 3.6) | the control-plane cluster has the AMP workspace and the Crossplane `amp.aws.upbound.io` API |

### 3.2 The profile catalog and who owns it
Two charts name the same profiles in the same order, and a test fails if they differ:

| Chart | Holds | Values |
|---|---|---|
| `crossplane-agentcore` | what each profile detects (content filters, PII, denied topics), the tier, the catalog revision | `guardrails.profiles`, `guardrails.order`, `guardrails.catalogRevision` |
| `agent-gateway` | how the gateway enforces it (action, failureMode, scope), the default profile, grants | `guardrails.profiles`, `guardrails.order`, `guardrails.defaultProfile`, `guardrailAccess` |

The platform maintainers own the contents. A `GuardrailVersion` is an immutable snapshot, so
raise `catalogRevision` in the same change as any edit to a profile. Crossplane then cuts a
new version and the binder writes it into the gateway policy.

A change to a profile's `action`, `failureMode` or `scope` in the `agent-gateway` values is
applied by the binder within one sync. Argo CD ignores the `promptGuard.request` list of the
guard policies, because it is an atomic list that Argo CD would otherwise reset to the live
value, so `argocd app diff` and the app's sync status do not show differences inside it. To
check a change, read the live policy (`kubectl -n agentgateway-system get agentgatewaypolicy
llm-<profile>-guard -o yaml`) and the `guardrail-binder` Job log. If the binder cannot write,
the Job fails and its log names the policy.

`oam-agent-components` takes `global.guardrails.defaultProfile` and `global.guardrails.order`
(the same values as the gateway) and `global.guardrails.requiredNamespaces`
(`team-payments=strict\,team-b=standard`, with the comma escaped when set with
`helm --set-string`), which makes guardrails mandatory in a namespace with a minimum profile.
In such a namespace an agent with no `guardrails` block runs with guardrails on at the minimum.

### 3.3 Image build and push, and the per-cluster image setting
Agents need `strands-agent-base` v1.8.0 or later. The chart default for `global.agentImage`
in `oam-agent-components` stays at the v1.7.0 tag until the public v1.8.0 image is published
from main. A follow-up pull request then bumps the default to v1.8.0. Until then, set the
image per cluster (or give the agent its own `image`):

1. Build and push v1.8.0 to a registry the cluster can pull from, with the steps in
   [applications/strands-agent-base/README.md](../../applications/strands-agent-base/README.md).
   Create the repository first if it does not exist.
2. For that cluster only, set `global.agentImage` to the v1.8.0 image in the values of the
   `oam-agent-components` addon (a cluster-specific values override, not the chart default).
   Check that the repository, the tag and the value agree.
3. Re-render the agents. A running agent keeps its old image until it is redeployed.

Do this before enabling the flag on a shared cluster. Once the default is v1.8.0 the per-cluster
setting is only needed for a private registry. A guarded agent on v1.7.0 gets 401 on every model call.

### 3.4 Required platform pieces
With the flag on the charts render these, with nothing hardcoded (account, Region and
cluster name come from cluster-secret annotations):

| Piece | Where |
|---|---|
| `provider-aws-bedrock` pinned at v2.9.0 (the first with `GuardrailVersion`), its ServiceAccount, `DeploymentRuntimeConfig`, Pod Identity role and association. Writes are limited to guardrails tagged for this cluster. The reads `GetGuardrail`, `ListTagsForResource` and `ListGuardrails` sit in one statement on `guardrail/*` with no tag condition, because the first `GetGuardrail` targets a guardrail that does not exist yet | `crossplane-agentcore` |
| `Guardrail` and `GuardrailVersion` per profile, tagged with the cluster | `crossplane-agentcore` |
| IAM role and Pod Identity association for the gateway proxy ServiceAccount, allowing only `bedrock:ApplyGuardrail` on `guardrail/*` in the account and Region with a cluster tag condition, plus the cross-Region guardrail profile | `agent-gateway` |
| The `llm` AI backend (custom provider, `Completions`, aimed at Bifrost), one `HTTPRoute` and access policy per profile, one `promptGuard` policy per profile | `agent-gateway` |
| The guardrail binder: a PostSync Job and a repair CronJob that write each profile's guard item (from chart values) with the guardrail's generated ID and version into its policy. Its image is pinned by digest | `agent-gateway` |
| An `AgentgatewayPolicy` that adds the `agent` label to the proxy's request metrics | `agent-gateway` |
| A ClusterIP metrics Service for the proxy (the proxy pods are scraped once on port 15020 through their own annotations) | `agent-gateway` |

**Custom rejection message.** Set it once per cluster, as the annotation
`agent_guardrails_reject_message` on the cluster's Argo CD cluster secret. The registry passes
that one value to agent-gateway `guardrails.rejectMessage` (the 403 body) and to
oam-agent-components `global.guardrails.rejectMessage`, which guarded agents receive as
`GUARDRAIL_REJECT_MESSAGE` and match to tag the trace. Without the annotation both use the chart
default, "The request was blocked by the platform guardrail." Do not set either chart value by
hand: the two would drift and refused calls would lose their `guardrail:blocked` tag. The text
can hold quotes, backslashes and newlines; the agent component passes it to CUE base64-encoded.

The policies render with the identifier `pending`, which fails closed. Until the binder has
run, every request on a profile is refused. Check the binder Job if you see that.

Verified live: a `Guardrail` and a `GuardrailVersion` both reach `Synced` and `Ready` through
the shared ProviderConfig `default` of the v2.7.0 provider family, on a hub and a spoke. A
newer member on an older family is not covered by Upbound's guidance, which is why the chart
pins v2.9.0 and not v2.10.0. If a cluster rejects the pairing, raising the family version is an
appmod-blueprints change. Ask the design maintainer before opening that pull request.

**Provider IAM reads.** The provider role reads guardrails with `GetGuardrail`,
`ListGuardrails` and `ListTagsForResource`, in one statement on `guardrail/*` with no tag
condition. The provider calls `GetGuardrail` on a guardrail that does not exist yet, and AWS
answers AccessDenied for a missing resource when the permission is tag-conditioned, so
`CreateGuardrail` is never called and no guardrail becomes Ready. Writes keep the cluster tag
condition, and the live check confirmed that an untagged guardrail or one tagged for another
cluster cannot be updated or deleted by the role. A Deny also stops the role from setting the
`platform.gitops.io/cluster` tag to another cluster's name with `TagResource`, so a guardrail in
scope cannot be retagged out of it. If you write your own role, keep that split.

### 3.5 Standard tier, cross-Region profile, quotas and cost
The catalog uses the Standard tier, which needs a cross-Region guardrail profile. When
`guardrails.crossRegion.profileId` is empty, both charts derive it from `global.awsRegion`
(`us.guardrail.v1:0` for us-east-1, us-east-2, us-west-1 and us-west-2). In any other Region the
render fails until you set `guardrails.crossRegion.profileId` from the AWS cross-Region support
page, or set `tier: CLASSIC`. Bedrock may route an evaluation to another Region of the same
geography. A test pins that both charts resolve the same ID. The `Guardrail` object carries the
profile as an ARN (`arn:aws:bedrock:<region>:<account>:guardrail-profile/<id>`) because
provider-aws-bedrock rejects the plain ID. `profileId` takes an ID, which the chart expands, or a
full ARN, which the chart uses unchanged. Where cross-Region routing is not
allowed, set `tier: CLASSIC`. Classic has weaker detection and a lower denied-topics quota (50 text
units per second against 200 on Standard).

Quotas are per account and Region, shared by every cluster in it. In the US West (Oregon)
Region on the Standard tier, content filters and denied topics allow 200 text units per
second with a burst of 1,000. A 20,000-character request is 20 text units, so about 10 guarded
model calls per second across all clusters. All quotas are adjustable. Do not run a quota test
in a shared account: it throttles every Guardrails user in that account and Region. If you need
one, agree an account and a time window with the design maintainer first.

Cost is $0.15 per 1,000 text units for content filters and denied topics and $0.10 for PII,
one text unit per 1,000 characters, charged per model call on the text the profile's `scope`
selects. A multi-turn call re-sends the conversation, so cost grows with the number of turns.
Measured on the live run (Standard tier, shipped `scope: [Messages, ToolOutput]`): 2 plus 2 text units per
short call as counted by CloudWatch, about $0.0005 per guarded
model call. With a system prompt in the scope it was 2.4 plus 2.4 text units, about $0.0006.
The gateway and guard added 0.455 s at p50 and 0.883 s at p99 on the model call, and Bedrock
guard latency averaged 390 to 415 ms. A capped test with both clusters calling at once peaked
at 0.65 requests and 1.3 text units per second, under 1 percent of the Standard tier quotas
(100 requests and 200 text units per second), with no throttling. Your numbers grow with the
length and turn count of real conversations.

### 3.6 Observability and alerts
Per-agent outcomes cannot come from the gateway's own guardrail counter, which has only
`phase` and `action`. They come from the proxy's request counter, `agentgateway_requests_total`:
1. An `AgentgatewayPolicy` on the Gateway adds an `agent` attribute to the request metrics. Its
   value is the caller's `jwt.sub` when it is a ServiceAccount subject and `other` otherwise,
   so a human token never becomes a label value. The label name is `guardrails.metrics.agentLabel`.
2. Recording rules select the `llm-*` routes and build `oap_agent_guardrail_*`. Per agent they
   give `allowed` (status below 400), `blocked` (403, reason `Guardrail`) and `error_blocked`
   (503, reason `Internal`).
3. The cluster-wide mix of masked, audited and fail-open requests comes from
   `agentgateway_guardrail_checks_total`, with no agent. Per-agent `redacted` and `reported`
   wait on an upstream label.
No collector change is needed, and no request content is exported.
| Rendered object | Needs |
|---|---|
| `PrometheusRule` (rules and alerts) | `guardrails.alerts.enabled` and the `monitoring.coreos.com/v1` CRD. For clusters where a prometheus-operator server evaluates it |
| `RuleGroupNamespace` (the same rules and alerts, evaluated in Amazon Managed Prometheus) | `guardrails.amp.rules.enabled`, `guardrails.amp.resourcePrefix`, `guardrails.amp.workspaceRefName` and the `amp.aws.upbound.io/v1beta1` CRD. The registry turns it on for the control-plane cluster only, which owns the Crossplane Workspace. Every series has a `cluster` label, so one rule set covers every cluster. Rule groups run every 30 seconds, the scraper interval |
| `GrafanaDashboard` | `guardrails.grafana.enabled` and the `grafana.integreatly.org/v1beta1` CRD |

The `oap_agent_guardrail_*` series and the alerts exist in AMP only where the `RuleGroupNamespace` is applied. Without the CRD the object is not rendered and the rest of the chart still syncs.

Alerts, all about the platform and none about a rising block rate:

| Alert | Fires when |
|---|---|
| `GuardrailFailClosedRefusals` | `error_blocked` per second is above `guardrails.alerts.failClosedRatePerSecond` for 5 minutes. The guard failed and the request was refused |
| `GuardrailFailOpenFired` | a request went through unchecked because a profile fails open. One alert per cluster. Severity is info when `guardrails.alerts.deliberateFailOpen` is set and lists every profile that fails open, and warning otherwise. It always alerts |
| `GuardrailDataStale` | requests reach `/llm` and no guard decision has been counted for `guardrails.alerts.dataAgeSeconds`. It cannot fire if no guard ever decided a request (for example every call is refused right after enabling), so `GuardrailFailClosedRefusals` covers that case |

`error_blocked` is derived from a 503 with reason `Internal` on an `/llm` route, because
agentgateway v1.7.0 has no `FailClosed` metric action. Another internal fault on an `/llm`
route is counted the same way.

**Where to look.** The recorded series are `oap_agent_guardrail_requests_total` (labels
`cluster`, `namespace`, `agent`, `profile`, `outcome`, `hop="model"`), the error, fail-open and
findings counters, the latency series and `oap_agent_guardrail_info`. Query them in AMP. The
recording rules rename `agent` to the short ServiceAccount name and add `namespace`, so a
query with the full `system:serviceaccount:...` subject returns nothing. The rule groups run
every 30 seconds. `oap_agent_guardrail_last_success_timestamp_seconds` appears only after a
second batch of calls from a new agent, so the freshness panel lags for a brand-new agent.

**Dashboard.** With `guardrails.grafana.enabled`, the Agent Guardrails dashboard is imported
into Amazon Managed Grafana through the Grafana operator CRD, in the Agent Platform folder.
No manual import is needed. Every query panel reads the recorded series, so an empty panel
means the rules are not loaded (see troubleshooting).

**Limit.** The gateway's own guard counter carries no agent, so the masked, audited and
fail-open mix is cluster-wide.

### 3.7 Rollback
Set `agent_guardrails: false` for the environment. The flag turns off all three charts and
the metrics attribute policy. Agents that still set `guardrails.enabled: true` are then rejected at
the next render, so remove the block (or the namespace requirement) in the same change. Agents
already running keep their old `LLM_GATEWAY_URL` until they re-render, and the route is gone
by then, so roll the agents in the same window. Existing Bedrock guardrails stay in the
account until the `Guardrail` objects are deleted.

### 3.8 The binder and how a guard change applies
Each profile has an `AgentgatewayPolicy` (`llm-<profile>-guard`) with one prompt guard item.
The Guardrail ID and version are generated by AWS, so Git cannot hold them. The
`guardrail-binder` writes the whole item into the policy: the action, failure mode, scope,
Region and response from chart values (through a ConfigMap), plus the real ID and version
from the Crossplane `Guardrail` and `GuardrailVersion` status.

- A PostSync Job runs after every sync of the `agent-gateway` app, and a CronJob repairs drift.
- Argo CD ignores `/spec/backend/ai/promptGuard/request` of the guard policies as a whole.
  The list is atomic, and ignoring only the ID and version made Argo CD hide Git changes to
  the scope (found live), so the binder owns the whole item.
- To change a guard, edit the values in Git. The binder applies it within one sync, and the ID
  and version stay set. A new policy starts with the placeholder `pending`, which refuses
  every request until the first bind.
- `argocd app diff` shows nothing inside that list. To check a change, read the live policy
  and the binder Job log (section 3.2). A Job log line "bound profile <name> to guardrail
  version <n>" means the write happened, and "all guardrail profiles bound" means nothing
  needed changing.
- To change what a profile detects, edit the `crossplane-agentcore` values and raise
  `catalogRevision`. Crossplane cuts a new `GuardrailVersion` and the binder moves the policy
  to it.

## 4. Behaviour you can rely on
- **Fail closed.** Every guard sets `failureMode: FailClosed` on every profile. If Bedrock is
  throttled, unreachable or the guardrail is not bound, the request is refused. A profile
  fails open only if an operator sets `FailOpen` in values, and the alert says so.
- **`/llm` is cluster-internal.** Each route matches only the Gateway's in-cluster hostname, so
  a request with the public agents hostname matches no route, and the agents Ingress answers
  `/llm` with a 404 before it reaches the proxy.
- **Request side only in Phase 1.** Responses are not inspected. Response guards and the
  streaming trade-off are Phase 2.
- **An agent can still bypass by hand.** With guardrails on, neither `llmGatewayUrl` nor an
  `env` entry can move the model URL, but an agent with guardrails off, or code that opens its
  own connection, still reaches Bifrost until a default-deny egress policy or mandatory virtual
  keys land in Phase 2.
- **Reachable from the public host: no.** A request to `/llm` on the public agents host gets 404
  with no token, with a valid ServiceAccount token and with a bad token, while `/mcp` on the
  same host reaches the gateway.
- **Audit gap.** `ApplyGuardrail` is a CloudTrail data event. If you need it in an audit
  trail, enable data events for `AWS::Bedrock::Guardrail` on a trail your account owner
  chooses. Until then, per-guardrail invocation counts in CloudWatch are the record.
- **No content in logs or labels.** The only added label is the service account subject.

## 5. Troubleshooting
| Symptom | Cause and fix |
|---|---|
| 401 on `/llm` | the agent sent no token. Check the image is v1.8.0 or later and `LLM_GATEWAY_AUTH_MODE=workload-token` is set on the pod |
| 403 on the `observe` route | the agent has no grant. Add it to `guardrailAccess.observe.agents` as `<namespace>/<agent>` |
| 403 on `standard` or `strict` | the guard rejected the request (the body is the platform's rejection message). A 403 with no message is the access rule, so check the agent's ServiceAccount token |
| 503 on every request | `identifier: pending` means the binder has not run. Check the `guardrail-binder` Job in the namespace the `agent-gateway` app installs to and the `Guardrail` status. Otherwise check Bedrock throttling and the gateway logs |
| The agent is rejected at admission with a flag message | `agent_guardrails` is not on for this cluster. See section 3.1 |
| The agent is rejected as below the minimum | raise `profile` to the namespace minimum named in the message |
| The agent is rejected because `env` sets a platform variable | remove the named `LLM_GATEWAY_URL`, `LLM_GATEWAY_AUTH_MODE`, `WORKLOAD_TOKEN_PATH` or `GUARDRAIL_REJECT_MESSAGE` entry from `env`. The platform sets it when guardrails are on |
| No per-agent series | check that the metrics attribute policy rendered and is accepted, that the proxy pods are scraped (job `kubernetes-pods`), and that the agent calls with a ServiceAccount token (other callers read `other`) |
| The proxy pods have no scrape target | the controller sets `prometheus.io/scrape`, `port` and `path` on the proxy pods. Check those annotations on the pod. The `agentgateway-proxy-metrics` Service is not scraped and must not carry scrape annotations, or every counter counts twice |
| A prompt is refused with 403 although it looks harmless | the `PROMPT_ATTACK` filter scores some wording as an attack, for example a prompt that starts "Repeat this text exactly:". Reword it. Use other wording when you test masking |
| A `Guardrail` is not Ready | `kubectl get guardrails.bedrock.aws.upbound.io` and read the condition message. `AccessDenied` on `GetGuardrail` means the provider role lacks the unconditioned read statement (section 3.4). `Invalid ARN Value` means the cross-Region profile was given as a plain ID where the provider needs an ARN. Set `crossRegion.profileId` to an ID (the chart expands it) or a full ARN, and check the Region (section 3.5). A `GuardrailVersion` waits for its `Guardrail` |
| The binder stays pending, or a policy still says `pending` | Check the PostSync Job (`guardrail-binder`) log. It waits for the `Guardrail` ID and the `GuardrailVersion` number, so fix the Crossplane objects first. A log line `cannot write policy <ns>/<name>` means the write failed and the Job fails, so check the binder's RBAC and the policy name. The CronJob retries on its schedule. Until a profile is bound, its route returns 503 |
| A Git change to a guard does not show in `argocd app diff` | Expected. The binder owns `promptGuard.request`. Read the live policy and the binder log |
| `jwt-auth-policy` is Accepted but not Attached, and user tokens get 401 | The gateway cannot fetch the identity provider's JWKS. Read the controller log for `error fetching jwks`, and test the URL from a pod. The controller retries every 15 seconds and the policy attaches once the URL is reachable, with no restart. Fix the network path, not the policy |
| The public load balancer does not answer (connection timeout) although the security group admits you | An account-level VPC Block Public Access setting in `block-ingress` mode drops inbound internet traffic before security groups apply. Check `aws ec2 describe-vpc-block-public-access-options`. Do not switch the mode off. Create a subnet-level exclusion for each subnet of the internet-facing load balancer, mode `allow-bidirectional`, tag it with a purpose and a removal note, and delete it when the test ends (`aws ec2 create-vpc-block-public-access-exclusion --subnet-id <subnet> --internet-gateway-exclusion-mode allow-bidirectional` and `delete-vpc-block-public-access-exclusion --exclusion-id <id>`). A VPC-level exclusion is wider and is a last resort. Exclusions are a security control change, so get approval first |
| Dashboard panels are empty | The panels read recorded series only. Check that the `RuleGroupNamespace` is Synced and Ready on the control-plane cluster, that the AMP rule namespace is ACTIVE, and that the cluster has traffic. On a spoke the namespace must not render (the flag is a string, compared as text) |
| No completion lines in the Bifrost pod log | Bifrost v1.5.0 writes none. Read its request log through the `/api/logs` endpoint with the admin credential |
