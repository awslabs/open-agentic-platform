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
| R01 | CUE absent, off, on | | | | |
| R02 | Unknown profile rejected | | | | |
| R03 | Below the namespace minimum rejected | | | | |
| R04 | Disabled or absent rejected in a required namespace | | | | |
| R05 | Injection blocked, Bifrost records no call | | | | |
| R06 | `jwt.sub` attribution (log, then metric) | | | | |
| R07 | `observe` 403 without grant, 200 with | | | | |
| R08 | `standard` and `strict` 200 for any agent, 401 without token | | | | |
| R09 | PII masked (`ANONYMIZED` in trace) | | | | |
| R10 | Clean prompt byte-identical | | | | |
| R11 | Argument Deny does not enforce | | | | |
| R12 | Allow denies all | | | | |
| R13 | ExtMCP stub gets `jwt.sub` via `metadata_context` | | | | |
| R14 | Guard unreachable: refused, status code, `error_blocked` | | | | |
| R15 | Deliberate FailOpen and its alert | | | | |
| R16 | Throttle behavior (gated) | | | | |
| R17 | Two-cluster quota run (gated) | | | | |
| R18 | Gateway killed | | | | |
| R19 | Added latency p50 and p99 | | | | |
| R20 | Text units and cost per call, two scopes | | | | |
| R21 | Dashboard in the observability stack | | | | |
| R22 | Chart renders without prometheus-operator CRDs | | | | |
| R23 | `/llm/*` not reachable through the public ingress | | | | |
| R24 | Identity suite, v1.7.0 | | | | |
| R25 | Delegation suite, v1.7.0 | | | | |
| R26 | Applications healthy, binder done | hub, oap-dev | evidence/pass1/part2/after-arn-fix-guardrails-and-binder.txt | PASS for the binder: all six `llm-<profile>-guard` policies hold real id and version 1, no `pending`. crossplane-agentcore-* Synced and Healthy. Open: agent-gateway-* still OutOfSync (only HTTPRoute llm-observe, llm-standard, llm-strict), argo-workflows-hub, backstage-hub, cluster-addons Degraded (pre-existing) | Partly |
| R27 | Gateway and provider roles work | hub, oap-dev | evidence/pass1/part2/ (list-guardrails-and-tags.txt, cloudtrail.txt, simulate.txt) | PASS for the provider role: 6 CreateGuardrail and 6 CreateGuardrailVersion calls OK, every guardrail carries `platform.gitops.io/cluster` (hub or oap-dev), GetGuardrail OK (50 calls), no denial; untagged-resource denial shown by policy simulation. Not run: real UpdateGuardrail (no spec change happened) and the gateway role ApplyGuardrail | Partly |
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
