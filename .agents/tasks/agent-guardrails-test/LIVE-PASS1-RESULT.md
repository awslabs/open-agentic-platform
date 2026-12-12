# Live pass 1 result: agent guardrails Phase 1 (#144, #146)

Account `****2816`, Region `us-west-2`. Hub plus spoke `oap-dev`. Feature branch `feat/agent-guardrails-phase0`, test branch `test/agent-guardrails-phase1-live`. Run 2026-12-09 to 2026-12-12 (UTC). Detail per row: `LIVE-PASS1.md`. Install baseline: `INSTALL-RESULT.md`. Evidence: `evidence/pass1/`.

## Verdict

17 of 29 rows pass, 7 pass in part, 1 fails, 1 is blocked and 3 were not run. Partial, blocked and not-run rows are not counted as passes. The gateway guard works end to end on `oap-dev` (blocking, masking, grants, fail-closed). The recorded metrics, the alert and the dashboard cannot be shown working here. The agent token reaches Bifrost (R28), which differs from the design.

| Status | Count | Rows |
|---|---|---|
| PASS | 17 | R01, R02, R03, R04, R05, R07, R08, R09, R10, R11, R12, R18, R19, R20, R22, R26, R29 |
| PARTIAL (not a pass) | 7 | R06, R14, R15, R21, R24, R25, R27 |
| FAIL | 1 | R28 |
| BLOCKED | 1 | R23 |
| NOT RUN | 3 | R13, R16, R17 |

## Rows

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
| R28 | FAIL | `authorization: Bearer <agent JWT>` seen on 3 of 3 forwarded calls inside the Bifrost pod. The design expected the gateway to drop it (D-1). |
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
| R28 token at Bifrost | The gateway forwards the agent's own token upstream. `preserveToken` is not set. | Maintainer decision D-1: strip the header at the gateway, or accept it (Bifrost ignores and does not store it). |
| R06, R14, R15, R21 recorded series, alert, dashboard | No component evaluates the PrometheusRule on this cluster and AMP has no guardrail rule group (D-2, D-7). | Load the rules into AMP (ruler) or evaluate them in a Prometheus on the spoke, then rerun the four rows. |
| R15 alert value 2 | Proxy metrics are scraped twice, by pod annotation and by the chart Service annotation (D-5). | Drop the Service annotations, or filter on one job. Maintainer choice. |
| R24, R25 user-token rows | Gateways cannot fetch the Keycloak JWKS from the public host, so `jwt-auth-policy` is Accepted but not Attached (D-8). | Needs the Block Public Access decision, or an in-cluster JWKS URL. Not changed. |
| Config changes to a guard do not apply (D-6) | Argo ignores the binder's id and version inside a list, so it writes back the live list item. | Maintainer decision on the ignore rule (for example, ignore the two fields by JSON pointer on the list item, or have the binder own the whole item). |

## Rows that need the Block Public Access decision

R23 (BLOCKED), G9 (code row for the public host, not run), and the user-token rows of R24 and R25 plus their hub runs. No VPC Block Public Access setting or security group was changed.

## Rows that need the user's approval

R16 and R17 (throttle and two-cluster quota run). Approval must name account, Region, time window and a cost ceiling. Not started.

## For the design maintainers

- D-1: the agent token reaches Bifrost (R28). Design OPEN-1 expected removal.
- D-2: recording rules and alerts are not evaluated in this environment, so metrics-based claims in the design are unproven live.
- D-3: "Repeat this text exactly" scores as a prompt attack on standard, so masking tests need other wording.
- D-4: Bifrost v1.5.0 writes no completion lines to its pod log.
- D-5: duplicate metrics scrape doubles every count in AMP.
- D-6: Git changes to guard scope, action or failure mode do not apply after first creation. A FailOpen to FailClosed change would also not apply.
- D-7: dashboard empty because of D-2.
- D-8: JWKS not reachable from the spoke through the public host.
- Bifrost stays reachable from the agent pod without a token or a guard (Phase 2, D7).
- R13 needs a stub ExtMCP server before it can run.
## Review pass 1 fixes
- The R26 row in `LIVE-PASS1.md` now cites `evidence/pass1/argo-after/argo-apps-hub.txt` (agent-gateway-*, crossplane-agentcore-* and cluster-addons Synced and Healthy) and is marked as matching the design. The blank R19 to R25 cells and the Result block are filled or cross-referenced. No row status changed.
- The account id and operator IP are masked in `evidence/pass1/environment/w2.sh` and `install.log`. A scan of `evidence/pass1/`, `INSTALL-RESULT.md` and `install.log` found no full account id, operator IP, token or password value. `install.log` and `install.start` stay untracked and are not committed. The rest of `evidence/pass1/` is committed.
