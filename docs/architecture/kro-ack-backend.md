# A kro/ACK backend for OAP's AWS resources, next to Crossplane

Status: proposal, not implemented. Nothing in this document changes a chart yet.

Related issues:
[awslabs/open-agentic-platform#67](https://github.com/awslabs/open-agentic-platform/issues/67)
(migrate Crossplane flows to the kro/ACK managed capability) and
[aws-samples/appmod-blueprints#1393](https://github.com/aws-samples/appmod-blueprints/issues/1393)
(do not install Crossplane on kro-ack clusters once no addon needs it). A companion design
on the appmod-blueprints side covers the KubeVela traits, the cluster providers and the
Crossplane install itself; its link will be added here once it is published.

Labels used below: **measured** means read in the code, in an upstream CRD or on a running
cluster; **inferred** means deduced from those; **to verify** means it must be checked
before the code is written.

## 1. Summary

- OAP charts write their AWS resources as Crossplane managed resources: IAM roles and Pod
  Identity associations (`iam.aws.upbound.io`, `eks.aws.upbound.io`), AgentCore Browser,
  Code Interpreter and Memory (`bedrockagentcore.aws.upbound.io`, through the
  `crossplane-agentcore` chart), and Bedrock Guardrails (`provider-aws-bedrock`).
- This design adds a second backend, **kro + ACK**, selected per cluster. It is an
  addition, not a removal: **Crossplane stays supported and stays the default on the
  kind-crossplane provider**, with every feature it has today and a render identical to
  `main`.
- The backend is a single value, `global.awsBackend: ack | crossplane`, computed in the
  OAP registry from the cluster secret's `provider` label.
- On `ack`, identities become ACK `iam` Role and `eks` PodIdentityAssociation objects, and
  the three AgentCore claims become a kro ResourceGraphDefinition (RGD) that keeps their
  current `kind` and `spec.parameters`, backed by ACK `bedrockagentcorecontrol`.
- Bedrock Guardrails have no ACK kind today. The recommendation is an idempotent Job that
  calls the Bedrock API on `ack` clusters, with Crossplane unchanged on kind-crossplane.
- Existing AWS resources are adopted, not recreated: Crossplane objects first move to
  `Observe` with `deletionPolicy: Orphan`, then ACK adopts them.
- Work is split into three OAP PRs (OAP-1 identities, OAP-2 OAM component definitions,
  OAP-3 AgentCore RGD and Guardrails).

## 2. Motivation

### 2.1 kro-ack clusters already run ACK

The appmod-blueprints `kind-kro-ack` cluster provider creates EKS clusters with the managed
**kro** and **ACK** capabilities, and writes `provider: kro-ack` on the cluster secret
(measured). Spokes created by kro inherit that label. On those clusters the managed ACK
capability already exposes everything this design needs, with nothing to turn on
(measured on a test hub and spoke, ACK capability version `46.235.0-eks-1`):

| ACK group | Kinds used here |
|---|---|
| `iam.services.k8s.aws` | Role, Policy |
| `eks.services.k8s.aws` | PodIdentityAssociation |
| `bedrockagentcorecontrol.services.k8s.aws` | Browser, CodeInterpreter, Memory (15 kinds in total) |
| `prometheusservice.services.k8s.aws` | RuleGroupsNamespace |

The capability has no per-service switch: it installs every controller it supports.

OAP already has an all-ACK precedent: `agent-sandbox-lambda` and `dark-factory` write ACK
`iam` Role and `eks` PodIdentityAssociation objects
(`gitops/addons/charts/agent-sandbox-lambda/templates/shim/00-controller-pod-identity.yaml`,
`gitops/addons/charts/dark-factory/templates/10-rbac.yaml`), and `agent-sandbox-lambda`
ships a `kro.run` RGD (`gitops/addons/charts/agent-sandbox-lambda/values.yaml`).

### 2.2 Crossplane memory on spokes

On a kro-ack spoke, Crossplane is installed only because OAP and a few appmod traits write
upbound objects there. Its cost (rounded, measured on test installs):

| Where | Crossplane footprint |
|---|---|
| kro-ack spoke, current minimal provider set | about 0.6 vCPU and 2.5 GiB of declared requests; about 2.7 to 2.9 GiB of recommended memory |
| kro-ack spoke, previous provider set | about 16 pods and about 2.7 GiB of recommended memory |
| kro-ack hub, `provider-aws-bedrockagentcore` alone | about 0.1 vCPU and 320 MiB of declared requests; about 750 MiB recommended |

On a spoke this is roughly half of the recommended memory of the whole cluster (inferred
by subtraction). ACK objects are reconciled by the EKS-managed control plane, so the same
number of objects costs no pod on the cluster.

Two further, unquantified gains on `ack` clusters (measured in
`gitops/addons/charts/crossplane-agentcore/values.yaml`): no version skew between the
appmod upbound provider family and OAP's newer members (`skipDependencyResolution: true`),
and no more OOMKills of the bedrockagentcore provider, which the values file documents.

### 2.3 Non-goals

- Removing Crossplane from OAP or from kind-crossplane.
- Removing Crossplane from a kro-ack **hub**. The hub still runs other Crossplane users
  outside OAP; that is a larger change tracked on the appmod side.
- Changing the OAM component API that teams write (`agentcore-browser`,
  `agentcore-code-interpreter`, `agentcore-memory`, `eks-read-access`).

## 3. Backend selection: `global.awsBackend`

### 3.1 Rule

- `crossplane` when the cluster secret has `provider: kind-crossplane`, **or has no
  `provider` label at all**.
- `ack` for every other value (`kro-ack` today; `terraform` and `byoc` once those
  providers write the label and have an ACK capability, see 3.3).

The "no label means crossplane" branch is the safety net: today only kind-kro-ack writes a
`provider` label (measured on appmod-blueprints `main`), so every existing non-kro-ack
install keeps rendering exactly as on `main`.

### 3.2 Expression

Computed in the OAP registry, next to the other per-cluster values:

```yaml
# gitops/addons/registry/_defaults.yaml, or each entry's valuesObject
global:
  awsBackend: '{{ $p := index .metadata.labels "provider" | default "" }}{{ if or (eq $p "") (eq $p "kind-crossplane") }}crossplane{{ else }}ack{{ end }}'
```

- `index` rather than a field access, because the ApplicationSets render under
  `missingkey=error` (comment in `gitops/addons/registry/_defaults.yaml`).
- The registry already reads this label:
  `gitops/addons/registry/observability.yaml` derives the otel-collector `podIdentity`
  value from `provider`. Computing `awsBackend` in OAP means appmod does not have to push a
  new annotation, and there is one place to keep consistent.
- The same expression goes into every registry entry that needs it, and a test freezes it
  so the entries cannot disagree, as
  `applications/agent-evaluation/tests/test_guardrails_enablement.py` does for
  `guardrails.enabled`.
- appmod-blueprints computes its own `identityBackend` from the same label today
  (`kro-ack` means `ack`); the companion design aligns it with this rule.

To verify before OAP-1: render the expression offline with Go `text/template` and sprig
for the five label values (`kind-crossplane`, absent, `kro-ack`, `terraform`, `byoc`).

### 3.3 Provider prerequisites (appmod side)

| Provider | `provider` label today | ACK capability | Needed before `ack` applies |
|---|---|---|---|
| kind-kro-ack | `kro-ack` | yes, hub and spokes | nothing |
| kind-crossplane | none | yes on the hub, but Crossplane by decision | write `provider: kind-crossplane` to make the choice explicit; the safety net already gives `crossplane` |
| terraform | none | no (Argo CD capability only) | write the label, and create ACK (and kro) capabilities with their roles and role selectors |
| byoc | none | depends on the user's cluster | write the label, document the prerequisite, and refuse `ack` at install time when the required CRDs are missing |

Spokes composed by Crossplane (appmod `PlatformCluster`) carry no `provider` label and stay
on `crossplane`.

## 4. Charts in scope

Paths are relative to `gitops/addons/charts/` on `main`.

### 4.1 Identities (Role + PodIdentityAssociation)

| Chart | File | Upbound kinds | On `ack` |
|---|---|---|---|
| otel-collector | `otel-collector/templates/pod-identity.yaml` | Role, PodIdentityAssociation | ACK Role + PodIdentityAssociation |
| bifrost | `bifrost/templates/pod-identity.yaml` | Role, PodIdentityAssociation | ACK Role + PodIdentityAssociation |
| langfuse | `langfuse/templates/pod-identity.yaml` | Role, PodIdentityAssociation | ACK Role + PodIdentityAssociation |
| agent-gateway | `agent-gateway/templates/guardrail-iam.yaml` (guardrails on) | Role, PodIdentityAssociation | ACK Role + PodIdentityAssociation |
| oam-agent-components | `oam-agent-components/templates/cw-observability-role.yaml` | Role, PodIdentityAssociation | ACK Role + PodIdentityAssociation |
| oam-agent-components | `oam-agent-components/templates/decentralized-observability-identity.yaml` (CUE trait output) | PodIdentityAssociation | ACK PodIdentityAssociation |
| oam-agent-components | `oam-agent-components/templates/eks-read-access.yaml` (CUE component output) | Policy | ACK Policy |
| oam-agent-components | `agentcore-browser.yaml`, `agentcore-code-interpreter.yaml`, `agentcore-memory.yaml` (CUE) | Policy | ACK Policy |
| crossplane-agentcore | `crossplane-agentcore/templates/03-pod-identity.yaml` | Role, PodIdentityAssociation | not rendered: this is the identity of the Crossplane provider itself |
| crossplane-agentcore | `crossplane-agentcore/templates/04-bedrock-provider.yaml` (guardrails on) | Role, PodIdentityAssociation | not rendered; replaced by the Guardrails Job identity (section 6) |

Field mapping (measured on the upstream CRDs):

| Topic | Upbound | ACK |
|---|---|---|
| Region | `spec.forProvider.region` | `services.k8s.aws/region` annotation, or the capability's region |
| Credentials | `providerConfigRef` | none; the role is chosen by an `IAMRoleSelector` per namespace and API group |
| External name | `crossplane.io/external-name` | `spec.name` |
| Role policies | Role + RolePolicyAttachment + RolePolicy | one Role with `policies[]`, `policyRefs[]`, `inlinePolicies{}` |
| PodIdentityAssociation | `clusterName`, `roleArn`/`roleArnRef` | `clusterName`, `namespace`, `serviceAccount` (required), `roleARN`/`roleRef` (same namespace only) |

Where the ACK objects live: the chart identities are rendered **on the hub, in the target
cluster's namespace**, where appmod already routes the `iam` and `eks` API groups to
cluster-management roles. This is the pattern appmod already uses for its own ACK pod
identities. A chart that runs on a spoke therefore needs its identity rendered by a hub
entry (for example a `<chart>-identity` registry entry with a hub destination). The
alternative, ACK objects on the spoke, is rejected: the spoke has no role selectors for
those namespaces, and the capability role alone cannot create these roles.

### 4.2 AgentCore Browser, Code Interpreter and Memory

Today (measured): `crossplane-agentcore/templates/10-xrds.yaml` defines three XRDs in the
`agentplatform.aws.example.com` group, `11-compositions.yaml` composes one upbound object
each, and `20-claims.yaml` renders the chart's default claims (`AgentCoreMemory`,
`AgentCoreBrowser`, `AgentCoreCodeInterpreter`). The provider itself comes from
`01-provider.yaml`. The OAM components render upbound objects directly in CUE.

On `ack`, `crossplane-agentcore` renders, instead of the provider, XRDs and Compositions,
one kro RGD per kind that **keeps the current interface**:

```yaml
apiVersion: kro.run/v1alpha1
kind: ResourceGraphDefinition
metadata:
  name: agentcorememory.kro.run
spec:
  schema:
    apiVersion: v1alpha1
    kind: AgentCoreMemory            # same kind and spec.parameters as the XRD
    spec:
      parameters:
        name: string
        region: string
        description: string | default=""
        eventExpiryDuration: integer | default=30
        tags: 'map[string]string | default={}'
    status:
      id: ${memory.status.id}
      arn: ${memory.status.ackResourceMetadata.arn}
  resources:
    - id: memory
      template:
        apiVersion: bedrockagentcorecontrol.services.k8s.aws/v1alpha1
        kind: Memory
        metadata:
          name: ${schema.metadata.name}
          annotations:
            services.k8s.aws/region: ${schema.spec.parameters.region}
        spec:
          name: ${schema.spec.parameters.name}
          description: ${schema.spec.parameters.description}
          eventExpiryDuration: ${schema.spec.parameters.eventExpiryDuration}
          tags: ${schema.spec.parameters.tags}
```

What stays the same for teams: `kind`, `spec.parameters`, and the `id` and `arn` status
fields. What changes:

- The API group becomes `kro.run`. The managed kro controller only watches that group
  (comment in `agent-sandbox-lambda/values.yaml`). The only producer of these claims found
  in OAP is `20-claims.yaml`, so the change stays inside the chart.
- Instances are namespaced, and must live in a namespace routed to an AgentCore role
  (section 7).
- There is no connection secret. To verify: whether anything reads the claims' secrets.
- `Browser` and `CodeInterpreter` have immutable `name`, `description` and
  `networkConfiguration` in ACK; a change recreates the resource.

The OAM components keep their API. Only their CUE output changes group and kind, and
`agentcore-memory` turns its separate `MemoryStrategy` objects into the
`spec.memoryStrategies[]` list of the ACK `Memory`:

```cue
memoryStrategies: [for s in parameter.strategies {
	if s == "semantic" {semanticMemoryStrategy: {name: s, namespaces: ["/facts/{actorId}/"]}}
	if s == "userPreference" {userPreferenceMemoryStrategy: {name: s, namespaces: ["/preferences/{actorId}/"]}}
	if s == "summary" {summaryMemoryStrategy: {name: s, namespaces: ["/summaries/{actorId}/{sessionId}/"]}}
}]
```

The namespaces above are illustrative; the PR keeps whatever the CUE renders today.

### 4.3 Guardrails and AMP rules

| File | Upbound kind | ACK equivalent |
|---|---|---|
| `crossplane-agentcore/templates/05-guardrails.yaml` | `bedrock` Guardrail, GuardrailVersion | **none** (section 6) |
| `crossplane-agentcore/templates/04-bedrock-provider.yaml` | `provider-aws-bedrock` | not rendered on `ack` |
| `agent-gateway/templates/guardrail-amp-rules.yaml` | `amp` RuleGroupNamespace | `prometheusservice` RuleGroupsNamespace (fields to compare) |
| `agent-gateway/templates/guardrail-binder.yaml`, `agent-gateway/files/bind-guardrails.py` | reads `bedrock.aws.upbound.io` GuardrailVersion through the Kubernetes API | must read the version from the new source on `ack` (section 6) |

### 4.4 Option compared: conditional templates or a kro RGD

| Criterion | Conditional templates per chart | kro RGD with the current interface |
|---|---|---|
| Identities | two flat objects per chart, same AWS name | an extra layer with no benefit |
| AgentCore claims | the claims would disappear | keeps the claim API |
| OAM CUE | CUE already is the abstraction | an extra layer with no benefit |
| Extra controllers | none | none (managed kro) |
| Tests | helm render per backend | helm render plus an RGD dry run |

**Recommendation:** conditional templates for identities and for the OAM CUE; a kro RGD
only for the three AgentCore claims, which are the one public API worth keeping.

## 5. Gaps with no ACK equivalent

Checked against the managed capability and the latest upstream controller releases
(measured):

| Resource | Status | Handling |
|---|---|---|
| Bedrock Guardrail, GuardrailVersion | `bedrock.services.k8s.aws` has only InferenceProfile | section 6 |
| AgentCore OAuth2CredentialProvider, TokenVaultCMK | not among the 15 `bedrockagentcorecontrol` kinds | not rendered by OAP today; documented as Crossplane-only |
| AgentCore MemoryStrategy | no separate kind | `spec.memoryStrategies[]` of Memory; not a gap |

## 6. Guardrails: options

Guardrails are off by default. They turn on only when `enable_agent_guardrails`,
`enable_agent_gateway` and `enable_agent_core` are all `true`
(`gitops/addons/registry/agentcore.yaml`). The chart then installs `provider-aws-bedrock`
and two kinds: Guardrail and an immutable GuardrailVersion per catalog revision. The
agent-gateway binder reads the version through the Kubernetes API.

| Option | What runs permanently on an `ack` cluster | Pros | Cons |
|---|---|---|---|
| A. Reduced Crossplane: keep Crossplane core and `provider-aws-bedrock` only when guardrails are on | Crossplane core, RBAC manager, provider family, bedrock provider: about 1.4 GiB of declared requests (inferred) | no new code | keeps Crossplane on clusters that otherwise do not need it; needs a "bedrock only" Crossplane install mode on the appmod side |
| B. Idempotent Job (or CronJob) that calls `CreateGuardrail`, `UpdateGuardrail` and `CreateGuardrailVersion`, rendered on `ack` only | nothing; one short-lived pod per sync | no Crossplane dependency; the catalog stays in `crossplane-agentcore/values.yaml` | idempotence and drift handling are ours; reconciliation is periodic, not continuous; deletion needs a `PreDelete` hook; the Job must publish the version number (for example a ConfigMap) and the binder must read it |
| C. Wait for a Guardrail kind in the ACK bedrock controller | nothing | the right long-term target | no date; blocks the goal |

**Recommendation: B on `ack` clusters, Crossplane unchanged on kind-crossplane, and C when
ACK ships the kind.** Guardrails are off by default and the objects change rarely, so a
full Crossplane stack for two kinds is out of proportion. If B is rejected, A applies on
`ack` clusters with guardrails on.

The Job gets its own identity (ACK Role and PodIdentityAssociation, same scope as today's
bedrock provider role).

## 7. Permissions on `ack` clusters

Owned by the appmod companion design; listed here because OAP depends on them.

- Chart identities rendered on the hub in the target cluster's namespace use the existing
  `iam` and `eks` role selectors. Nothing new.
- Namespaces of OAM applications need `IAMRoleSelector`s for `iam` and `eks` (and
  `bedrockagentcorecontrol`), matched by a namespace label, on the hub and on spokes. A
  namespace must never be matched twice for the same group.
- AgentCore needs a cluster-management role for `bedrockagentcorecontrol`, scoped to
  Browser, Code Interpreter and Memory resources, created by kro/ACK. The exact IAM action
  names are to verify in the Service Authorization Reference.

## 8. Migration by adoption

AWS resources do not move; only their Kubernetes owner changes. Per chart, one cluster
first:

1. **Observe, then orphan.** On `ack`, the chart renders its upbound objects one last
   time with `managementPolicies: ["Observe"]`, `deletionPolicy: Orphan` and
   `argocd.argoproj.io/sync-options: Prune=false`. Crossplane stops writing, and deleting
   the object will not touch AWS. Check each managed resource shows the new policy.
2. **Adopt with ACK.** The ACK objects carry
   `services.k8s.aws/adoption-policy: adopt-or-create` and the same AWS names. Where the
   identifier is not the name, `services.k8s.aws/adoption-fields` gives it:
   PodIdentityAssociation by `clusterName`, `namespace` and `serviceAccount`; a managed
   Policy by ARN; Browser, Code Interpreter and Memory by the `id` read from the upbound
   object's status before the switch. Without the id, `adopt-or-create` could create a
   duplicate (to verify).
3. **Check.** `ACK.Adopted=True`, `ACK.ResourceSynced=True`, the same AgentCore ids, and no
   `Create*` call for those names in CloudTrail.
4. **Clean up on that cluster.** Delete the orphaned upbound objects, then the provider,
   Compositions and XRDs **on that cluster only**. The charts keep rendering them on
   `crossplane`.

Rollback: set `services.k8s.aws/deletion-policy: retain` on the ACK objects, switch the
cluster back to `crossplane`, and the upbound objects re-attach by external name (or by
id for AgentCore). Crossplane must still be installed, so removing it from a cluster is
the last step and belongs to appmod#1393.

During the overlap, `Observe` (rather than `Orphan` alone) keeps two controllers from
writing the same resource.

## 9. Non-regression contract

1. With `provider: kind-crossplane` **and** with no `provider` label, the helm and CUE
   render of every touched chart is byte-identical to `main`.
2. With `kro-ack`, `terraform` and `byoc`, the render is the ACK render. Only objects from
   the gaps in section 5 may stay upbound, and a test lists exactly which.
3. No file on the Crossplane path is moved or renamed; ACK templates are added next to
   it, under a condition.
4. No feature is removed from kind-crossplane: XRDs, Compositions, claims, the
   bedrockagentcore and bedrock providers, Guardrails, and the upbound identities all keep
   rendering there.

## 10. Tests for both backends

Every PR in section 11:

- renders each touched chart or definition with `provider` = `kind-crossplane`, absent,
  `kro-ack`, `terraform`, `byoc`;
- compares the `kind-crossplane` and absent renders to `main`, byte for byte;
- includes at least one mutation per path that must fail a test (inverted condition,
  upbound object removed, ACK object removed, AWS name changed, `kind-crossplane` sent to
  ACK, `kro-ack` sent to Crossplane), and lists the mutations tried in the PR body;
- states the tested scope per provider in the PR body;
- before merge, is validated live on a kind-kro-ack install **and** a kind-crossplane
  install: every touched Argo CD application `Synced/Healthy`, and an OAM application with
  `agentcore-browser` and `agentcore-memory` that starts and calls the service. terraform
  and byoc are tested by render only until their prerequisites exist.

## 11. PR split (OAP)

| PR | Content | Specific tests |
|---|---|---|
| OAP-1 | `global.awsBackend` in the registry; ACK identities under condition in otel-collector, bifrost, langfuse, agent-gateway (`guardrail-iam`) and oam-agent-components (`cw-observability-role`); upbound objects in `Observe` + `Orphan` on `ack`; hub-side rendering of spoke identities | test that freezes the registry expression across entries; mutations: missing `adoption-policy`, changed AWS name, missing condition |
| OAP-2 | CUE of `agentcore-browser`, `agentcore-code-interpreter`, `agentcore-memory`, `eks-read-access` and `decentralized-observability-identity` on `awsBackend`; `memoryStrategies` as a list | `vela def vet` and a server-side dry run in a throwaway namespace; render of both backends; unknown strategy rejected |
| OAP-3 | AgentCore RGDs in `crossplane-agentcore` on `ack`; bedrockagentcore provider not rendered on `ack`; Guardrails Job and binder change on `ack`; AMP rules on ACK `prometheusservice` | RGD dry run against the managed kro; `guardrails.enabled=false` renders no Job and no role; on `crossplane`, XRDs, Compositions, claims, both providers, Guardrail and GuardrailVersion identical to `main`; README lists the Crossplane-only kinds |

The appmod-blueprints side (KubeVela `aws-service-identity` and `component-policy` traits,
role selectors and the AgentCore cluster-management role, provider labels, and not
installing Crossplane on kro-ack spokes for appmod#1393) is in the companion design. OAP-1
can merge first: with no appmod change, every cluster except kind-kro-ack stays on
`crossplane`.

## 12. Open questions

1. ACK `bedrockagentcorecontrol` v1alpha1 behaviour: adoption by `id`, updates of
   `memoryStrategies`, condition semantics. No ACK AgentCore object has been run yet.
2. Exact `bedrock-agentcore` IAM action names for the cluster-management role.
3. Whether anything reads the AgentCore claims' connection secrets.
4. How the agent-gateway binder should read the guardrail version on `ack` (ConfigMap
   written by the Job, or a status field).
5. Field-by-field comparison of upbound `amp` RuleGroupNamespace and ACK
   `prometheusservice` RuleGroupsNamespace.
6. Renaming the `crossplane-agentcore` chart once it renders both backends (kept as is in
   this design to avoid touching the ApplicationSets).
7. Whether option B (Guardrails Job) is acceptable to maintainers, or option A is
   preferred.
