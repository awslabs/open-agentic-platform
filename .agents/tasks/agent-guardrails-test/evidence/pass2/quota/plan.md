# Quota check sizing (written before the burst, 2026-12-14T15:40Z)

Account `****2816`, Region `us-west-2`, guardrail tier STANDARD. R16 and R17 (throttle tests) are NOT RUN; this replaces them with a low-impact check.

Quotas read from Service Quotas (`service-quotas.txt`):

| Quota | Code | Value | 25 % cap |
|---|---|---|---|
| On-demand ApplyGuardrail requests per second | L-9072D6F0 | 100 | 25 req/s |
| ApplyGuardrail Content filter text units per second (Standard tier) | L-6B3D3DE4 | 200 | 50 TU/s |
| ApplyGuardrail Denied topic text units per second (Standard tier) | L-5755FAB6 | 200 | 50 TU/s |
| ApplyGuardrail Sensitive information text units per second | L-CFCAAB0E | 500 | 125 TU/s |
| ApplyGuardrail Word filter text units per second | L-9F4DB459 | 500 | 125 TU/s |

Lowest text-unit quota that applies: 200 TU/s, so the cap is 50 TU/s combined.

Cost per guarded call, measured in CloudWatch (`cloudwatch-24h-before.txt`): 1 ApplyGuardrail request (request side, shipped scope `[Messages, ToolOutput]`), 2 text units for a short prompt.

Load: one sequential client per cluster (hub and `oap-dev`) on `/llm/standard/v1`, same start time, 30 seconds, no parallelism, short prompt, `max_tokens` 8. A call takes about 1.2 s, so each client makes at most 1 call per second (the script also enforces a 1 s minimum between call starts).

Upper bound combined: 2 req/s = 2 % of 100 req/s; 4 TU/s = 2 % of 200 TU/s. Expected total: at most 60 calls, 60 ApplyGuardrail requests, 120 text units, 60 small model calls.

Stop rule: the client stops at the first HTTP 429, any 503, or any response body that mentions throttling.
