# Live pass 1 result: agent guardrails Phase 1 (#144, #146)

Account `****2816`, Region `us-west-2`. Hub plus spoke `oap-dev`. Feature branch `feat/agent-guardrails-phase0`, test branch `test/agent-guardrails-phase1-live`. Run 2026-12-09 to 2026-12-12 (UTC). Detail per row: `LIVE-PASS1.md`. Install baseline: `INSTALL-RESULT.md`. Evidence: `evidence/pass1/`.

## Final row table (end of the workflow, 2026-12-14 21:40Z UTC)
Final count: 24 PASS, 1 PARTIAL (R27), 1 differs from design and accepted (R28), 3 NOT RUN (R13, R16, R17), 0 FAIL, 0 BLOCKED. Rows were last run on the feature branch head `bd0fd9fa` (merged with `origin/main` 47e5ccfe, merge commit `3df0e178`). Detail: pass 1 `LIVE-PASS1.md`, pass 2 `LIVE-PASS2-NOTES.md`, pass 3 `LIVE-PASS3.md`, merge `MERGE-RESULT.md`, harness `HARNESS-CHECK.md`.
| Row | Final | What changed over the passes |
|---|---|---|
| R01 to R04 | PASS | Passed in pass 1, rerun in pass 3 on oap-dev (R04 not on the hub: no required namespace configured there). |
| R05, R07 to R10 | PASS | Pass 1; rerun in pass 3 on oap-dev and hub. |
| R06 | PASS | Pass 1 PARTIAL. AMP recording rules fixed in pass 2 (D-2, D-5). |
| R11, R12 | PASS | Rerun in pass 3 on both clusters. |
| R13 | NOT RUN | No ExtMCP stub on the EKS Capability setup. |
| R14 | PASS | Pass 1 PARTIAL. Pass 2 proved the 503 and the error counters; pass 3 rerun on oap-dev, policy kept id and version 1. |
| R15 | PASS | Pass 1 PARTIAL. `GuardrailFailOpenFired` proven in AMP in pass 2. |
| R16, R17 | NOT RUN | Need written approval for a throttle run. A capped check (under 1 % of quota, no throttling) ran in pass 2 instead. |
| R18 to R20, R22 | PASS | Pass 1, not affected by later changes. |
| R21 | PASS | Pass 1 PARTIAL. Every dashboard query panel has data since pass 2. |
| R23 | PASS | Pass 1 and 2 BLOCKED by VPC Block Public Access. Pass 3: two subnet exclusions opened the hub ALB; `/llm/*` returns 404 publicly, 200, 401, 403 in cluster. |
| R24 | PASS | Pass 1 and 2 PARTIAL. Pass 3: 13 passed, 1 skipped on hub and oap-dev (oap-dev baseline was 10 passed, 3 failed). |
| R25 | PASS | Pass 1 and 2 PARTIAL. Pass 3: 23 passed, 1 skipped on hub and oap-dev (oap-dev baseline was 13 passed, 10 failed). |
| R26 | PASS | Real id and version 1 on all six `llm-*-guard` policies after every sync; 87 hub Argo apps Synced and Healthy in pass 3. |
| R27 | PARTIAL | `ApplyGuardrail` is a data event and the account trail logs management events only; CloudWatch and policy simulation substitute. |
| R28 | Differs from design, accepted | Agent token reaches Bifrost (`credentialPassthrough`); revisit with Bifrost `is_vk_mandatory: true`. |
| R29 | PASS | Rerun in pass 3 on both clusters. |
Correction: the subject of commit `485da738` says "22 pass". The correct count at that point was 21. Pushed history is not rewritten; this note and `MERGE-RESULT.md` carry the correction.
Open at the end: the two Block Public Access exclusions (`RUNBOOK.md` section 13.1), the test-branch-only commits that must not merge, the `agent-evaluation` image tag mismatch (registry pins `0.2.4`, source says `0.3.1`), and the `strands-agent-base` `v1.8.0` image.
## Current status after live pass 3 (2026-12-14 UTC)

24 of 29 rows pass, 1 passes in part (R27), none fail, 1 differs from the design and is accepted (R28), and 3 were not run (R13, R16, R17). Pass 3 moved R23, R24 and R25 from BLOCKED or PARTIAL to PASS: two subnet-level Block Public Access exclusions made the public ALB reachable, and `jwt-auth-policy` then attached on both clusters by itself, so D-8 is closed. Detail, evidence and the regression rows: `LIVE-PASS3.md`. The two exclusions still exist and are on the cleanup list in `RUNBOOK.md` (section 13.1). The tables below show the pass 2 state, with R23, R24 and R25 superseded by pass 3.

## Current status after live pass 2 (2026-12-14 UTC)

21 of 29 rows pass, 3 pass in part, none fail, 1 differs from the design and is accepted, 1 is blocked and 3 were not run. Partial, accepted, blocked and not-run rows are not counted as passes. Pass 2 detail, commands and timestamps: `LIVE-PASS2-NOTES.md`; evidence: `evidence/pass2/`.

The recorded series, the fail-open alert and the dashboard now work in AMP. The feature branch loads the rules with a Crossplane `RuleGroupNamespace` on the hub (D-2) and the proxy is scraped once (D-5). D-6 is fixed in cycle 3 and proven live both ways. Argo CD now ignores the whole guard list, and the binder writes each guard item from chart values (see the D table below).

| Status | Count | Rows |
|---|---|---|
| PASS | 21 | R01, R02, R03, R04, R05, R06, R07, R08, R09, R10, R11, R12, R14, R15, R18, R19, R20, R21, R22, R26, R29 |
| PARTIAL (not a pass) | 3 | R24, R25, R27 |
| FAIL | 0 | |
| Differs from design, accepted (not a pass) | 1 | R28 |
| BLOCKED | 1 | R23 (and code row G9) |
| NOT RUN | 3 | R13, R16, R17 |

| Row | Pass 1 | Pass 2 | What changed / cause |
|---|---|---|---|
| R01 to R05, R07 to R12, R18, R22, R29 | PASS | PASS | Not rerun. Nothing they depend on changed. |
| R06 | PARTIAL | PASS | `oap_agent_guardrail_requests_total` in AMP with `agent`, `namespace`, `profile`, `outcome`, `hop="model"`; recorded counts equal the calls (3 allowed, 1 blocked, 2 error_blocked, 2 allowed on the FailOpen route, then 5 allowed after 2 more calls). Raw counter from one job only (`kubernetes-pods`). |
| R13 | NOT RUN | NOT RUN | Not in scope on the EKS Capability setup (no ExtMCP stub built or checked). |
| R14 | PARTIAL | PASS | Scratch FailClosed route with a non-shipped profile: 2 calls got 503 `Internal`, and `oap_agent_guardrail_requests_total{outcome="error_blocked"}` = 2 and `oap_agent_guardrail_errors_total` = 2 in AMP. |
| R15 | PARTIAL | PASS | Scratch FailOpen route with a non-shipped profile: 2 calls got 200, and `ALERTS{alertname="GuardrailFailOpenFired",alertstate="firing",cluster="oap-dev",severity="warning"}` = 1 in AMP from 15:03:02Z (first FailOpen call 15:02:49Z). Value 1, not 2 (D-5 fixed). The alert had resolved by 15:54Z after the routes were deleted. |
| R16, R17 | NOT RUN | NOT RUN | The real throttle tests were not run. A capped two-cluster check ran instead: no throttling (see Quota below). |
| R19, R20 | PASS | PASS | Not affected: R19 latency is measured at the client and R20 text units come from CloudWatch, and neither depends on the AMP scrape. The quota burst saw the same 2 text units per call as R20. |
| R21 | PARTIAL | PASS | In AMG, each of the 8 query panels returns data; panel 8 is text. Panel by panel: `evidence/pass2/R21/panels.md`. |
| R23 | BLOCKED | BLOCKED | Public host (VPC Block Public Access). No network control changed. |
| R24 | PARTIAL | PARTIAL | Hub run: rows I1, I2, U2, W1, W2, W3 and W4 pass when run by hand with ServiceAccount tokens; E2 and D1 pass in the suite. U1, U3 and E1 are BLOCKED: they need a Keycloak user token, the Keycloak host timed out from the operator, and the gateway cannot fetch the JWKS (D-8). G1 fails on the hub only because the `mcp-time-access` grant lives in the dev overlay. |
| R25 | PARTIAL | PARTIAL | Hub run: N2 and X1 pass (X1 after creating the `agents` namespace the example targets). 20 rows are BLOCKED on the Keycloak user token. C2 fails on the hub only because the `agentAccess` entries live in the dev overlay. |
| R26 | PASS | PASS | All `llm-*-guard` policies still hold the real id and version 1 after the pass 2 syncs. |
| R27 | PARTIAL | PARTIAL | Shown: CloudTrail `CreateGuardrail` by both provider roles (2026-12-10), a real `UpdateGuardrail` by `oap-dev-bedrock-provider-role` at 15:42:03Z and its revert at 15:42:14Z, and `GetGuardrail` by the provider role. Policy simulation: untagged or other-cluster guardrail is `implicitDeny` for Update, Delete and CreateGuardrailVersion. Not shown: CloudTrail `ApplyGuardrail` by the gateway role, because ApplyGuardrail is a data event and the account's only trail logs management events only. Substitutes: CloudWatch per-guardrail invocations and a gateway-role simulation. |
| R28 | FAIL | Differs from design, accepted | Driven by `credentialPassthrough`. Revisit when Bifrost sets `is_vk_mandatory: true` (Phase 2 bypass chain): the `/llm` routes must then stop forwarding the agent token and send the per-workload virtual key. Pass 2 confirmed the cause read-only: `credential-passthrough-policy` (`backend.auth.passthrough`) targets Gateway `agentgateway-proxy`, the parent of all three `/llm` routes, and Bifrost runs `is_vk_mandatory: false`. |

| Design item | Pass 2 | Evidence |
|---|---|---|
| D-2 rules evaluated in AMP | Fixed and proven | `peeks-oap-agent-guardrails` ACTIVE in AMP with groups `oap-agent-guardrail`, `oap-agent-guardrail-info`, `oap-agent-guardrail-alerts`. First sync left `agent-gateway-oap-dev` Degraded: the spoke also rendered the namespace because the registry passes `"false"` as a string. Fixed in `1cd0f0b8`. |
| D-5 single scrape | Fixed and proven | Service has no `prometheus.io` annotations; AMP series only from `job="kubernetes-pods"`; one call raises the counter by 1. |
| D-6 Git changes reach the guard | Fixed and proven (cycle 3 of 3) | Cycles 1 and 2 failed live. Cycle 1 used index-free JQ paths (feature `99f4e92c`): the sync Succeeded, the app stayed OutOfSync and the live scope did not change. Cycle 2 used `managedFieldsManagers` (test-branch probe `4de9658b`): the app showed Synced and the live scope still did not change. Root cause: `request` is an atomic list, and `RespectIgnoreDifferences` copies the whole live list into the desired object when any field inside it is ignored (Argo CD #27480, #25284, #11876). Cycle 3 (feature `6b1edfde`): Argo ignores `/spec/backend/ai/promptGuard/request` as a whole, and the binder writes each guard item from the ConfigMap `profiles.json` with the real id and version. Live, Git to policy: push 17:25:36Z; binder Job 17:25:49Z to 17:25:54Z logged "bound profile standard to guardrail version 1"; live scope `[SystemPrompt, Messages, ToolOutput]` by 17:26:03Z; id `…4d60q8wayiu8` and version 1 kept; app Synced; 22 of 22 guarded calls during the sync returned 200. Revert: push 17:37:43Z; live scope back to `[Messages, ToolOutput]` by 17:38:09Z, id and version kept, 22 of 22 calls 200, injection 403 afterwards. The identifier was never `pending`. Evidence `evidence/pass2/D-6/cycle3-*`. |
| D-7 dashboard data | Fixed and proven | See R21. |

## Pass 2 commits, Argo health and Bedrock use

Feature branch `feat/agent-guardrails-phase0`, `75df84ef..6b1edfde` (pushed, fast-forward):
- `4bad799b` docs: R28 accepted, D-3 and D-4 notes.
- `5f767b41` fix: scrape the proxy metrics once (D-5).
- `c7a0bb2b` refactor: one source for the rule groups.
- `67372e6e` feat: rules in AMP with a `RuleGroupNamespace` (D-2).
- `2ffe14c3` D-6 whole-list ignore, reverted by `09cc4c23` after code review.
- `99f4e92c` fix: D-6 cycle 1, ignore only the bound id and version (proven not to work live, see the D table).
- `1cd0f0b8` fix: render the AMP rule namespace only when the flag is the string `true` (found live in pass 2).
- `6b1edfde` fix: the binder owns the whole prompt guard item, and Argo CD ignores the list (D-6, cycle 3, proven live).

Test branch `test/agent-guardrails-phase1-live`, `0c909109..` (pushed, fast-forward):
- Merges of the feature branch: `2b963641`, `e54e335c`, `adc10016`, `7784d5c6` (cycle 3).
- D-6 probes and their reverts (test-only): `14093208` and revert `c58d7aac` (standard scope), `4de9658b` and revert `e694fa6a` (cycle 2 probe), `67a0d11f` and revert `63b6add1` (cycle 3 proof). After the reverts the tree equals `7784d5c6`.
- Pass 2 reports and evidence: `c253bd1e`, plus the commit that records cycle 3.

Hub Argo CD after the run (2026-12-14T17:40Z): all 87 applications Synced and Healthy. `argo-workflows-hub` and `backstage-hub`, Degraded since the install, turned Healthy during the run, through no action of this pass. `agent-gateway-*`, `crossplane-agentcore-*`, `otel-collector-*` and `bifrost-*` are Synced and Healthy, and `agent-gateway-oap-dev` carries the whole-list ignore entry.

Bedrock use in pass 2 (CloudWatch `AWS/Bedrock/Guardrails`, 13:40Z to 17:40Z): 102 ApplyGuardrail calls and 204 text units, 2 interventions, with 0 throttles, 0 client errors and 0 server errors. The 4 calls to the scratch routes, which use a non-existent guardrail id, did not reach a guardrail. About 103 model calls went through the gateway: 58 before D-6 cycle 3, 44 during its proof, and at least one agent turn in W3.

Quota check (instead of R16 and R17): Standard tier, 100 ApplyGuardrail requests/s and 200 text units/s (content filter and denied topics). The cap was 25 % (25 req/s, 50 TU/s). Load ran from the hub and `oap-dev` at the same time, 15:40:53Z to 15:41:23Z: 25 calls each, all 200, about 0.8 calls/s per cluster. Peak was 39 calls/min (0.65/s) and 78 TU/min (1.3 TU/s), under 1 % of each quota. `InvocationThrottles` 0. CloudWatch per guardrail: hub standard 26 calls / 52 TU, oap-dev standard 25 / 50, both counted against the same account quota. AMP shows both clusters (25.6 checks each). Client p50/p99: hub 1.208 s / 1.516 s, oap-dev 1.214 s / 1.404 s. Bedrock guard latency average: 390 to 415 ms.

## Pass 1 rows (recounted: R28 accepted instead of FAIL)

| Row | Status | One-line cause |
|---|---|---|
| R01 | PASS | CUE absent or off gives no `/llm/` route and no auth mode. On gives `/llm/standard/v1` and `workload-token`. |
| R02 | PASS | Webhook rejects an unknown profile and lists observe, standard, strict. |
| R03 | PASS | `standard` in a namespace with minimum `strict` is rejected. |
| R04 | PASS | Explicit `enabled: false` rejected in a required namespace. Absent block is accepted and routes to `/llm/strict/v1` (maintainer answer 6). |
| R05 | PASS | Injection and denied topic return 403. Bifrost call count did not move (read from Bifrost `/api/logs`, code row G1 skips on Bifrost v1.5.0). |
| R06 | PARTIAL | `agentgateway_requests_total` carries the `agent` label from `jwt.sub` on proxy and AMP. `oap_agent_guardrail_requests_total` has no series: nothing evaluates the recording rules (D-2). |
| R07 | PASS | `observe` without grant gets 403 (Authorization). Granted agent gets 200. |
| R08 | PASS | Any agent gets 200 on standard and strict. No token gets 401. Other Host gets 404. |
| R09 | PASS | Masking proven after one test fix (G3 prompt reworded, cycle 1 of 3). Strict also masks name and address and blocks key, password, card. |
| R10 | PASS | sha256 of the sent clean prompt equals sha256 of the content Bifrost stored. |
| R11 | PASS | An argument Deny rule does not enforce (design 3.10). |
| R12 | PASS | The same rule under Allow refuses the call. |
| R13 | NOT RUN | Needs a stub ExtMCP gRPC server and policy that are not in the repo. |
| R14 | PARTIAL | Gateway half proven: 503 reason `Internal`, Bifrost unchanged, series in proxy and AMP. `error_blocked` recorded series not available (D-2). |
| R15 | PARTIAL | FailOpen returns 200 and the counter rises. The alert expression returns a value in AMP but the alert did not fire: no guardrail rule group in AMP (D-2). |
| R16 | NOT RUN | Gated, needs user approval. |
| R17 | NOT RUN | Gated, needs user approval. |
| R18 | PASS | Graceful proxy delete: 45 of 45 calls 200. Grace period 1: 59 of 60, one 8 s client timeout. No call reached the model unguarded through the gateway. Bifrost is reachable directly from the agent pod (Phase 2, D7). |
| R19 | PASS (measured) | Gateway and guard add 0.455 s p50 and 0.883 s p99 on `oap-dev`, 50 calls each path. |
| R20 | PASS (measured) | Shipped scope 2 + 2 text units per call (about $0.0005). Default scope with system prompt 2.4 + 2.4 (about $0.0006). |
| R21 | PARTIAL | Dashboard "Agent Guardrails" is in AMG with 13 panels, no manual import. Panels are empty because they read only recorded series (D-7). |
| R22 | PASS | No PrometheusRule or GrafanaDashboard without the APIs. Each renders when its API is present. |
| R23 | BLOCKED | Public host unreachable (VPC Block Public Access). Static route check only. |
| R24 | PARTIAL | Identity suite on `oap-dev`: 10 passed, 3 failed (U1, U3, E1), same as Phase 0 baseline. User tokens get 401 (JWKS not fetchable, D-8). Hub run not done. |
| R25 | PARTIAL | Delegation suite on `oap-dev`: 13 passed, 10 failed, same 10 user-token rows as baseline. Hub run not done. |
| R26 | PASS | All six `llm-<profile>-guard` policies hold real id and version 1. `agent-gateway-*` and `crossplane-agentcore-*` Synced and Healthy. Two unrelated apps stay Degraded (see Argo table). |
| R27 | PARTIAL | Provider role: 6 CreateGuardrail and 6 CreateGuardrailVersion OK, all six guardrails carry the cluster tag, GetGuardrail OK. UpdateGuardrail never happened (policy simulation only). Gateway ApplyGuardrail worked in every guarded call, but no CloudTrail check was recorded. |
| R28 | Differs from design, accepted | Driven by credentialPassthrough. Revisit when Bifrost sets is_vk_mandatory: true (Phase 2 bypass chain): the /llm routes must then stop forwarding the agent token and send the per-workload virtual key. Pass 1 saw `authorization: Bearer <agent JWT>` on 3 of 3 forwarded calls inside the Bifrost pod (was FAIL). |
| R29 | PASS | 3 Guardrails and 3 GuardrailVersions per cluster Synced and Ready. `list-guardrails` shows 6 READY, tier STANDARD. |

## Commits

Feature branch `feat/agent-guardrails-phase0` (head `75df84ef`):
- `b74c6805`, `fd494f6b`, `5c302e7d`, `5a54e3b5`: unconditioned guardrail reads (IAM fix) and docs.
- `418fdc43`, `b55663c4`: render `guardrailProfileIdentifier` as the profile ARN.
- `1c0db142`: forward `ingressInboundPrefixLists`.
- `a818edf4`: reword the G3 prompt.
- `5c88e793`, `0ab108ec`, `75df84ef`: design section 9 discrepancies D-1 to D-8.

Test branch `test/agent-guardrails-phase1-live` (head `0d47e7d6` before this report):
- Test-only settings: `218923c1` (`requiredNamespaces` gr-required=strict and the observe grant `gr-test/gr-granted`), `18765b40` (HTTPRoute weight 1), `e246fde6` and its revert `19d7551e` (R20 scope override that never reached the live policy).
- Install-only, never merge: `8fb9c05e`, `25abcf5e`, `4dedd7ee`.
- Merges of the feature branch: `a3526677`, `c240c77b`, `1b15661e`, `49de4481`, `6dbcff25`, `70066f67`, `0fe1883e`.
- Evidence docs: `1a4d9952`, `d132c1d8`, `037d90e9`, `705013a7`, `c3158aed`, `a88a08ba`, `0d47e7d6`.

Before the test branch is merged or synced anywhere else, revert `218923c1` (its namespaces and agents are deleted) and drop the install-only commits.

## Argo health on the hub

At install (`INSTALL-RESULT.md`): 86 applications, 78 Synced and Healthy. After the run (2026-12-12T16:04Z): 87 applications, 85 Synced and Healthy. The extra one is `ack-pod-identities-oap-dev` (Synced, Healthy). Cleanup later reported the same 85 of 87.

| App | At install | After the run |
|---|---|---|
| agent-gateway-hub | OutOfSync, Healthy | Synced, Healthy |
| agent-gateway-oap-dev | OutOfSync, Healthy | Synced, Healthy |
| bifrost-oap-dev | OutOfSync, Healthy | Synced, Healthy |
| crossplane-agentcore-hub | OutOfSync, Degraded | Synced, Healthy |
| crossplane-agentcore-oap-dev | OutOfSync, Healthy | Synced, Healthy |
| cluster-addons | Synced, Degraded | Synced, Healthy |
| argo-workflows-hub | Synced, Degraded | Synced, Degraded (cause not found) |
| backstage-hub | Synced, Degraded | Synced, Degraded (also before the install) |

## Bedrock use

Source: `evidence/pass1/bedrock-usage.md`. About 267 model calls plus the unguarded R24 and R25 agent calls (not counted), 216 guard checks, about 352 text units. R20 units are measured in CloudWatch (88 for the two runs); the rest are estimated at 1 unit per short guard check. This includes 5 model calls and 7 guard checks from one accidental run of the live suites against `oap-dev` (not used as evidence, its leftover Application was deleted).

## Root causes and proposed fixes

| Finding | Root cause | Fix |
|---|---|---|
| Guardrails never Ready at install (R26, R27, R29) | The provider calls `GetGuardrail` on the placeholder `xpstubguardrail0`. The role allowed it only with a cluster tag condition, and AWS returns AccessDenied for a missing resource. | Fixed on the feature branch (`b74c6805`, `5c302e7d`). One statement `ReadGuardrailsWithoutTagCondition`: actions `bedrock:GetGuardrail`, `bedrock:ListGuardrails`, `bedrock:ListTagsForResource`; resource `arn:aws:bedrock:us-west-2:<account ending 2816>:guardrail/*`; no condition. Writes keep the tag condition. No further missing permission was found. |
| Provider error `Invalid ARN Value` | The chart set the short profile id `us.guardrail.v1:0`. The provider needs an ARN. | Fixed in `418fdc43`: renders `arn:aws:bedrock:<region>:<account>:guardrail-profile/<id>`. |
| R28 token at Bifrost | `credentialPassthrough.enabled: true` attaches `backend.auth.passthrough` to the Gateway that parents the `/llm` routes. | Accepted while Bifrost runs `is_vk_mandatory: false`. Revisit in the Phase 2 bypass chain. |
| R06, R14, R15, R21 recorded series, alert, dashboard | No component evaluated the PrometheusRule and AMP had no guardrail rule group (D-2, D-7). | Fixed in pass 2: `RuleGroupNamespace` on the hub (`67372e6e`, `1cd0f0b8`). All four rows pass. |
| R15 alert value 2 | Proxy metrics were scraped twice, by pod annotation and by the chart Service annotation (D-5). | Fixed in pass 2: Service annotations removed (`5f767b41`). The alert value is 1. |
| R24, R25 user-token rows | Gateways cannot fetch the Keycloak JWKS from the public host, so `jwt-auth-policy` is Accepted but not Attached (D-8). | Needs the Block Public Access decision, or an in-cluster JWKS URL. Not changed. |
| Config changes to a guard do not apply (D-6) | `promptGuard.request` is an atomic list. With `RespectIgnoreDifferences`, ignoring any field inside it makes Argo CD copy the whole live list into the desired object (upstream issues #27480, #25284, #11876). Pass 2 proved it live for index-free JQ paths and for `managedFieldsManagers`. | Fixed in `6b1edfde` (cycle 3): Argo ignores the whole list; the binder writes the item from chart values via the ConfigMap. Proven live both ways. |

## Rows that need the Block Public Access decision

R23 (BLOCKED), G9 (code row for the public host, not run), and the user-token rows of R24 and R25 plus their hub runs. No VPC Block Public Access setting or security group was changed.

## Rows that need the user's approval

R16 and R17 (the real throttle and two-cluster quota run) stay NOT RUN. Pass 2 ran a capped check instead (under 1 % of the quotas, no throttling); see above.

## For the design maintainers

- D-1: the agent token reaches Bifrost (R28). Accepted: driven by credentialPassthrough; revisit when Bifrost sets is_vk_mandatory: true (Phase 2 bypass chain).
- D-2: recording rules and alerts were not evaluated in pass 1. Pass 2: fixed with a `RuleGroupNamespace`; series, alert and dashboard proven in AMP and AMG.
- D-3: "Repeat this text exactly" scores as a prompt attack on standard, so masking tests need other wording.
- D-4: Bifrost v1.5.0 writes no completion lines to its pod log.
- D-5: duplicate metrics scrape doubled every count in AMP. Fixed in pass 2 (one scrape, pod annotation).
- D-6: Git changes to guard scope, action or failure mode do not apply after first creation. A FailOpen to FailClosed change would also not apply. Pass 2: both narrower ignore shapes failed live for the same Argo CD cause (atomic list). Fixed by letting the binder own the whole guard item. Guard changes are applied by the binder within one sync, and `argocd app diff` no longer shows differences inside `promptGuard.request`.
- D-7: dashboard was empty because of D-2. Pass 2: every query panel has data.
- D-8: JWKS not reachable from the spoke through the public host.
- Bifrost stays reachable from the agent pod without a token or a guard (Phase 2, D7).
- R13 is not in scope on the EKS Capability setup (NOT RUN).
## Review pass 1 fixes
- The R26 row in `LIVE-PASS1.md` now cites `evidence/pass1/argo-after/argo-apps-hub.txt` (agent-gateway-*, crossplane-agentcore-* and cluster-addons Synced and Healthy) and is marked as matching the design. The blank R19 to R25 cells and the Result block are filled or cross-referenced. No row status changed.
- The account id and operator IP are masked in `evidence/pass1/environment/w2.sh` and `install.log`. A scan of `evidence/pass1/`, `INSTALL-RESULT.md` and `install.log` found no full account id, operator IP, token or password value. `install.log` and `install.start` stay untracked and are not committed. The rest of `evidence/pass1/` is committed.
