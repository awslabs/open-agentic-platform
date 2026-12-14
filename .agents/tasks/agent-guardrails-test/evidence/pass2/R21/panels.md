# R21 pass 2: "Agent Guardrails" dashboard in AMG, panel by panel

Workspace `peeks-observability` (AMG), datasource `Prometheus` (uid `prometheus`, the AMP workspace). Read 2026-12-14T15:37:42Z to 15:37:49Z with a temporary VIEWER service account (`gr-pass2-r21-viewer`, id 5, token TTL 1800 s, deleted at 15:37:49Z). Each panel query was run through Grafana `/api/ds/query` over the last 3 hours, with the dashboard variables set to All (`.*`). Raw output: `panels-raw.txt`. Script: `../environment/r21.py`.

The dashboard has 13 items: 4 rows and 9 panels. 8 panels hold queries, and every one of them returns data. The ninth panel is text.

| # | Row / panel | Type | Data | What it shows |
|---|---|---|---|---|
| - | Row: Outcomes | row | n/a | |
| 1 | Outcomes by profile | timeseries | yes, 5 series | allowed on standard, gr-failopen-test, gr-scope-test; blocked on standard (the injection call) |
| 2 | Blocked by agent | timeseries | yes, 1 series | `gr-pass2/gr-p2`, the one injection call |
| - | Row: Guard failures | row | n/a | |
| 3 | error_blocked | timeseries | yes, A 1 series, B 1 series | `gr-failclosed-test` (the two R14 fail-closed 503s); B is the cluster total |
| 4 | Findings by action | timeseries | yes, 1 series | action `Reject` |
| - | Row: Latency and configuration | row | n/a | |
| 5 | Request latency p50 and p99 | timeseries | yes, 4 series each for p50 and p99 | standard, gr-failopen-test, gr-failclosed-test, gr-scope-test |
| 6 | Configuration in use | table | yes, 1 row | cluster oap-dev, profile standard, failure_mode FailClosed (only profiles that took traffic have a row, as the rule comment says) |
| - | Row: Freshness | row | n/a | |
| 7 | Seconds since the last guard decision | stat | yes | value from `oap_agent_guardrail_last_success_timestamp_seconds` |
| 8 | Per-agent redacted and reported | text | no query | explains that the proxy has no per-agent finding counter |
| 9 | Guard failures per minute | stat | yes | from `oap_agent_guardrail_errors_total` |

`gr-scope-test` is a scratch route from earlier test traffic, still inside the 3-hour window. It is not a shipped profile. Pass 1 found all panels empty because no rules were evaluated in AMP (D-2, D-7). With the `RuleGroupNamespace` loaded, every query panel has data.
