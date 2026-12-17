# Live pass 6: G2 end to end for PR 218 (ba6f541d)
Run 2026-12-17, 22:51Z to 22:52Z (UTC), oap-dev (`oap-dev` context), region from config, `AWS_PROFILE` unset. Nothing merged, no `gh` command, no PR comment. Evidence in `evidence/pass6-g2/` (account id masked, no tokens).

## Setup
- Test code: detached worktree at PR 218 head `ba6f541d` (`tests/live/test_guardrails.py` G2, `bifrost_input.py`, `test_bifrost_input.py`).
- Agent: `gr-test/gr-std` (OAM agent, guardrails `standard`, no `image` field) in a new namespace `gr-test`. Pod ran `public.ecr.aws/z0a4o2j5/strands-agent:v1.8.0`, 1/1 Running. G2 needs only this agent's ServiceAccount token.
- Env: `SPOKE_KUBECONFIG`, `HUB_KUBECONFIG`, `GUARDRAILS_AGENT=gr-test/gr-std`, `GUARDRAILS_UNGRANTED=default/default`, `GUARDRAILS_OBSERVE_AGENT=gr-test/gr-granted`, `GUARDRAILS_TEST_NS=gr-test`, `GUARDRAILS_REQUIRED_NS=gr-required`, `GUARDRAILS_REQUIRED_MIN=strict`.

## Results
Command: `cd tests/live && uv run pytest -m guardrails -k G2 -rA -v`
| Run | Start | Result | Duration |
|---|---|---|---|
| 1 | 22:51:49Z | PASS | 9.78 s |
| 2 | 22:51:59Z | PASS | 9.42 s |
| 3 | 22:52:09Z | PASS | 10.09 s |
Note: a first launch of run 1 was interrupted by a tool error and kept running briefly in the background. It also passed (9.65 s), and its output is interleaved at the end of `g2-run1.txt`. That makes 4 G2 executions and 4 Bedrock model calls, all passed. The test does not print the marker or the Bifrost record id. A pass means the marker was found in exactly one Bifrost input record and that record held the sent text byte for byte (`check_marker_input`).
Offline: `uv run pytest test_bifrost_input.py -q`: 5 passed in 0.01 s.
Output files: `g2-run1.txt`, `g2-run2.txt`, `g2-run3.txt`, `offline.txt`.

## Cleanup
Namespace `gr-test` deleted (agent, pod, ServiceAccount). No `gr-*` namespace remains on oap-dev. 
