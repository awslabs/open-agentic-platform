# crossplane-agentcore

Helm chart for the Crossplane providers, compositions and claims for Amazon Bedrock AgentCore
resources and, when enabled, the Amazon Bedrock Guardrails that back agent guardrails.

## Agent guardrails

Off by default. The registry sets `guardrails.enabled` from the same labels as `agent-gateway`
and `oam-agent-components`. With it on, the chart renders:

- `provider-aws-bedrock` pinned at v2.9.0 (the first release with `GuardrailVersion`), its
  ServiceAccount, `DeploymentRuntimeConfig`, Pod Identity role and association. The `Guardrail`
  and `GuardrailVersion` objects use the shared `default` ProviderConfig of the provider family.
- A `Guardrail` and a `GuardrailVersion` per profile in `guardrails.profiles`, tagged with the
  cluster and on the `guardrails.tier` tier (Standard by default).

The provider role's reads (`GetGuardrail`, `ListGuardrails`, `ListTagsForResource`) sit in one
statement on `guardrail/*` with no tag condition, because the first `GetGuardrail` targets a
guardrail that does not exist yet and AWS answers AccessDenied for it under a tag condition.
Every write keeps the cluster tag condition.

Things to know:

- A `GuardrailVersion` is an immutable snapshot. Raise `guardrails.catalogRevision` in the same
  change as any edit to a profile, so Crossplane cuts a new version and the binder in
  `agent-gateway` moves the policy to it.
- A Standard-tier guardrail needs a cross-Region guardrail profile as an ARN. Leave
  `guardrails.crossRegion.profileId` empty to derive `us.guardrail.v1:0` in the four US Regions.
  Elsewhere, set it or use `tier: CLASSIC`, or the render fails.
- `guardrails.profiles` and `guardrails.order` must match `agent-gateway`. A test fails if they
  differ.

Operator steps and troubleshooting (Guardrail not Ready, `Invalid ARN Value`): [`docs/agent-guardrails/GUIDE.md`](../../../../docs/agent-guardrails/GUIDE.md).
