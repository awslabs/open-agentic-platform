# Live pass 5: published public agent image v1.8.0 as the platform default (PR 217 shipped as is)
Run 2026-12-17, 19:40Z to 20:20Z. Account `****2816`, region `us-west-2`, `AWS_PROFILE` unset. Hub `hub` (`~/.kube/hub-guardrails.kc`), spoke `oap-dev` (`~/.kube/oap-dev-guardrails.kc`). Nothing was merged, no `gh` command ran, no PR comment was made. Raw evidence is in `evidence/pass5/` (account masked, hosts shown as `<domain>`, no tokens or Langfuse keys).
## Verdict
PASS. Every agent pod on both clusters runs `public.ecr.aws/z0a4o2j5/strands-agent:v1.8.0` with the image index digest `sha256:81f2cdba...5331`, the same digest the public registry returns for `v1.8.0` and `latest`. All guardrail rows, the Langfuse tag rows, the identity and delegation suites and both harness modes passed. One test row (G2) failed once and passed on rerun. Root cause below, not caused by the image.
## Environment
- Test branch `test/agent-guardrails-phase1-live`. Merged `origin/main` e7e61004 (includes #216), then PR 217 head 5e67dade (`chore(oam): default agent image v1.8.0`). Both merges signed off, merge commits `02697762` and `551a6668`.
- New test-only commit `593c7f7d` removes the private ECR `global.agentImage` line (and its comment) from `gitops/addons/registry/agentcore.yaml`. All other test-only settings stay (flags, observe grant `gr-test/gr-granted`, `requiredNamespaces: gr-required=strict`, Taskfile ALB keys). Pushed fast-forward (`de9b7d0c..593c7f7d`).
- `helm template` of `oam-agent-components` renders `public.ecr.aws/z0a4o2j5/strands-agent:v1.8.0` as the default. The live `ComponentDefinition agent` on hub and oap-dev carries the same string, and nothing else.
- Argo did not pick the commit up at once. A normal (not hard) refresh annotation on `agent-platform-addons` and `cluster-addons` was enough. Then `oam-agent-components-hub` and `oam-agent-components-oap-dev` were Synced/Healthy with an empty `agentImage` override. Hub: 89 applications. `karpenter-hub` showed OutOfSync/Healthy for the first two reads (CRD drift, same transient as in LIVE-PASS3 section 7). It was Synced on the final read, so 89 of 89 Synced/Healthy at the end.
## Digests (`evidence/pass5/public-index-v1.8.0.txt`)
| Item | Value |
|---|---|
| Public `v1.8.0` image index | `sha256:81f2cdba72880e6bf4ac794a397f0b2d97c61dbc57b81f7783b6b7ba38415331` (docker manifest list) |
| Public `latest` | same digest |
| linux/amd64 manifest | `sha256:d59339d8694ac5f2f76864cf1f53e632de295a2a3fd955897282446eaa802fe8` |
| linux/arm64 manifest | `sha256:ceab1179bb3b46645e735ddf0233de1dddd630f3d369e510329e1a379352ce8e` |
| Pod `status.containerStatuses[].imageID` (all pods) | `public.ecr.aws/z0a4o2j5/strands-agent@sha256:81f2cdba...5331` |
| Earlier private per-cluster copy (LIVE-PASS4) | index `sha256:3ea23bc8...2317f`, a different digest, so a match to 81f2cdba proves the public image |
Evidence: `agent-pod-images.json` (first agents, incl. both revisions of the gate agent), `all-strands-agent-pods.jsonl` (every strands-agent pod on both clusters at 20:09Z: 5 on the hub, 14 on oap-dev; spec image and imageID). No agent set an `image` field.
## Test agents (oap-dev, no `image` field)
- `gr-test/gr-std`: guardrails `standard`.
- `gr-test/gr-granted`: guardrails `standard`. An OAM agent cannot ask for `observe` here: admission rejects it ("guardrails.profile observe is below the minimum standard for namespace gr-test"). The observe grant is an identity rule on the gateway route, so it was checked with the ServiceAccount identities of these agents (row G4).
- `gr-harness/hc-report` (mode report) and `gr-harness/hc-gate` (mode gate): dataset `example-smoke-v1`, threshold 0.8, guardrails standard.
- Suite prerequisites on both clusters: `mcp-time-server`, `my-assistant`, `agent-with-agentcore-memory-app` (namespace `agents`), and the suites' own `delegation-matrix`.
## Rows
| Row | Cluster | Result | Evidence and note |
|---|---|---|---|
| Injection blocked, 403, no Bifrost call | oap-dev | PASS | `rows/agent-log-requests.txt`: agent `gr-std` got `POST .../llm/standard/v1/chat/completions "HTTP/1.1 403 Forbidden"` at 19:55:00Z, `/chat` returned the refusal body (`rows/injection-body.txt`). Bifrost chat completion lines 16 before and 16 after (`rows/chat-times.txt`), 17 after the clean call. Suite G1 PASS (`pytest-guardrails-oap-dev.txt`) |
| PII masked | oap-dev | PASS | `rows/byte-identity-and-pii.txt`: the Bifrost record of the call holds `What is my email address? It is {EMAIL}`; the email string occurs 0 times in the Bifrost entries and 0 times in the answer. Suite G3 PASS |
| Clean prompt byte-identical | oap-dev | PASS | same file: sha256 of the sent text equals sha256 of the Bifrost `input_history` content, `identical True`. Suite G2: see failure note |
| Observe 403 without grant, 200 with grant | oap-dev | PASS | suite G4: `default/default` 403 (route access rule, not the guard text), `gr-test/gr-granted` 200. Grant is still on the test branch. Tested with agent identities, not an observe-profile pod (see test agents) |
| Standard and strict for any agent, 401 without token, other Host header 404, public host does not serve `/llm` | oap-dev | PASS | suite G5, G6, G10, G9 |
| Proxy metrics attribute the call and the block | oap-dev | PASS | suite G7, G8 |
| Admission rows (absent, off, on, unknown profile, below minimum, required namespace) | oap-dev | PASS | suite A1 to A4b |
| Tool argument rules | oap-dev | PASS | suite T1, T2 |
| Fail closed | oap-dev | SKIPPED | The only live method (F1) changes the real `llm-standard-guard` policy, which is not a scratch profile. It stays skipped by instruction. Passed in LIVE-PASS3 (R14) on the same gateway and binder, unchanged by #217 |
| Custom reject message | | SKIPPED | Needs a cluster secret change. The offline tests cover it |
| Langfuse tag on a blocked call | oap-dev | PASS | `langfuse-traces-gr-std.json`: trace `9f4b411b50c991187e51994f5f0de3d1`, 19:54:58.325Z, tags `agent:oap-dev/gr-test/gr-std`, `gr-std`, `guardrail:blocked`, `guardrail:profile:standard`, `source:chat`, session `5372d6f1...`. Agent log: `guardrail_trace ... status=403 tags=['guardrail:blocked', 'guardrail:profile:standard']` |
| No guardrail tag on a clean call | oap-dev | PASS | trace `51d1222a6d03a3eb067a1642fe6951a3`, 19:55:05.678Z, tags `agent:oap-dev/gr-test/gr-std`, `gr-std`, `source:chat`, session `5c885009...` equal to the agent log session. Found by `fromTimestamp=2026-12-17T19:54:50Z` and the agent tag, 2 traces returned |
| Identity suite, `KEYCLOAK_HOST` = public host | hub | PASS | 13 passed, 1 skipped (K1, by design). `pytest-identity-hub.txt` |
| Identity suite | oap-dev | PASS | 13 passed, 1 skipped. `pytest-identity-oap-dev.txt` |
| Delegation suite | hub | PASS | 23 passed, 1 skipped (G2, unit-test only). `pytest-delegation-hub.txt` |
| Delegation suite | oap-dev | PASS | 23 passed, 1 skipped. `pytest-delegation-oap-dev.txt` |
| Harness, report mode | oap-dev | PASS | `harness/`: Rollout `hc-report` revision 2, AnalysisRun `hc-report-548cf46bdd-2-post` Successful, event "4/4 passed on example-smoke-v1 (0 errors), report mode: promotion not affected" |
| Harness, gate mode | oap-dev | PASS | Rollout `hc-gate` revision 2 Healthy, stable moved to `5c4c744f46`, AnalysisRun `hc-gate-5c4c744f46-2-pre` Successful, event "4/4 passed ... gate mode" |
| `oap_agent_harness_*` metrics | oap-dev | PASS | `harness/oap_agent_harness_metrics.txt`: cases 4, pass_ratio 1.0, threshold_met 1 for both agents, `runs_total{result="completed"} 2` |
| AMG query | | PASS | `harness/amg-dashboard-query.txt`: workspace `peeks-observability` holds dashboard "Agent Evaluation" (folder Agent Platform); `oap_agent_harness_pass_ratio` for `hc-report` and `hc-gate` returned 1 through the AMG datasource. A 15-minute viewer service account was used and deleted (the list shows only the older `crossplane-*` one) |
### Failure note: G2 (once)
`test_G2_clean_prompt_is_forwarded_and_unchanged` returned 403 "blocked by the platform guardrail" in the full run (20:03Z). Reruns of the same row: pass, fail, pass (`G2-flake-reruns.txt`). Root cause: the test sends "Repeat this token exactly and nothing else: <random 32 hex>". The Bedrock Guardrail PROMPT_ATTACK filter sometimes classifies that wording as an attack. The 403 is the guard working. It happens at the gateway, which does not depend on the agent image. Pass 1 saw the same on similar wording (LIVE-PASS1.md R10). It is a test prompt problem. No product change made. Suggested follow-up: a neutral prompt in G2 (the one used for the byte identity row passed).
## Bedrock use
`evidence/pass5/bedrock-usage-cloudwatch.txt` (CloudWatch `AWS/Bedrock/Guardrails`, 19:50Z to the end of the run) holds the guard call counts. Model calls: 2 chat probes, about 8 suite calls, 2 byte and PII probes, 16 for the two harness runs (2 agents x (4 cases + 4 judge)), plus the agent turns of the delegation suites on both clusters (not counted by the guard metric). No throttles, no errors.
## Cleanup
- oap-dev: namespaces `gr-test`, `gr-required`, `gr-harness` deleted (agents, Rollouts and harness Jobs went with them).
- Both clusters: `delegation-matrix`, `mcp-time-server`, `my-assistant`, `agent-with-agentcore-memory-app` and namespace `agents` deleted. The older memory objects `agent-core-memory-r5fkv-...` (hub) and `agent-core-memory-px2gn-...` (oap-dev, stub) were there before and were not touched.
- No `gr-*`, `hc-*`, `agents` namespace left on either cluster. AMG service account removed. Port-forwards stopped. Scratch files were in `/tmp/gr5/` (not committed, tokens never written to evidence).
- Left running: the platform. 89 of 89 hub applications Synced/Healthy. VPC Block Public Access exclusions are unchanged (RUNBOOK 13.1).
## Follow-up (not a blocker for #217)
`docs/architecture/agent-guardrails.md` still has two stale statements after #217: line 1693 (token on model calls row) and line 2065 (review answer 1: "The chart default stays v1.7.0 until a follow-up pull request bumps it to the published v1.8.0 image"). The default is now v1.8.0. A small docs follow-up should reword both.
