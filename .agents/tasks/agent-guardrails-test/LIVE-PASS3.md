# Live pass 3: agent guardrails Phase 1, public endpoint and regression

Run 2026-12-14, 17:58Z to 20:10Z (UTC). Account `****2816`, Region `us-west-2`. Hub context `hub` (`~/.kube/hub-guardrails.kc`), spoke context `oap-dev` (`~/.kube/oap-dev-guardrails.kc`), `AWS_PROFILE` unset, caller role `Admin`. Versions: EKS `v1.37.1`, agentgateway controller and proxy `v1.7.0`, Bifrost `v1.5.0`. Feature head `bd0fd9fa`, test head before this report `56ad9dcf`. Evidence: `evidence/pass3/` (account masked, hosts shown as `<idp host>`, `<agents host>`, `<domain>`; no tokens or passwords). Helper scripts: `evidence/pass3/env/`.

Not done, by instruction: no `task install` or `task destroy`, `oap-prod` untouched, no Block Public Access, security group or other network control change, no IAM permission added, no ExtMCP stub (R13), no throttle test (R16, R17), gateway auth policy semantics unchanged.

## 1. JWKS and `jwt-auth-policy` (17:58Z)

- Both policies are `Accepted=True` and `Attached=True` ("Attached to all targets"). `Attached` last changed at 16:43:34Z on the hub and 16:44:25Z on oap-dev, the same minute the public endpoint began to answer.
- Controller logs: the last `error fetching jwks` lines are at 16:43:07Z (hub) and 16:44:12Z (oap-dev), repeated every 15 s. After that the fetches succeed (`fetching jwks`, every 5 minutes for Keycloak and for the cluster OIDC issuer).
- Cause of the earlier "Accepted, not Attached": the Keycloak URL could not be fetched. Once it was reachable, the controller's own 15 s retry attached the policy. No cache problem, no controller restart, no issuer URL change. Nothing was changed. Controller pods are 3 days old, 0 restarts.
- Result: PASS on both. Evidence: `R24-R25/` (suites that need the JWKS now pass).

## 2. Results per row

| Row | Cluster | Result | Evidence and note |
|---|---|---|---|
| JWKS / Attached | hub, oap-dev | PASS | section 1 |
| R23 / G9 public host | hub (the only public ingress) | PASS | `R23/public-host.txt`. `https://<agents host>/llm/standard/v1/models`, `/llm`, `/llm/standard/v1/chat/completions` and `/llm/strict/v1/models` return 404 with no token, with a valid ServiceAccount token (aud `agentgateway`, GET and POST) and with a garbage token. The Ingress `agentgateway-agents` answers `/llm` with the ALB fixed response (`R23/ingress-annotations.txt`). Positive control: `/mcp/mcp-time` on the same host returns 401, so the public path reaches the gateway and only `/llm` is blocked. Suite row G9 with `GUARDRAILS_PUBLIC_HOST` set: PASS on both runs. The oap-dev spoke has no Ingress, so the public half applies to the hub only |
| R23 in-cluster route | hub, oap-dev | PASS | `R23/in-cluster.txt`, through `kubectl port-forward` to `svc/agentgateway-proxy`: clean call 200, bad token 401, injection 403 "blocked by the platform guardrail" on both clusters |
| R24 identity suite, user-token rows (`KEYCLOAK_HOST` = public host) | hub | PASS | 13 passed, 1 skipped (K1, by design). First run with no hub grants: 12 passed, 1 failed (G1: `mcp-time-access` lives in the dev overlay). Test-only commit `56ad9dcf` adds the dev grants to the control-plane overlay, as Phase 0 did; after the sync G1 passes. Phase 0 baseline hub: 13 passed, 1 skipped. Same |
| R24 | oap-dev | PASS | 13 passed, 1 skipped. Phase 0 baseline: 10 passed, 3 failed (U1, U3, E1 on a gateway that could not fetch the JWKS). Better than baseline: U1, U3, E1 now pass |
| R25 delegation suite | hub | PASS | 23 passed, 1 skipped (G2, unit-test only). Phase 0 baseline: 23 passed, 1 skipped. Same. Needed the AgentCore memory example (`my-agent`) and the grants; without them 15 then 12 rows failed for those reasons (P3 card 404: no `my-agent`) |
| R25 | oap-dev | PASS | 23 passed, 1 skipped. Phase 0 baseline: 13 passed, 10 failed. All 10 earlier failures are gone |
| R01 to R04 | oap-dev | PASS | `regress/g-ks.txt`: A1 (absent, off, on), A2, A3, A4a, A4b all pass (required namespace `gr-required`, minimum `strict`) |
| R05 | oap-dev | PASS | G1 (injection blocked, Bifrost records no call) |
| R07 | oap-dev, hub | PASS | G4 (`observe` needs a grant; `gr-test/gr-granted` 200) |
| R08 | oap-dev, hub | PASS | G5 (standard and strict for any agent), G6 (no token 401), G10 (other Host header 404) |
| R09 | oap-dev, hub | PASS | G3 (PII does not reach the model) |
| R10 | oap-dev, hub | PASS | G2 (clean prompt forwarded unchanged) |
| R11, R12 | oap-dev, hub | PASS | T1 and T2 (extra, same suite) |
| R14 | oap-dev | PASS | F1 with `GUARDRAILS_FAULT_INJECTION=1`: 503 "failed to process LLM request", Bifrost count unchanged; afterwards `llm-standard-guard` holds id `...q8wayiu8`, version 1, FailClosed |
| R26 | hub, oap-dev | PASS | `regress/R26-R29.txt`: all three `llm-<profile>-guard` policies on each cluster hold a real id and version 1, scope `[Messages, ToolOutput]`; all 87 hub Argo applications Synced and Healthy; `agent-gateway-*`, `crossplane-agentcore-*`, `otel-collector-*`, `bifrost-*` Synced and Healthy |
| R29 | hub, oap-dev | PASS | 3 Guardrails and 3 GuardrailVersions per cluster, Synced and Ready |
| D-6 sanity | oap-dev | PASS | `D-6/sanity.txt`. No Git change. A normal Argo sync of `agent-gateway-oap-dev` (20:05:25Z, Succeeded 20:05:40Z, Synced and Healthy). `llm-standard-guard` before and after: id `...wayiu8`, version 1, FailClosed, scope `[Messages, ToolOutput]` (resourceVersion moved from 6212941 to 6218803, the sync's server-side apply). Binder Job `guardrail-binder`: "all guardrail profiles bound". A guarded call after the sync: clean 200, bad token 401, injection 403. A second real Git sync (hub, `56ad9dcf` at 18:17Z) also left the three hub policies with their ids and version 1 |
| R13 | | NOT RUN | By instruction (skip ExtMCP stub) |
| R16, R17 | | NOT RUN | Gated quota throttle test |

Hub run of the code rows (`regress/g-hub.txt`): 17 passed, 5 skipped. The skips are A3, A4a and A4b, which need `GUARDRAILS_REQUIRED_NS` and `GUARDRAILS_REQUIRED_MIN` (the hub has no required namespace configured), G11 (needs `GUARDRAILS_PRESERVE_TOKEN_CHECK`) and F1 (fault injection, not run on the hub).

oap-dev code rows (`regress/g-ks.txt`): 20 passed, 2 skipped (G11, F1; F1 then run alone, passed).

## 2a. How the public endpoint was opened
The account's VPC Block Public Access stayed in `block-ingress` mode. Two subnet-level exclusions (`allow-bidirectional`) for the two hub ALB subnets were created at 16:42Z, tagged `purpose=oap-guardrails-test-alb` and `remove-at=cleanup`. Both were still `create-complete` at the end of the pass. They are listed with their removal commands in `RUNBOOK.md` section 13.1. Removing them returns the ALB to unreachable, and R23 to R25 user-token rows need them back.

## 3. Bugs and fixes

No bug in our code was found, so there is no feature-branch fix. Test-only commit on the test branch: `56ad9dcf` (dev grants on the control-plane overlay so the hub suites can run). Do not merge it. It joins the earlier install-only and test-only commits that must be dropped before merge.

## 4. Remaining blocked rows

None blocked by the network. R13, R16 and R17 stay NOT RUN by instruction. R28 stays "differs from design, accepted" (unchanged, not rerun).

## 5. Bedrock use (CloudWatch `AWS/Bedrock/Guardrails`, 17:41Z to 20:10Z)

24 ApplyGuardrail calls and 48 text units, 9 interventions (the injection tests), 0 throttles, 0 client errors, 0 server errors, guard latency average 404 ms, maximum 664 ms (`evidence/pass3/bedrock-usage-cloudwatch.txt`). About 15 model calls went through the gateway (24 guard calls minus 9 blocked), plus the agent turns of the delegation suites on the hub and on oap-dev, which are not counted in the guard metric.

## 6. Cleanup (20:07Z to 20:10Z)

- Deleted on both clusters: namespaces `gr-pass3`, `gr-test` (oap-dev also `gr-required`), OAM applications `delegation-matrix`, `mcp-time-server`, `my-assistant`, `agent-with-agentcore-memory-app`. Hub namespace `agents` deleted.
- oap-dev: `agent-with-agentcore-memory-app` and the AgentCore Memory `agents.agentcore-short-memory.f0cc7b5f` are still deleting. Crossplane reports "Cannot delete memory ... transitional state UPDATING" and retries (same behavior as Phase 0). Namespace `agents` on oap-dev stays until that ends. The older `agent-core-memory-px2gn-...` object on oap-dev (Synced False, stub placeholder) existed before this pass and was not touched.
- Hub: the AgentCore Memory object created by the example was removed with its application; the older `agent-core-memory-r5fkv-...` stays (not mine).
- Hub Argo CD: 87 applications, all Synced and Healthy.
- Temporary files outside the repo: `/tmp/gr3/` (scripts and raw suite output with tokens; not committed).
## 7. Final state check (2026-12-14 21:41Z)
- oap-dev: the AgentCore Memory `agents.agentcore-short-memory.f0cc7b5f` finished deleting. The `agents` namespace was empty (created 18:41Z by this pass) and was deleted at 21:41Z. Only the older stub memory object `agent-core-memory-px2gn-...` remains (not mine).
- Hub and oap-dev: no `gr-*`, `hc-*` or test namespaces. `agentgateway`, `agentgateway-proxy`, `bifrost` and `agent-evaluation-reconciler` are 1/1 on both. Hub Argo CD has 89 applications; the two `karpenter-*` apps showed OutOfSync/Healthy in one listing, and `karpenter-hub` was Synced on a second read (transient).
- Block Public Access: mode `block-ingress`; `vpcbpa-exclude-0010ddfc9380314b5` and `vpcbpa-exclude-05354b687f86541b5` both `create-complete`. Not removed; removal commands are in `RUNBOOK.md` section 13.1.
- Later steps, same branch: merge of `origin/main` 47e5ccfe (`MERGE-RESULT.md`), docs commits (feature head `87de69ba`), and the agent evaluation and harness check (`HARNESS-CHECK.md`, commit `ba674ea4`, verdict APPROVED, two test-only enable commits `6e313d73` and `8b638945`).
