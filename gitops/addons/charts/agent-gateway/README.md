# agent-gateway

Helm chart for the agentgateway platform resources: the Gateway, backends, the Keycloak JWT
auth policy, MCP access and, when enabled, agent guardrails on the model call.

## MCP routes

Each `mcp-server` component gets its own route at `/mcp/<server-name>`. That is the supported
entry point.

The chart also has a static, multiplexed MCP backend (`mcpBackend.targets`) served on
`/mcp`, `/sse`, `/.well-known/oauth-protected-resource/mcp`,
`/.well-known/oauth-authorization-server/mcp` and the Keycloak certs path. It is empty
by default, so `backend.yaml`, `httproute.yaml` and `mcp-policy.yaml` render nothing and
the gateway does not route those paths: `/mcp` and `/sse` return 404, with or without a
token, because the Gateway JWT policy runs after route selection. The
primary Ingress still forwards `/sse` and OAuth discovery to the gateway. Set
`mcpBackend.targets` only for MCP servers you deploy yourself: a target whose Service
does not exist makes every `/mcp` request fail with HTTP 500.

## Agent guardrails

Off by default. The registry sets `guardrails.enabled` from the `enable_agent_guardrails`,
`enable_agent_gateway` and `enable_agent_core` cluster labels (`agent_guardrails`,
`agent_gateway` and `agent_core` in `enabled-addons.yaml`), as a string compared as text. With
it on, the chart renders:

| Template | Renders |
|---|---|
| `llm-backend.yaml` | the `llm` AI backend, a `custom` provider aimed at Bifrost by host and port |
| `guardrail-routes.yaml` | one `HTTPRoute` per profile on the Gateway's in-cluster hostname, and an access policy per route (`observe` needs a grant in `guardrailAccess`) |
| `guardrail-policy.yaml` | one `AgentgatewayPolicy` per profile with the `promptGuard` item, `failureMode: FailClosed` and an explicit `scope` |
| `guardrail-binder.yaml` | the PostSync Job and repair CronJob that write the whole guard item, with the real guardrail ID and version, into each policy |
| `guardrail-iam.yaml` | the Pod Identity role and association for the proxy ServiceAccount (`bedrock:ApplyGuardrail` on cluster-tagged guardrails and the cross-Region profile) |
| `guardrail-metrics-attributes.yaml` | the policy that adds the `agent` label to `agentgateway_requests_total` |
| `guardrail-prometheusrule.yaml` | the `oap_agent_guardrail_*` recording rules and the three alerts, as a `PrometheusRule` (needs the prometheus-operator CRD) |
| `guardrail-amp-rules.yaml` | the same rules as a `RuleGroupNamespace` for Amazon Managed Prometheus (needs `guardrails.amp.rules.enabled` and the `amp.aws.upbound.io` CRD; on for the control-plane cluster only) |
| `guardrail-dashboard.yaml` | the Agent Guardrails `GrafanaDashboard` (needs the grafana-operator CRD) |

Things to know:

- The policies start with the identifier `pending`, which refuses every request until the binder
  has run. Argo CD ignores `/spec/backend/ai/promptGuard/request` of the guard policies as a
  whole, so the binder owns that list. A change to a profile's `action`, `failureMode` or `scope`
  in these values is applied by the binder within one sync, and `argocd app diff` does not show
  it. Read the live policy and the `guardrail-binder` Job log.
- `guardrails.profiles` and `guardrails.order` must match the same keys in `crossplane-agentcore`.
  A test fails if they differ. So must `guardrails.tier` and `guardrails.crossRegion`.
- `credentialPassthrough` is on, so the agent's token reaches Bifrost on `/llm`. Bifrost ignores
  it while `is_vk_mandatory` is false. Revisit in Phase 2.
- The proxy pods are scraped once, through their own `prometheus.io` annotations. The metrics
  Service carries none. Adding them double-counts every series.

Operator steps, profiles and troubleshooting: [`docs/agent-guardrails/GUIDE.md`](../../../../docs/agent-guardrails/GUIDE.md).
Design and live results: [`docs/architecture/agent-guardrails.md`](../../../../docs/architecture/agent-guardrails.md).
