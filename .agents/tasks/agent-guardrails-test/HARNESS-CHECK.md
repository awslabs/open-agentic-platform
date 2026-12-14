# Agent evaluation and agent harness check (step 5)

Run 2026-12-14, 21:16Z to 21:38Z. Account `****2816`, region `us-west-2`, `AWS_PROFILE` unset. Contexts `hub` and `oap-dev`. Test branch `test/agent-guardrails-phase1-live`. The ready verdict (`ready-verdict.json`) was APPROVED, so the check ran. Nothing on oap-prod was touched, and no network control was changed.

## Result

| Check | Result |
|---|---|
| agent-evaluation reconciler healthy, hub | PASS. Pod 1/1 Running, image `<acct ****2816>.dkr.ecr.us-west-2.amazonaws.com/agent-evaluation:0.2.4` (the pushed index also tagged 0.3.1), chart 0.2.2, `HARNESS_ENABLED=true`, verdict endpoint listening on 8081, no restarts |
| agent-evaluation reconciler healthy, oap-dev | PASS. Same image and chart, role `spoke`, `/readyz` ready. One startup ERROR at 21:18:52 ("evaluator catalog came back empty", the hub had not published yet). None since, 0 error lines in the last 5 minutes. `oap_agent_eval_errors_total{loop="harness"}` was 10 at 21:30 while the judge key was still being minted. It is a startup count. |
| Judge key minted | PASS on both. `agent-evaluation-harness-judge-key` holds `BIFROST_VIRTUAL_KEY` (name only, value not read). `bifrost-vk-minter` PostSync Job Complete and the 15-minute CronJob created on both clusters. `oap_agent_harness_judge_key_present{cluster="oap-dev"} 1` |
| Report-mode run (oap-dev) | PASS. Rollout `hc-report`, revision 2 `6cd97dbf47`, AnalysisRun `hc-report-6cd97dbf47-2-post` Successful, `dryRunSummary {"count":1,"successful":1}`. Job `oap-harness-291877e6728f` Complete in 18 s. 4/4 cases passed, 0 errors, ratio 1.0, threshold 0.8, `thresholdMet` true, trigger `new-revision`, `judgeKeyPresent` true. Event: "4/4 passed on example-smoke-v1 (0 errors), report mode: promotion not affected" |
| Gate-mode run (oap-dev) | PASS. Rollout `hc-gate`, revision 2 `65d7c88f97`, AnalysisRun `hc-gate-65d7c88f97-2-pre` Successful (measurements: pending, pending, "4/4 cases passed"). Job `oap-harness-4974ce2f2ff5`, 4/4 passed, ratio 1.0. Rollout Healthy, stable became `65d7c88f97`. Event: "4/4 passed on example-smoke-v1 (0 errors), gate mode". A failing gate was not run. |
| Verdict endpoint | PASS. The Argo Rollouts analysis polled it through `agent-evaluation-harness-api:8081` (the AnalysisRun measurements above are its answers). I did not call it by hand. |
| `oap_agent_harness_*` metrics | PASS. Both agents: cases 4, passed 4, failed 0, case_errors 0, pass_ratio 1, threshold 0.8, threshold_met 1, last_run_timestamp, info with judge model `us.amazon.nova-pro-v1:0`. `oap_agent_harness_runs_total{result="completed"} 2` |
| AMG dashboard | PASS. Workspace `peeks-observability` (Grafana 12.4) holds dashboard "Agent Evaluation" (folder Agent Platform) with the "Harness pass ratio" panel on `oap_agent_harness_pass_ratio`. Querying the Prometheus datasource through AMG returned both runs: hc-report 1 and hc-gate 1 (also `threshold_met` 1 for both). I read it through the API, not a browser screenshot. The Grafana operator reports "NO MATCHING INSTANCES" for every dashboard on the hub, as it did before this check, and the dashboard is present in AMG anyway. |
| Online evaluation tags harness traffic | PASS for tagging. Langfuse traces for both agents carry the tags `source:harness`, `agent:oap-dev/default/<agent>` and `<agent>`, and session id `oap-harness-<run hash>-<case id>`. Not exercised: the evaluation rules' exclusion filters. The project has 0 evaluation rules because neither test agent has an `evaluation` block, so no trace was scored or skipped by a rule. |
| Guardrails and harness coexist | PASS. Both agents had `guardrails: {enabled: true, profile: standard}`. Their model calls went through the guardrail route: `LLM_GATEWAY_URL=.../llm/standard/v1`, and the agentgateway proxy log shows 8 `route=agentgateway-system/llm-standard` calls between 21:33:06 and 21:33:21Z. The runner does not use the gateway. It calls `<agent>-preview:8083` directly, admitted by the ingress rule in `<agent>-gateway-only` for pods labelled `harness.oap.io/run=true` in `agent-evaluation`. Each agent answered the runner (HTTP 200) and the guarded model call behind it succeeded. A blocked prompt through the harness was not tried. |

## What changed (test branch only, signed off, fast-forward pushes)

- `6e313d73` `gitops/overlays/environments/control-plane/enabled-addons.yaml` and `.../dev/enabled-addons.yaml`: `agent_evaluation: true`, `agent_harness: true`.
- `8b638945` new `gitops/overlays/clusters/hub/bifrost/values.yaml` and `gitops/overlays/clusters/oap-dev/bifrost/values.yaml`: `judgeKey.enabled: true`.
- This report.

Argo did not pick up the new commits until the Applications got a hard refresh (annotation `argocd.argoproj.io/refresh=hard` on fleet-secret, cluster-addons, agent-platform-addons, and bifrost and agent-evaluation for both clusters). Then the cluster Secrets got `enable_agent_evaluation` and `enable_agent_harness` labels and `agent-evaluation-hub` and `agent-evaluation-oap-dev` went Synced and Healthy. All hub Applications are Synced and Healthy at the end.

## Test agents

Two OAM Applications in `default` on oap-dev, `hc-report` (mode report) and `hc-gate` (mode gate), both dataset `example-smoke-v1` (4 cases), threshold 0.8, guardrails standard, `registerWithGateway: false`. Revision 1 applied at 21:31:00Z (the first revision gets no run), revision 2 (`(rev2)` added to the system message) at 21:32:27Z. Manifests were in `/tmp/hc/`, not committed. Deleted afterwards: Applications, Rollouts, pods, ConfigMaps and the harness Jobs and results are gone.

Bedrock use: 2 agents x (4 cases + 4 judge calls) plus a few startup calls, about 16 model calls in total.

## AMG access

I created a viewer service account with a 15-minute token to read the dashboard and query the datasource, then deleted both. The token was kept in a local file with mode 600 and removed. Nothing about it is in this report.

## What I left on, and why

I left `agent_evaluation` and `agent_harness` on for the hub and dev, and the bifrost judge key minter on. The cost is two small reconciler pods, a 15-minute minter CronJob, and a judge key with a 20 USD per month budget that nothing uses without a harness agent. The reconciler's harness loop starts no Job without a harness agent. To switch them off, revert `6e313d73` and `8b638945` on this test branch. The harness guide says the Bifrost judge key is not a Kubernetes object and must be deleted by hand after switching off. I did not revert, so there is nothing to delete yet.

## Notes for the merge

- The registry pins image tag `0.2.4` and the guide says the harness needs 0.3.0 or later. The pushed index behind `0.2.4` is the 0.3.1 build, so the harness loop is present here. A merge that keeps the `0.2.4` tag in the registry only works where the image behind the tag is the 0.3.x build.
- The harness runner egress policy (`harness.egress.enabled`) is off by default and was not turned on here. It was tested in earlier passes (LIVE-PASS11 and 12).
- The oap-dev reconciler reaches Langfuse on the hub's public host. It worked here (the oap-dev loops finished without errors after startup).
