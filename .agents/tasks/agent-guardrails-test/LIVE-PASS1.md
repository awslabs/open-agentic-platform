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
| R26 | Applications healthy, binder done | hub | evidence/pass1/part2/ | BLOCKED (2nd run): binder cannot finish, Guardrails not Ready; agent-gateway-* still OutOfSync (hook waits) | No |
| R27 | Gateway and provider roles work | hub | evidence/pass1/part2/simulate.txt | PARTIAL: IAM policy updated and the `GetGuardrail` 403 is gone; policy simulation OK (see Part 2 section); real create-time tagging not reached, blocked by profile ARN error | No |
| R29 | Guardrail and GuardrailVersion Synced and Ready | hub | evidence/pass1/part2/guardrails-live.txt | FAIL: SYNCED False (new error: invalid ARN for `guardrailProfileIdentifier`), no GuardrailVersion, list-guardrails empty | No |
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
