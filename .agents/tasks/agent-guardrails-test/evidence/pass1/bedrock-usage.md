# Bedrock usage, pass 1 (running totals)
Counts are model calls and guard checks made by the live pass. Text units are estimated at 1 per guard check for these short prompts (one unit is up to 1,000 characters per policy type); measured units for R20 come from CloudWatch.

| UTC | Step | Model calls | Guarded calls (ApplyGuardrail) | Text units (est.) |
|---|---|---|---|---|
| 2026-12-11T16:31Z | R00 precondition: observe (granted) and standard, one call each | 2 | 2 | 2 |
| 2026-12-11T16:32Z | R00 precondition: direct to Bifrost, no guard | 1 | 0 | 0 |
| 2026-12-11T16:45Z | R01 to R04 admission (no model call) | 0 | 0 | 0 |
| 2026-12-11T17:01Z | pytest G2 to G8, G10 (G3 blocked, G4 ungranted 403 before the guard, G6 401, G10 404) | 6 | 8 | 10 |
| 2026-12-11T17:03Z | pytest G3 rerun | 1 | 1 | 2 |
| 2026-12-11T17:03Z | G3 root cause: direct ApplyGuardrail, 3 calls, no model call | 0 | 3 | 6 |
| 2026-12-11T17:06Z | manual R05, R09, R10, R28 (standard and strict) | 5 | 9 | 12 |
| 2026-12-11T17:09Z | manual R05 denied topic and R09 name and address on strict | 1 | 2 | 4 |
| 2026-12-11T17:09Z | pytest F1 fault injection (guard call fails, no model call) | 0 | 0 | 0 |
| 2026-12-11T17:10Z | accidental full live run on oap-dev (guardrails and delegation suites, see LIVE-PASS1.md), from the proxy log | 5 | 7 | 7 |
| Total | | 21 | 32 | 43 |
| 2026-12-11T17:33Z | R15 fail-open call on the scratch route (guard errored, no guard check counted as a pass) | 1 | 0 | 0 |
| 2026-12-11T17:34Z | R18 client loops: killed early start 3, graceful delete 45, short grace 59 (one timeout) | 107 | 107 | 107 |
| 2026-12-11T17:35Z | R18 direct to Bifrost from the agent pod (no guard): 3 in the graceful run, 2 in the second | 5 | 0 | 0 |
| 2026-12-11T17:29Z | R11 to R14 (MCP and F1: no model call) | 0 | 0 | 0 |
| Total R11 to R18 | | 113 | 107 | 107 |
| Running total | | 134 | 139 | 150 |
| 2026-12-11T18:20Z | R19 false starts: 4 gateway and 4 direct calls rejected by the model with 400 (`temperature` not accepted) | 8 | 4 | 8 |
| 2026-12-11T18:22Z | R19 smoke, 2 gateway and 2 direct | 4 | 2 | 4 |
| 2026-12-11T18:23Z to 18:25Z | R19 measurement, 50 gateway (standard) and 50 direct to Bifrost | 100 | 50 | 100 |
| 2026-12-11T18:26Z | R20 run A, 10 turns, `[Messages, ToolOutput]` (CloudWatch: 20 content + 20 PII units) | 10 | 10 | 40 (measured) |
| 2026-12-11T19:05Z | R20 run B, 10 turns, `[SystemPrompt, Messages, ToolOutput]` on a scratch route (CloudWatch: 24 + 24 units) | 10 | 10 | 48 (measured) |
| 2026-12-11T19:27Z | R21 new agent identity, one call | 1 | 1 | 2 |
| 2026-12-12T14:49Z to 15:10Z | R24, R25 suites on oap-dev. Agents in `default` have no guardrails block, so their model calls go straight to Bifrost. Not counted per call: the 13 user-token rows fail with 401 before any model call | not counted (unguarded, no Bifrost count taken) | 0 | 0 |
| Total R19 to R25 | | about 133 plus R24/R25 | 77 | about 202 |
| Running total | | about 267 plus R24/R25 | 216 | about 352 |
