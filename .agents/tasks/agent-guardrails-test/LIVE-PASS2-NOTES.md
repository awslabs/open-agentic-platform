# Live pass 2 notes: agent guardrails Phase 1

Run 2026-12-14, 13:46Z to 17:46Z (UTC). Account `****2816`, Region `us-west-2` (from `config.local.yaml`; the CLI default is `us-east-1`, so every AWS call passes `us-west-2`). Hub `~/.kube/hub-guardrails.kc` context `hub`, spoke `~/.kube/oap-dev-guardrails.kc` context `oap-dev`. `AWS_PROFILE` unset, caller role `Admin` (Isengard). Argo CD is the EKS Capability (managed). Evidence: `evidence/pass2/` (account masked, operator IP masked, no tokens or passwords). Helper scripts: `evidence/pass2/environment/`. Status table: `LIVE-PASS1-RESULT.md`.

Versions: EKS `v1.37.1-eks-91f89a9` (hub and `oap-dev`), kubectl `v1.34.1`, aws-cli `2.34.40`, helm `v3.18.4`, promtool `3.16.0`, agentgateway controller and proxy `v1.7.0`, Bifrost `v1.5.0`. Feature head `6b1edfde` (it was `1cd0f0b8` until D-6 cycle 3). Test head before the first report commit: `c58d7aac`.

Not done, by instruction: no task install or destroy, `oap-prod` not touched, no VPC Block Public Access, security group or network control changed, no IAM permission added, no ExtMCP stub, no R16 or R17 throttle test, gateway auth policy unchanged.

## 1. Sync of the merged test branch (13:46Z to 14:05Z)

- 13:47Z `agent-gateway-hub` synced `e54e335c`, and the hub created `RuleGroupNamespace peeks-oap-agent-guardrails` (Synced, Ready).
- `agent-gateway-oap-dev` went Degraded: `RuleGroupNamespace peeks-oap-agent-guardrails ... cannot resolve references: ... Workspace.amp.aws.upbound.io "peeks-amp" not found`. Cause: the registry renders `guardrails.amp.rules.enabled` as the string `"false"` on spokes, and the template tested the value for truth, so the string counted as true. The spoke object never got a workspace id and `atProvider` was empty, so it held no AWS resource.
- Fix on the feature branch: `1cd0f0b8` compares `toString ... "true"`, the same as the `guardrails.enabled` gate. It adds tests for `"false"`, `"False"`, `""` and `"true"`. `python -m pytest applications/agent-evaluation/tests -k guardrails -q`: 177 passed. Pushed fast-forward and merged into the test branch as `adc10016`. In the test worktree the same command gives 175 passed and 2 failed. The 2 failures are `test_guardrails_flag_is_off_in_every_environment[control-plane|dev]`, which also fail at `e54e335c`, because the install-only commits switch the flag on.
- The Degraded app kept retrying the old revision (retry #7). It was moved on with a hard refresh annotation and `status.operationState.phase=Terminating`. The next auto-sync at 14:04:25Z applied `adc10016`, pruned the spoke namespace object and came up Synced and Healthy.
- AMP (`aws amp list-rule-groups-namespaces`, workspace `peeks-observability-amp`): `peeks-oap-agent-guardrails` ACTIVE, modified 13:48:54Z. Groups in its data (`evidence/pass2/argo-health/amp-rule-namespace-data.yaml`): `oap-agent-guardrail` (interval 30s, 9 recording rules), `oap-agent-guardrail-info`, `oap-agent-guardrail-alerts` (GuardrailFailClosedRefusals, GuardrailFailOpenFired, GuardrailDataStale).

## 2. R28 cause check (14:14Z, read-only)

`evidence/pass2/R28/credential-passthrough-check.txt`. The chart sets `credentialPassthrough.enabled: true`, and template `credential-passthrough-policy.yaml` renders `backend.auth.passthrough: {}`. Live `credential-passthrough-policy` targets Gateway `agentgateway-proxy` (Valid, Attached), and that Gateway is the parent of `llm-observe`, `llm-standard` and `llm-strict`. Bifrost governance plugin: `is_vk_mandatory=false`. The token seen in pass 1 is the caller's own JWT (`sub` the agent SA, `aud` agentgateway), which is exactly what passthrough forwards. Nothing disabled live.

## 3. D-5 and R06 (14:15Z to 15:09Z)

- Service `agentgateway-proxy-metrics` on both clusters carries only the Argo tracking annotation; the proxy pod carries `prometheus.io/scrape: "true"`, port `15020`, path `/metrics` (`evidence/pass2/D-5/scrape-targets.txt`).
- `count by (job,cluster) (agentgateway_requests_total)`: only `job="kubernetes-pods"` on hub and oap-dev.
- Test agent: namespace `gr-pass2`, ServiceAccount `gr-p2`, token `kubectl create token gr-p2 --audience agentgateway --duration 30m` (not stored). Calls through a kubectl tunnel to `svc/agentgateway-proxy` 8080, Host `agentgateway-proxy.agentgateway-system.svc.cluster.local`, model `claude-sonnet`, `max_tokens` 8 (`environment/gcall.py`, `environment/withpf.sh`).
- 15:02:36Z to 15:02:50Z (`R06/calls.txt`): 3 clean on `/llm/standard/v1` (200), 1 injection (403 "blocked by the platform guardrail"), 2 on `/llm/gr-failclosed-test/v1` (503 "failed to process LLM request"), 2 on `/llm/gr-failopen-test/v1` (200). 15:06:34Z and 15:06:36Z: 2 more clean (200).
- AMP, raw (`R06/amp-after.txt`): one series per route and status from `kubernetes-pods`; values equal the calls (3, 1, 2, 2; then 5).
- AMP, recorded (`R06/amp-recorded.txt`): `oap_agent_guardrail_requests_total{namespace="gr-pass2",agent="gr-p2"}` with outcome allowed 3 (then 5), blocked 1, error_blocked 2 (profile `gr-failclosed-test`), allowed 2 (profile `gr-failopen-test`); `oap_agent_guardrail_errors_total` 2; `oap_agent_guardrail_failopen_total` 2; `oap_agent_guardrail_findings_total{action="Reject"}` 1; `oap_agent_guardrail_info{profile="standard",failure_mode="FailClosed",profile_version="2"}` 1; latency count series per profile. The recorded rules rename `agent` to the short name and add `namespace`, so a query by the full `system:serviceaccount:...` subject returns nothing.
- Note: `oap_agent_guardrail_last_success_timestamp_seconds` appeared only after the second batch (15:08:47Z = 1797260868, 15:07:48Z). Its expression is `increase(...[2m]) > 0`, which skips the first sample of a new series, so the first calls of a new agent do not move it. Not a fault, but the freshness panel lags for a brand-new agent.

## 4. R14 and R15 (15:02Z to 15:54Z)

Scratch objects `evidence/pass2/R15/scratch-routes.yaml`, label `oap.dev/live-test=guardrails-pass2`: two HTTPRoutes (`/llm/gr-failopen-test`, `/llm/gr-failclosed-test`) and two AgentgatewayPolicies with a non-existent guardrail id (`gr00000000000`), FailOpen and FailClosed. No shipped profile was changed.
- R14: the two 503 calls appear as `outcome="error_blocked"` in AMP (count 2).
- R15 (`R15/amp-alerts-firing.txt`): `ALERTS{alertname="GuardrailFailOpenFired",alertstate="firing",cluster="oap-dev",component="agent-guardrails",severity="warning"}` 1. The first firing sample is at 1797260582 (15:03:02Z), with the first FailOpen counter sample at the same time; the first FailOpen call was at 15:02:49Z. It never showed as pending (the rule has no `for`). Severity is `warning` because the scratch profile is not in `deliberateFailOpen`.
- Cleanup at 15:09:18Z (`R15/cleanup.txt`). At 15:54:45Z `ALERTS{component="agent-guardrails"}` returned no series, so the alert had resolved (it uses a 10-minute window).

## 5. D-6 (15:25Z to 17:39Z)

Before (`D-6/before.txt`): `llm-standard-guard` identifier `…4d60q8wayiu8`, version 1, FailClosed, Reject, scope `[Messages, ToolOutput]`. Live ignore entry: jqPathExpressions `.spec.backend.ai.promptGuard.request[].bedrockGuardrails.identifier` and `.version`, syncOptions `ServerSideApply=true`, `RespectIgnoreDifferences=true`.

- Cycle 1 (feature `99f4e92c`, already live). The test-only commit `14093208` adds `SystemPrompt` to the standard scope in the dev overlay. It was pushed at 15:26:18Z, and Argo synced `14093208` at 15:28:00Z: "successfully synced (all tasks run)", policy `serverside-applied`. The app stayed OutOfSync on `AgentgatewayPolicy llm-standard-guard`, and the live scope did not change through 15:29:46Z (`D-6/watch-change.txt`). managedFields (`D-6/argo-cycle1.txt`): `f:spec.f:backend.f:ai.f:promptGuard.f:request: {}` is owned by `argocd-controller` (Apply, last 2026-12-09) and by `OpenAPI-Generator` (the binder, Update 2026-12-11), so the list is atomic.
- Cycle 2 probe (test-only `4de9658b`, registry entry plus `managedFieldsManagers: [OpenAPI-Generator]`). The ApplicationSet picked it up at 15:35:47Z. The app turned Synced while the live scope was still `[Messages, ToolOutput]` (`D-6/watch-cycle2.txt`), so Argo then hid the Git change completely.
- Root cause: with `RespectIgnoreDifferences=true`, Argo CD patches the desired object with live values for ignored paths. For a custom resource that patch replaces arrays whole, so any ignored field inside `request[]` brings back the whole live list. This matches upstream issues argoproj/argo-cd #27480, #25284 and #11876. Cycle 3 is the plan's "binder owns the whole item"; it was first implemented as `2ffe14c3` and reverted in code review, so it went to the orchestrator for a decision, which chose it (option A).
- Restore: reverts `e694fa6a` and `c58d7aac` were pushed at 15:36:44Z, and the tree equals `adc10016`. The live policy kept identifier `…4d60q8wayiu8`, version 1, FailClosed, `[Messages, ToolOutput]` the whole time. It was never `pending`, and guarded calls kept working (the 15:40Z burst got 50 of 50 200s).
- Cycle 3 (feature `6b1edfde`, merged as `7784d5c6`, 16:45Z):
  - Argo ignores `/spec/backend/ai/promptGuard/request` as a whole (one JSON pointer). The chart renders each profile's desired guard item (failureMode, action, scope, region, response, guardrail and policy names) into the `guardrail-binder` ConfigMap as `profiles.json`. The binder writes the whole item with the real id and version, as a JSON patch with a `test` of the old item. It never writes `pending`. A failed write logs `cannot write policy <ns>/<name>` and fails the Job. RBAC is unchanged.
  - Tests: `-k guardrails` 189 passed; the full agent-evaluation suite 601 passed.
  - Rollout: the app synced `7784d5c6` at 16:47:17Z. The binder Job logged "all guardrail profiles bound" with no write (live already matched). The ApplicationSet regenerated the ignore entry at 16:55:55Z, and the app was Synced and Healthy (`D-6/cycle3-sync.txt`).
  - Git to policy (`D-6/cycle3-forward-*`): test-only commit `67a0d11f` (standard scope plus `SystemPrompt`) pushed at 17:25:36Z. A guarded call ran every 3 s on `/llm/standard/v1` from 17:25:29Z. Argo synced `67a0d11f`; the PostSync binder ran 17:25:49Z to 17:25:54Z and logged "bound profile standard to guardrail version 1". The live scope was `[SystemPrompt, Messages, ToolOutput]` at 17:26:03Z, with id `…4d60q8wayiu8`, version 1 and FailClosed kept. The app stayed Synced and Healthy. All 22 calls returned 200; none got 503.
  - Revert (`D-6/cycle3-revert-*`): revert `63b6add1` pushed at 17:37:43Z. The live scope was back to `[Messages, ToolOutput]` by 17:38:09Z, id and version kept, 22 of 22 calls 200. An injection afterwards got 403. The binder logged "bound profile standard to guardrail version 1".
  - State after (`D-6/cycle3-after.txt`): all three guard policies hold their real id and version 1 and their Git values. The tree equals `7784d5c6`.
  - Result: D-6 PASS, cycle 3 of 3. No identifier was ever `pending` during a normal sync.

## 6. R21 (15:37Z)

Temporary AMG VIEWER service account `gr-pass2-r21-viewer` (id 5), with a 1800 s token kept in a private temp file. It was deleted at 15:37:49Z and the token file removed. Every query panel returns data; see `evidence/pass2/R21/panels.md`.

## 7. Quota check (15:39Z to 15:55Z)

- Service Quotas (`quota/service-quotas.txt`): ApplyGuardrail 100 requests/s (L-9072D6F0), 200 TU/s content filter and denied topics on the Standard tier (L-6B3D3DE4, L-5755FAB6), 500 TU/s sensitive information and word filters.
- CloudWatch over the 24 h before the burst (`quota/cloudwatch-24h-before.txt`): 6 calls, 12 TU, 0 throttles; 1 call = 1 ApplyGuardrail request = 2 TU on the shipped scope.
- Sizing (`quota/plan.md`, written before the run): one sequential client per cluster with at least 1 s between call starts. The upper bound was 2 req/s and 4 TU/s combined, which is 2 % of each quota.
- Run 15:40:53Z to 15:41:23Z (`quota/burst-hub.txt`, `quota/burst-oap-dev.txt`): hub 25 calls, 25 × 200, 0.812/s, p50 1.208 s, p99 1.516 s; oap-dev 25 calls, 25 × 200, 0.82/s, p50 1.214 s, p99 1.404 s. No 429, no 503, no throttle text; the stop rule never triggered.
- CloudWatch after (`quota/cloudwatch-after.txt`, `quota/cloudwatch-per-guardrail.txt`): 51 calls (50 burst plus 1 hub check), 102 TU, peak 39 calls/min and 78 TU/min, `InvocationThrottles` 0, client and server errors 0, guard latency average 390 ms and 415 ms (max 702 ms). Per guardrail: hub standard `…jrhifcmaxloj` 26 calls / 52 TU, oap-dev standard `…4d60q8wayiu8` 25 / 50. Both count against the one account quota in the Region.
- AMP (`quota/amp-after.txt`): `increase(agentgateway_guardrail_checks_total{action="Allow"}[20m])` hub 25.6, oap-dev 25.6; recorded p50 0.90 s and p99 2.46 s per cluster (histogram buckets, coarser than the client numbers).

## 8. R27 (15:42Z to 15:53Z)

- Real UpdateGuardrail (`R27/update-probe.txt`). At 15:42:01Z `kubectl patch guardrail.bedrock.aws.upbound.io oap-dev-observe --type merge` changed `blockedInputMessaging`. That field is on the DRAFT only, so the gateway's published version 1 did not change. The provider updated AWS by 15:42:10Z. Argo selfHeal (on for `crossplane-agentcore-oap-dev`) restored the Git value, and AWS was back by 15:42:18Z. Version 1 still READY with the original message, DRAFT `updatedAt` 15:42:14Z.
- CloudTrail (`R27/cloudtrail-1.txt`): `UpdateGuardrail` by `oap-dev-bedrock-provider-role` at 15:42:03Z and 15:42:14Z, no error; `CreateGuardrail` by `oap-dev-bedrock-provider-role` (3) and `hub-bedrock-provider-role` (3) on 2026-12-10; `GetGuardrail` by `oap-dev-bedrock-provider-role`.
- ApplyGuardrail: CloudTrail logs it as a data event (resource type `AWS::Bedrock::Guardrail`). The account's only trail, `IsengardTrail-DO-NOT-DELETE`, has `DataResources: []` and no advanced selectors (`R27/cloudtrail-data-events.txt`), so no ApplyGuardrail event exists to read. The trail was not changed. Substitutes: CloudWatch per-guardrail invocations (section 7). The gateway role policies (`R27/gateway-role.txt`) allow only `bedrock:ApplyGuardrail`, on cluster-tagged guardrails and the guardrail profile. There were no `AssumeRoleForPodIdentity` events in the last 6 h, because the proxy pods are days old.
- Policy simulation (`R27/policy-simulation.txt`, `R27/gateway-role-simulation.txt`). For `oap-dev-bedrock-provider-role`, `bedrock:UpdateGuardrail`, `DeleteGuardrail` and `CreateGuardrailVersion` are `implicitDeny` on an untagged guardrail and on one tagged `hub`, and `allowed` with tag `oap-dev`. For the gateway roles, `ApplyGuardrail` is allowed only with the role's own cluster tag, and `UpdateGuardrail` is always `implicitDeny`.
- Proposed (not applied) to close the CloudTrail gap: an advanced event selector on a trail the account owner chooses, `eventCategory=Data`, `resources.type=AWS::Bedrock::Guardrail`. This is an account-level logging change with a cost, so it is left to the user.

## 9. R24 and R25 on the hub (16:05Z to 16:33Z)

- Prerequisites: `examples/mcp-servers/mcp-time-server.yaml` and `my-assistant.yaml` applied to the hub (running, healthy at 16:06Z).
- Identity suite: `SPOKE_KUBECONFIG=~/.kube/hub-guardrails.kc HUB_KUBECONFIG=~/.kube/hub-guardrails.kc KEYCLOAK_HOST=<platform domain> uv run pytest -m identity -q -rA`, result 1 failed, 3 passed, 1 skipped, 9 errors. All 9 errors are `httpx.ConnectTimeout` on the Keycloak token endpoint. The `tokens` fixture fetches the user token first, so the ServiceAccount rows errored too. G1 fails because `mcp-time-access` is rendered only from the dev overlay.
- The same rows were run by hand without a user token (`environment/idrows.py`, `R24-R25/identity-hub-manual.txt`): I1, I2, U2 (401), W1 (200), W2 (403), W3 (200), W4 (401). All pass.
- Delegation suite: `uv run pytest -m delegation -q -rA`, result 2 failed, 1 passed, 1 skipped, 20 errors, all 20 Keycloak `ConnectTimeout`. C2 fails because the `agentAccess` entries for `deleg-restricted` live in the dev overlay (card 404 instead of 403). X1 failed on a missing `agents` namespace; after creating it, X1 passed (`R24-R25/delegation-hub-X1-rerun.txt`), and the namespace was deleted again.
- Compared with pass 1 on `oap-dev` (identity 10 passed and 3 failed; delegation 13 passed and 10 failed): pass 1 could still reach Keycloak and got 401 at the gateway (D-8). In pass 2 the Keycloak host times out from the operator machine, so the user-token rows are BLOCKED before they reach the gateway.
- Cleanup at 16:33Z: `delegation-matrix` (left by the suite), `mcp-time-server` and `my-assistant` deleted on the hub; no OAM applications remain.

## 10. Cleanup and final state (16:34Z to 17:46Z)

Namespaces `gr-pass2` deleted on both clusters (the `oap-dev` one again after the D-6 proof, 17:39Z; re-checked clean on both clusters at 17:45Z, `evidence/pass2/cleanup.txt`). No namespace with label `oap.dev/live-test` and no labeled scratch route or policy remain on either cluster. The only AMG service account is `crossplane-1796849158`. Hub Argo CD at 17:40Z: all 87 applications Synced and Healthy, including `argo-workflows-hub` and `backstage-hub`, which recovered on their own (`evidence/pass2/argo-health/argo-after.txt`).

## Bedrock use in pass 2

102 ApplyGuardrail calls and 204 text units, 2 interventions (the two injections), from CloudWatch 13:40Z to 17:40Z (`evidence/pass2/bedrock-usage-cloudwatch.txt`). About 103 model calls through Bifrost: 5 standard, 2 FailOpen, 1 hub check, 50 burst, 44 during the D-6 proof, plus at least one agent turn in W3.
