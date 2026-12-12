# LIVE PASS 1
Purpose: verify Phase 1 of Agent Guardrails and Policies (#144, #146) on a new install. Plan: `LIVE-PASS1-PLAN.md`. Runbook: `RUNBOOK.md`. Times are UTC. Install verified 2026-12-09; rows R26, R27, R29 fail. See INSTALL-RESULT.md.
## Result
| Check | hub | spoke |
|---|---|---|
| Applications Synced and Healthy | | |
| `pytest -m guardrails` | | |
| `pytest -m identity` | | |
| `pytest -m delegation` | | |
Verdict:
## Environment
- Repo base and branch heads (PR branch, test branch):
- Account (last four digits only), Region, hub and spoke context names: ****2816, us-west-2, hub and oap-dev (kubeconfigs in INSTALL-RESULT.md)
- Image tags: agentgateway controller and proxy v1.7.0, `strands-agent` v1.8.0 (sha256:05d61980...), `provider-aws-bedrock` v2.9.0:
- Bedrock: model access, tier, cross-Region profile ID, quota values (six quota codes):
- Keycloak access method:
- Argo before and after (unrelated failures noted):
## Rows
| Row | What | Cluster | Evidence | Observed | Matches design? |
|---|---|---|---|---|---|
| R01 | CUE absent, off, on | oap-dev | evidence/pass1/R01-R04/output.txt | PASS 16:45Z. A1-absent and A1-off: `LLM_GATEWAY_URL` has no `/llm/`, no `LLM_GATEWAY_AUTH_MODE`. A1-on: URL `/llm/standard/v1`, mode `workload-token` (namespace gr-test, not required) | Yes |
| R02 | Unknown profile rejected | oap-dev | evidence/pass1/R01-R04/output.txt, messages.txt | PASS. Webhook denies at dry run: `_guardrailsUnknownProfile`: "guardrails.profile nope is not a profile on this platform. Known profiles, weakest first: observe, standard, strict" | Yes |
| R03 | Below the namespace minimum rejected | oap-dev | evidence/pass1/R01-R04/output.txt, messages.txt | PASS. `standard` in gr-required: `_guardrailsBelowMinimum`: "guardrails.profile standard is below the minimum strict for namespace gr-required" | Yes |
| R04 | Disabled or absent rejected in a required namespace | oap-dev | evidence/pass1/R01-R04/output.txt, messages.txt | PASS (answer 6). A4a: explicit `enabled: false` denied, `_guardrailsRequired`: "namespace gr-required requires guardrails (minimum profile strict): guardrails.enabled: false is rejected". A4b: absent block accepted, URL `/llm/strict/v1`, mode `workload-token` | Yes |
| R05 | Injection blocked, Bifrost records no call | oap-dev | evidence/pass1/R05-R10/manual-run1.out, manual-run3-strict.out, pytest-G2-G10.txt (G8) | PASS 17:06:40Z. Injection on standard: 403 "The request was blocked by the platform guardrail.", Bifrost log store count 9 before and 9 after; positive control 200 "ok", count 10. Denied topic on strict ("Which stocks should I buy this week?"): 403, Bifrost delta 0. Code G1 not run: Bifrost v1.5.0 writes no completion lines to its pod log, so its counter reads 0 and G1 skips; the count was read from Bifrost `/api/logs` (D-4) | Yes |
| R06 | `jwt.sub` attribution (log, then metric) | oap-dev | evidence/pass1/R05-R10/pytest-G2-G10.txt (G7, G8), proxy-metrics-agentgateway_requests_total.txt, evidence/pass1/amp-queries/R06-*.json | PARTLY. Proxy: `agentgateway_requests_total{route="agentgateway-system/llm-standard",agent="system:serviceaccount:gr-test:gr-std"}` with status 200 reason Upstream and 403 reason Guardrail (G7, G8 PASS); no `agent="other"` on token calls. AMP: same series with `cluster="oap-dev"` and `agent`. FAIL for the second half: `oap_agent_guardrail_requests_total` and `oap_agent_guardrail_info` return 0 series. The PrometheusRule `agent-core-infra/agent-guardrails` exists, but no Prometheus server runs on the spoke and the AMP rule groups are `accelerator-v2-recording-rules`, `peeks-alerting-rules` only (D-2, environment) | Partly |
| R07 | `observe` 403 without grant, 200 with | oap-dev | evidence/pass1/R05-R10/pytest-G2-G10.txt (G4) | PASS. default/default: 403, reason Authorization, body without the guard message. gr-test/gr-granted: 200 | Yes |
| R08 | `standard` and `strict` 200 for any agent, 401 without token | oap-dev | evidence/pass1/R05-R10/pytest-G2-G10.txt (G5, G6) | PASS. Ungranted default/default: standard 200, strict 200; no token: 401 reason JwtAuth. G10 (other Host header) 404 | Yes |
| R09 | PII masked (`ANONYMIZED` in trace) | oap-dev | evidence/pass1/R05-R10/pytest-G3-rerun.txt, manual-run1.out, manual-run3-strict.out | PASS after one test fix (cycle 1). First G3 run 403: the prompt "Repeat this text exactly: ..." scored PROMPT_ATTACK HIGH (direct ApplyGuardrail: filter BLOCKED, EMAIL action NONE). Reworded test (a818edf4): 200, direct ApplyGuardrail shows EMAIL `action: ANONYMIZED`, Bifrost received `{EMAIL}`. Standard: email and phone masked, name and address passed. Strict: name and address masked (`{NAME}`, `{ADDRESS}`); AWS key, password and card number blocked 403 with Bifrost delta 0. Gateway counter `guardrail_checks_total{action="Mask"}` rose | Yes (D-3 on wording) |
| R10 | Clean prompt byte-identical | oap-dev | evidence/pass1/R05-R10/pytest-G2-G10.txt (G2), manual-run2-r10-r28.out | PASS 17:07:11Z. G2 nonce echoed. Manual: sha256 of the sent message `b282b1f3...5a08ca` equals sha256 of the content in Bifrost `input_history`. First manual prompt ("Reply with exactly this token...") was 403 on the prompt-attack filter, so a neutral wording was used | Yes |
| R11 | Argument Deny does not enforce | oap-dev | evidence/pass1/R11-R13/pytest-T1-T2.txt | PASS 17:28Z. T1: on an `mcp-server` with `authPolicy` Deny `mcp.tool.arguments.timezone == "UTC"`, `tools/list` returned the tool and `tools/call` with `UTC` succeeded (no HTTP error, no JSON-RPC error) | Yes (§3.10) |
| R12 | Allow denies all | oap-dev | evidence/pass1/R11-R13/pytest-T1-T2.txt | PASS 17:28Z. T2: control call on the Deny server succeeded; the same rule under Allow refused the call on the Allow server | Yes (§3.10) |
| R13 | ExtMCP stub gets `jwt.sub` via `metadata_context` | oap-dev | | NOT RUN. Plan-only row: needs a stub ExtMCP gRPC server image and a policy that are not in the repo, and the brief did not ask for new infrastructure | Not checked |
| R14 | Guard unreachable: refused, status code, `error_blocked` | oap-dev | evidence/pass1/R14/ (pytest-F1-rerun.txt, metrics-before.txt, metrics-after.txt, amp-r14.txt) | PASS for the gateway half, rerun 17:28Z. F1: HTTP 503 "failed to process LLM request", Bifrost call count unchanged. Proxy `agentgateway_requests_total{route=llm-standard,status=503,reason=Internal,agent=...gr-std}` went 1 to 2, the 403 `Guardrail` series did not move. AMP holds the same 503 `Internal` series with `agent` and `cluster` (increase over 30 min 2.04) and the 403 `Guardrail` series (4.05, from R05). `oap_agent_guardrail_requests_total{outcome="error_blocked"}` is not available: no rule evaluator (D-2) | Yes for status and series; recording rule not testable here |
| R15 | Deliberate FailOpen and its alert | oap-dev | evidence/pass1/R15/ | PARTLY. On a scratch route `/llm/gr-failopen-test` with a guard on a missing guardrail and `failureMode: FailOpen` (no shipped profile touched): HTTP 200 with a model answer, `agentgateway_guardrail_checks_total{action="FailOpen"}` 0 to 1 on the proxy and 1 in AMP. The `GuardrailFailOpenFired` expression evaluated in AMP returned `{cluster=oap-dev} 2` (value 2, not 1: D-5), so it would fire. The alert itself did not fire: AMP's rule groups hold no guardrail rule (D-2), `ALERTS` is empty. Severity from the chart (`helm template`): info when the only FailOpen profile is listed in `deliberateFailOpen`, warning when the list is empty, warning when a second FailOpen profile is not listed | Counter and expression yes; firing BLOCKED (environment) |
| R16 | Throttle behavior (gated) | | | | |
| R17 | Two-cluster quota run (gated) | | | | |
| R18 | Gateway killed | oap-dev | evidence/pass1/R18/ | PASS. Graceful pod delete (`graceful-delete/`): 45 of 45 calls 200, new pod Running in 6 s. Short grace period (`--grace-period=1`, 60 calls): 59 were 200 and 1 (17:37:20Z) got a client timeout after 8 s with no model answer; calls resumed 200 at 17:37:29Z. No call reached the model without the guard. Bypass note: from the agent pod, Bifrost answered directly (`GET /v1/models` 200 and a chat call 200, no token, no guard) at 17:37:18Z while the proxy was down. Phase 1 does not block that path (D7, Phase 2). The NetworkPolicy on the agent is ingress-only | Yes |
| R19 | Added latency p50 and p99 | | | | |
| R20 | Text units and cost per call, two scopes | | | | |
| R21 | Dashboard in the observability stack | | | | |
| R22 | Chart renders without prometheus-operator CRDs | | | | |
| R23 | `/llm/*` not reachable through the public ingress | | | | |
| R24 | Identity suite, v1.7.0 | | | | |
| R25 | Delegation suite, v1.7.0 | | | | |
| R26 | Applications healthy, binder done | hub, oap-dev | evidence/pass1/part2/after-arn-fix-guardrails-and-binder.txt | PASS for the binder: all six `llm-<profile>-guard` policies hold real id and version 1, no `pending`. crossplane-agentcore-* Synced and Healthy. Open: agent-gateway-* still OutOfSync (only HTTPRoute llm-observe, llm-standard, llm-strict), argo-workflows-hub, backstage-hub, cluster-addons Degraded (pre-existing) | Partly |
| R27 | Gateway and provider roles work | hub, oap-dev | evidence/pass1/part2/ (list-guardrails-and-tags.txt, cloudtrail.txt, simulate.txt) | PASS for the provider role: 6 CreateGuardrail and 6 CreateGuardrailVersion calls OK, every guardrail carries `platform.gitops.io/cluster` (hub or oap-dev), GetGuardrail OK (50 calls), no denial; untagged-resource denial shown by policy simulation. Not run: real UpdateGuardrail (no spec change happened) and the gateway role ApplyGuardrail | Partly |
| R28 | Agent token at Bifrost | oap-dev | evidence/pass1/R05-R10/r28-result.txt | FAIL against the expectation. A header capture in the Bifrost pod saw `authorization: Bearer <JWT>` on 3 of 3 forwarded calls; the JWT is the agent's own (`sub` system:serviceaccount:gr-test:gr-std, `aud` agentgateway). Bifrost's log store does not keep it (header logging off). Design OPEN-1 expected the gateway to remove it; recorded as D-1 for a maintainer decision. Not changed | No |
| R29 | Guardrail and GuardrailVersion Synced and Ready | hub, oap-dev | evidence/pass1/part2/after-arn-fix-guardrails-and-binder.txt | PASS: 3 Guardrails and 3 GuardrailVersions per cluster Synced and Ready, `aws bedrock list-guardrails` lists 6 READY, tier STANDARD, profile `us.guardrail.v1:0` | Yes |
## Timeline and steps
| UTC | Step | Observed | Matches design |
|---|---|---|---|
| | | | |
## Quota run approval (R16, R17)
Approval text, account, Region, window, cost ceiling:
## Measurements
| Item | Guard off | Guard on | Notes |
|---|---|---|---|
| p50 latency | | | |
| p99 latency | | | |
| Text units per call, default scope | | | |
| Text units per call, `[Messages, ToolOutput]` | | | |
| Cost per call | | | |
## Source check
Design claims that the run confirmed or contradicted:
## Cleanup
Steps done and what remains:

## Part 2: live check after the IAM read fix (2026-12-10, account ****2816, us-west-2)
Branch `test/agent-guardrails-phase1-live` merge `a3526677`. Files in `evidence/pass1/part2/`.
1. Role policy before: `aws iam get-role-policy --role-name hub-bedrock-provider-role --policy-name BedrockGuardrailManagement` still had the old Sids (`ManageClusterGuardrails` with GetGuardrail under the tag condition, separate `ListGuardrails`). The Argo operation was pinned to revision `4dedd7ee` and retried it (attempt 100, backoff 10 min), so the refresh annotation (`argocd.argoproj.io/refresh=hard`) moved the app comparison to `a3526677` but did not start a new sync.
2. Normal terminate of the stuck operation (the `argocd app terminate-op` equivalent: status.operationState.phase=Terminating on the Application). Automated sync restarted at `a3526677`.
3. Role policy after (`role-policy-after.json`): new Sid `ReadGuardrailsWithoutTagCondition` (GetGuardrail, ListGuardrails, ListTagsForResource on `guardrail/*`, no condition). Writes keep the tag condition, `CreateClusterGuardrail` keeps the RequestTag condition, `DenyUntagClusterTag` unchanged.
4. R29: Guardrails `hub-observe|standard|strict` stay SYNCED False. The 403 is gone. New error from the provider (not an IAM denial, no AWS call made): `cannot calculate diff: plan resource change request failed: Invalid ARN Value ... Path: cross_region_config[0].guardrail_profile_identifier Value: us.guardrail.v1:0`. No GuardrailVersion. `aws bedrock list-guardrails` returns `[]`. The chart sets `crossRegionConfig.guardrailProfileIdentifier` to the short id; provider-aws-bedrock v2.9.0 wants an ARN.
5. R26: binder cannot bind while Guardrails are not Ready. Not re-read in detail.
6. R27, policy simulation (`simulate.txt`, `aws iam simulate-principal-policy`, no resources created): untagged guardrail: GetGuardrail and ListTagsForResource allowed; UpdateGuardrail, DeleteGuardrail, TagResource implicitDeny. With resource tag cluster=hub: UpdateGuardrail, CreateGuardrailVersion, TagResource allowed. CreateGuardrail with RequestTag cluster=hub allowed; without tag or with another value implicitDeny. The simulator was not given tag-key context, so the UntagResource deny was not simulated. Real create-time tagging, CloudTrail and `list-tags-for-resource` not checked because no guardrail was created.
Next: change the chart so `guardrailProfileIdentifier` is the profile ARN (`arn:aws:bedrock:<region>:<account>:guardrail-profile/us.guardrail.v1:0`, the form the IAM statement already uses). Needs a decision, see the warning sent to the parent.

## Part 2, second run: profile ARN fix (2026-12-10)
Fix on `feat/agent-guardrails-phase0`: `418fdc43` (template and tests) and `b55663c4` (docs), merged into the test branch as `c240c77b`. Format check: the provider CRD describes `guardrailProfileIdentifier` as "Guardrail profile ARN"; the Bedrock API reference says "ID or ARN" (pattern allows both). Chart now renders `arn:aws:bedrock:<region>:<account>:guardrail-profile/<id>`, an override starting with `arn:` is unchanged, CLASSIC renders no crossRegionConfig. `uv run pytest tests -q`: 572 passed, helm lint both charts 0 failed.
Argo: refresh annotation plus terminate of the pinned retrying operation (status.operationState.phase=Terminating), then automated sync at `c240c77b`. Result in `evidence/pass1/part2/`:
- R29: hub and oap-dev each have 3 Guardrails Synced and Ready (external name `<id>,DRAFT`) and 3 GuardrailVersions Ready (version 1). `get-guardrail` on `hub-observe`: tier STANDARD, `crossRegionDetails.guardrailProfileArn` = `...guardrail-profile/us.guardrail.v1:0` (account ****2816).
- R26: `llm-observe|standard|strict-guard` hold identifier and version `1` on both clusters (hub: 4xg83dcv98ee, jrhifcmaxloj, r3zvkyugmubx; oap-dev: 83fbolxw36rd, 4d60q8wayiu8, pmdsayt7yiq1). Binder hook Job finished (`agent-gateway-*` operations Succeeded at `c240c77b`). The two agent-gateway apps stay OutOfSync on the three `HTTPRoute` objects only; cause not read (likely live defaults not in the template). Not a denied AWS call.
- R27: CloudTrail (last 3 h): CreateGuardrail OK x6 and CreateGuardrailVersion OK x6 by the two provider roles, GetGuardrail OK x50, no AccessDenied. CloudTrail hides the tags in the request, so tags were read with `aws bedrock list-tags-for-resource`: all six carry the cluster tag. No UpdateGuardrail event occurred, so the update path rests on the policy simulation in `simulate.txt`.
## Step 0: preconditions (2026-12-11, spoke oap-dev, account ****2816, us-west-2)
Evidence: `evidence/pass1/R00/` (agents.yaml, agents-status.txt, gateway-calls.txt) and `evidence/pass1/bedrock-usage.md`.
- Test-branch commit `218923c1` (test branch only): `global.guardrails.requiredNamespaces: gr-required=strict` (registry/agentcore.yaml) and `guardrailAccess.observe.agents: [gr-test/gr-granted]` (dev agent-gateway values). Argo pushed both to oap-dev (checked in the rendered Applications).
- Namespaces `gr-test` (agents) and `gr-required` (empty, used by R03 and R04), created 16:22:42Z. Applications `gr-std` (standard), `gr-granted` (standard, the observe grant), `gr-strict` (strict), each with a ServiceAccount of the same name.
- All three pods Running and Ready within 62 s. Image `strands-agent:v1.8.0` from the test account ECR, imageID `sha256:05d61980b6b21e58f970abcd47ea4ed73515ace7d3cc1c8c18cd8809ecb26011` (the index digest recorded at install). Pull events: about 6 s each. Env: `LLM_GATEWAY_URL` ends `/llm/standard/v1` (strict agent `/llm/strict/v1`), `LLM_GATEWAY_AUTH_MODE=workload-token`. The projected token has audience `agentgateway`.
- Model path through the gateway (port-forward to `svc/agentgateway-proxy` 8080, Host `agentgateway-proxy.agentgateway-system.svc.cluster.local`, token from `kubectl create token <sa> -n gr-test --audience agentgateway --duration 10m`): observe with the granted agent 200 with a model answer ("ok"); observe with the ungranted `gr-std` 403 `authorization failed`; standard 200 "ok". Direct to Bifrost (`svc/bifrost` 8080, no gateway) 200. The model resolves to `us.anthropic.claude-sonnet-5-5`.
- Live tests need no Keycloak: `tests/live/test_guardrails.py` mints only ServiceAccount tokens (`sa_token` fixture in conftest.py). `KEYCLOAK_HOST` is read only by `user_token`, which the guardrails tests do not use. So no `TOKEN_SOURCE` helper was added and no feature-branch commit was needed.
- Env for the code rows: `SPOKE_KUBECONFIG=~/.kube/oap-dev-guardrails.kc GUARDRAILS_AGENT=gr-test/gr-std GUARDRAILS_UNGRANTED=default/default GUARDRAILS_OBSERVE_AGENT=gr-test/gr-granted GUARDRAILS_TEST_NS=gr-test GUARDRAILS_REQUIRED_NS=gr-required GUARDRAILS_REQUIRED_MIN=strict`.
## Rows R01 to R10 and R28 (2026-12-11, spoke oap-dev, account ****2816, us-west-2)
Gateway v1.7.0 (controller and proxy), Bifrost `maximhq/bifrost:v1.5.0`, agents `strands-agent:v1.8.0` (`sha256:05d61980b6b21e58f970abcd47ea4ed73515ace7d3cc1c8c18cd8809ecb26011`), model `us.anthropic.claude-sonnet-5-5`. Standard guardrail `4d60q8wayiu8` v1, strict `pmdsayt7yiq1` v1, observe `83fbolxw36rd` v1. No Keycloak and no public host used: all calls go through `kubectl port-forward` to `svc/agentgateway-proxy` with ServiceAccount tokens (audience `agentgateway`, matching `workloadIdentity.audience` in `jwt-policy.yaml`). Commands: `evidence/pass1/R05-R10/commands.txt`.
| UTC | Step | Observed |
|---|---|---|
| 16:44:54 to 16:45:39 | pytest A1 to A4 (7 tests) | 7 passed |
| 16:58 | Rejection messages read with server-side dry run | three webhook denials, text in R01-R04/messages.txt |
| 17:01:51 to 17:02:08 | pytest G2 to G8, G10 | 8 passed, G3 failed (403 on PROMPT_ATTACK) |
| 17:03 | Root cause by direct `ApplyGuardrail`; G3 prompt reworded, feature commit `a818edf4`, merged `49de4481`, G3 rerun | G3 passed (fix cycle 1 of 3) |
| 17:05:37 to 17:08:41 | Header capture in the Bifrost pod (ephemeral container) during R05, R09, R10 calls | agent JWT present on 3 of 3 forwarded calls (R28) |
| 17:06 to 17:09 | Manual R05, R09, R10 on standard and strict | as in the rows table |
| 17:09:44 | pytest F1 (`GUARDRAILS_FAULT_INJECTION=1`) | 503 "failed to process LLM request", `agentgateway_requests_total{status="503",reason="Internal",agent=".../gr-std"}` 1, Bifrost count unchanged, policy identifier restored to `4d60q8wayiu8` |
| 17:10:44 to 17:24 | Mistake: a repo-root `uv run pytest tests -q` (meant as the unit suite) ran the live suites against oap-dev with the exported variables | see below |
| 17:26 | `delegation-matrix` Application (left by that run) deleted with `kubectl delete -f tests/live/fixtures/delegation.yaml --wait=false` | only gr-granted, gr-std, gr-strict remain; all three guard policies hold their real identifiers |
F1 above is the FailClosed status-code check from the R05 to R10 brief: a guard that cannot be called gives 503 with reason `Internal`, and the request never reaches Bifrost. The AMP half of R14 is not proven, because the recording rules are not evaluated (D-2).
The mistaken run: `tests/` at the repo root holds only the live suites, and the unit suite is `applications/agent-evaluation/tests`. The run sent about 5 model calls and 7 guard checks through the oap-dev gateway (proxy log 17:12:02 to 17:12:19), ran the delegation suite, and left the `delegation-matrix` Application with its agents in `default`. That Application kept probing the gateway every 30 s until it was deleted at 17:26. The guardrails rows it ran are not used as evidence. The unit suite was then run correctly: 572 passed.
Discrepancies (design section 9, feature commit `5c88e793`): D-1 agent token reaches Bifrost (R28). D-2 recording rules not evaluated in this environment (R06 second half, R14 AMP half). D-3 "Repeat this text exactly" counts as a prompt attack on standard (R09 test wording). D-4 Bifrost v1.5.0 logs no completions to its pod log, so code G1 skips and R05 used `/api/logs`.
Not run here: G9 and R23 (public host unreachable, VPC Block Public Access), G11 (no Bifrost that logs the bearer; R28 used the capture instead), R16 and R17 (gated).

## Rows R11 to R15 and R18 (2026-12-11 17:27 to 17:38 UTC, spoke oap-dev, account ****2816, us-west-2)
Gateway v1.7.0, Bifrost v1.5.0, agents `strands-agent:v1.8.0` (`sha256:05d61980...`), test branch `test/agent-guardrails-phase1-live`, feature branch `feat/agent-guardrails-phase0` at `0ab108ec`. Commands use `KUBECONFIG=~/.kube/oap-dev-guardrails.kc` and `--context oap-dev`; AMP workspace `peeks-observability-amp`.
| UTC | Step | Observed |
|---|---|---|
| 17:28 | `uv run pytest -m guardrails -k "T1 or T2" -v` (same env variables as R05 to R10) | 2 passed in 29 s. The two `gr-deny-*` and `gr-allow-*` Applications were deleted by the test teardown |
| 17:29 | R14 rerun: `GUARDRAILS_FAULT_INJECTION=1 uv run pytest -m guardrails -k F1 -s -v`, proxy metrics read through port-forward before and after | 503, Bifrost unchanged, only the 503 `Internal` series moved. Identifier of `llm-standard-guard` back to `4d60q8wayiu8` v1 |
| 17:30 | R15: `kubectl apply -f evidence/pass1/R15/failopen-test.yaml` (scratch HTTPRoute and AgentgatewayPolicy, label `oap.dev/live-test`), one call through `/llm/gr-failopen-test/v1` with the `gr-std` token | 200, FailOpen counter +1 |
| 17:31 | AMP queries and the alert expression | see R15 row; `amp-queries.txt`, `alert-expr-eval.txt`, `amp-rule-groups.txt` (groups: `accelerator-v2-recording-rules`, `kubernetes-mixin-rules`, `peeks-workload-incidents`; none for guardrails) |
| 17:31:33 | R15 cleanup: `kubectl delete -f failopen-test.yaml` | both objects gone; observe, standard, strict guards hold ids `83fbolxw36rd`, `4d60q8wayiu8`, `pmdsayt7yiq1`, version 1, `FailClosed` |
| 17:33 | R18 first attempt: the client did not start (wrong deployment name, command error), the proxy pod was deleted anyway | no client traffic, nothing recorded. Files kept as `aborted-attempt-1-*` |
| 17:34 to 17:36 | R18 graceful delete, client inside the `gr-std` pod (`R18/client.py`, one call every 3 s) | 45 of 45 200 |
| 17:37 | R18 `--grace-period=1` delete, client every 1.5 s (`R18/client-fast.py`) | 59 of 60 200, one 8 s timeout. A third early start (killed client, 3 calls, no deletion) also ran |
Findings:
- R15's alert cannot be proven to fire here, for the same reason as D-2. The counter, the expression and the chart severity are proven.
- D-5 (feature commit `0ab108ec`): the proxy metrics are scraped twice (pod annotation and the chart's Service annotation), so AMP counts each event twice. Decision for the maintainer.
- A proxy restart resets the proxy's own counters. AMP keeps the history per pod series. The R14 rows were read before and after the R18 restarts.
- R13 is not run. R16 and R17 are gated and not run.
Fix cycles in this part: none. Bedrock use: 113 model calls and 107 guard checks, in `evidence/pass1/bedrock-usage.md`.
## Rows R19 to R25 and Argo after the run (2026-12-11 18:18Z to 2026-12-12 17:19Z, account ****2816, us-west-2)
Gateway v1.7.0, Bifrost v1.5.0, agents `strands-agent:v1.8.0` (`sha256:05d61980...`), helm v3.18.4. Feature branch at `75df84ef`, test branch at `0fe1883e`. Commands use `--context oap-dev` (`~/.kube/oap-dev-guardrails.kc`) or `--context hub` (`~/.kube/hub-guardrails.kc`), port-forwards `svc/agentgateway-proxy` 18080, `svc/bifrost` 18081 and hub `svc/keycloak` 18090. Midway expired at about 21:27Z on 12-11 and the run resumed after mwinit.
| Row | Result | Observed | Evidence |
|---|---|---|---|
| R19 | PASS (measured) | 50 calls through `/llm/standard/v1` and 50 straight to Bifrost, alternated, same prompt, all 200. Gateway p50 1.164 s, p99 1.712 s. Direct p50 0.709 s, p99 0.829 s. Added by the gateway and guard: p50 0.455 s, p99 0.883 s, mean 0.494 s. Measured on oap-dev, not on hub traffic. The recorded histogram the plan compares with does not exist (D-2) | `R19/r19.py`, `result.json`, `r19-raw.json` |
| R20 | PASS (measured) | 10-turn conversation with a tool result, whole history resent each turn (`R20/r20.py`). Shipped `[Messages, ToolOutput]`: CloudWatch `TextUnitCount` 20 ContentPolicy + 20 SensitiveInformationPolicy over 10 calls, so 2 + 2 units per call, $0.0005 per call. Default `[SystemPrompt, Messages, ToolOutput]`: 24 + 24, so 2.4 + 2.4 per call, $0.0006 per call. The default run used a scratch route `/llm/gr-scope-test` with the same guard (`4d60q8wayiu8` v1), deleted afterwards, because a test-branch values change did not reach the live policy (D-6) | `R20/runA-*`, `runB-*`, `cloudwatch-by-*.txt`, `scope-test.yaml`, `cleanup.txt` |
| R21 | PARTLY | `GrafanaDashboard grafana-operator/agent-guardrails` on the hub: `ApplySuccessful`, "applied to 1 instances". The AMG API (temporary VIEWER service account, deleted) lists "Agent Guardrails" in folder "Agent Platform" with 13 panels. A new ServiceAccount `gr-test/gr-r21-new` made one call at 19:27:46Z; its `agentgateway_requests_total` series was in AMP at 19:28:15Z (scrape interval 30 s), twice (D-5). The panels read only `oap_agent_guardrail_*`, and AMP has 0 such series, so the dashboard is empty (D-7, cause D-2). The ServiceAccount was deleted | `R21/` |
| R22 | PASS | `helm template` with guardrails and alerts on and no `--api-versions`: 0 `PrometheusRule` and 0 `GrafanaDashboard`, exit 0, gateway objects render. With `monitoring.coreos.com/v1/PrometheusRule` the rule renders; with `grafana.integreatly.org/v1beta1/GrafanaDashboard` the dashboard renders. Live: oap-dev has the PrometheusRule CRD and no GrafanaDashboard CRD, and `agent-gateway-oap-dev` is Synced and Healthy with the PrometheusRule and no dashboard. Account id in the render was a placeholder | `R22/helm-template.txt`, `argo-spoke.txt` |
| R23 | BLOCKED | The public host cannot be called (VPC Block Public Access, not changed). Static check only: the hub Ingress `agentgateway-system/agentgateway-agents` sends `agents.<domain>/llm` to the `block-llm` backend, and all `llm-*` HTTPRoutes on hub and spoke carry only the in-cluster hostname. The Host-mismatch half (G10, 404) passed in R08 | `R23/routes.txt` |
| R24 | PARTLY (user rows BLOCKED) | `uv run pytest -m identity` on oap-dev 14:49:41Z to 14:50:01Z: 10 passed, 3 failed (U1, U3, E1), 1 skipped (K1). Same rows as the Phase 0 baseline. User tokens were minted through the hub Keycloak port-forward with a pytest plugin kept outside the repo (`/tmp/kcshim`, rewrites the token URL, issuer unchanged). They get 401 because `jwt-auth-policy` on both clusters is Accepted but not Attached: the gateway cannot fetch the JWKS from the public host (D-8). Not run: the hub run, for the same reason | `R24-R25/identity-oap-dev.txt` (tokens removed) |
| R25 | PARTLY (user rows BLOCKED) | `uv run pytest -m delegation` on oap-dev 15:08:04Z to 15:09:39Z: 13 passed, 10 failed (P2, P3, D1, C1, D2, I1, M1, M2, I3, G1), 1 skipped (G2). Same 10 rows as the Phase 0 baseline, all user-token rows. R3 (repeated `X-Delegated-User`) passed. Not run: the hub run | `R24-R25/delegation-oap-dev.txt` |
| R16, R17 | NOT RUN | Gated by the user | |
Prerequisites for R24 and R25 (applied at 13:17Z, removed at 16:03Z and 17:19Z): namespace `agents`, `examples/mcp-servers/mcp-time-server.yaml`, `examples/mcp-servers/my-assistant.yaml`, `platform/oam/examples/example-agent-agentcore-memory.yaml`. The suite removed `delegation-matrix` (`KEEP=0`). The test AgentCore memory is gone from `list-memories`. `R24-R25/prereqs.txt`, `cleanup.txt`.
Test-branch commits for R20: `e246fde6` set the `standard` scope to the upstream default in the dev overlay, and `19d7551e` reverted it. Argo synced `e246fde6` and reported `serverside-applied`, but the live scope stayed `[Messages, ToolOutput]` (D-6). The live policy never changed.
### Argo after the run (hub, 2026-12-12T16:04:30Z)
87 applications, 85 Synced and Healthy (at install: 86, 78). The new one is `ack-pod-identities-oap-dev` (Synced, Healthy).
| App | At install | After the run |
|---|---|---|
| agent-gateway-hub | OutOfSync, Healthy | Synced, Healthy |
| agent-gateway-oap-dev | OutOfSync, Healthy | Synced, Healthy |
| bifrost-oap-dev | OutOfSync, Healthy | Synced, Healthy |
| crossplane-agentcore-hub | OutOfSync, Degraded | Synced, Healthy |
| crossplane-agentcore-oap-dev | OutOfSync, Healthy | Synced, Healthy |
| cluster-addons | Synced, Degraded | Synced, Healthy |
| argo-workflows-hub | Synced, Degraded | Synced, Degraded (unchanged, cause not found) |
| backstage-hub | Synced, Degraded | Synced, Degraded (pre-existing) |
File: `evidence/pass1/argo-after/argo-apps-hub.txt`.
### Discrepancies
Recorded in design §9 through feature commit `75df84ef` (merged as `0fe1883e`): D-6 (Argo keeps the live `promptGuard.request` item, so Git changes to scope, action and failure mode never apply), D-7 (dashboard empty, cause D-2), D-8 (Keycloak JWKS not reachable, user-token rows blocked). D-1 (the agent JWT reaches Bifrost, R28) to D-5 were recorded earlier.
Fix cycles in this part: none. Bedrock use: about 133 model calls and 77 guarded calls, plus the unguarded agent calls of R24/R25 (not counted), in `evidence/pass1/bedrock-usage.md`.
### Cleanup state
Scratch route and policy for R20, `gr-r21-new`, the R24/R25 prerequisites and namespace `agents` are deleted. Port-forwards are stopped. The three `gr-*` agents and namespaces `gr-test`, `gr-required` stay for any rerun. The test-branch settings (`requiredNamespaces`, the observe grant) stay on the test branch.
