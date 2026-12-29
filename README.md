# Open Agentic Platform (OAP) on Amazon EKS

**A complete, production-shaped platform for building, running, securing, and observing AI agents on
Amazon EKS — installed with one command.**

<div align="center">

[![License](https://img.shields.io/badge/License-MIT--0-blue.svg)](LICENSE)
[![EKS](https://img.shields.io/badge/Amazon-EKS-FF9900?logo=amazonaws&logoColor=white)](https://aws.amazon.com/eks/)
[![Bedrock](https://img.shields.io/badge/Amazon-Bedrock-FF9900?logo=amazonaws&logoColor=white)](https://aws.amazon.com/bedrock/)
[![Nitro Sandboxes](https://img.shields.io/badge/AWS_Nitro-Sandboxes-FF9900?logo=amazonaws&logoColor=white)](https://docs.aws.amazon.com/eks/latest/userguide/sandboxing.html)
[![Kata](https://img.shields.io/badge/Kata-micro--VM-1e88e5)](https://katacontainers.io/)
[![Lambda MicroVM](https://img.shields.io/badge/AWS_Lambda-MicroVM-FF9900?logo=awslambda&logoColor=white)](https://aws.amazon.com/lambda/)
[![ArgoCD](https://img.shields.io/badge/GitOps-ArgoCD-EF7B4D?logo=argo&logoColor=white)](https://argo-cd.readthedocs.io/)

</div>

OAP turns a set of EKS clusters into an agent platform: a place where a team can onboard a model,
declare an agent as a Kubernetes resource, give it tools (MCP), memory, a browser, and a code
interpreter, wire multiple agents together (A2A), secure every hop with real identity, and watch it
all through end-to-end traces — entirely via GitOps. It ships with two
flagship patterns: a **multi-agent financial-services** system and the **Dark Factory** autonomous
coding pipeline running in hardware-isolated micro-VM sandboxes.

Everything is declarative and GitOps-driven (ArgoCD + Crossplane + KubeVela). You describe intent;
the platform reconciles it across a hub and any number of spoke clusters.

---

## Platform at a glance

Agent workloads sit on a layered stack — **Agent Platform Capabilities (APC)** on top of a
platform-engineering foundation, all on Amazon EKS Auto Mode:

<p align="center">
  <img src="docs/architecture/diagrams/img/oap-layered.svg" alt="OAP layered architecture" width="100%">
</p>

> _Diagrams are editable draw.io sources under [`docs/architecture/diagrams/src/`](docs/architecture/diagrams/src/)
> (open in [draw.io](https://app.diagrams.net) or the VS Code Draw.io extension) with SVGs exported to `img/`._

---

## Why OAP

- **Agents as first-class Kubernetes resources** — `kind: Agent`, `kind: RemoteMCPServer`. Declare,
  version, blue/green, and roll back agents like any other workload.
- **Batteries included** — model gateway, identity, tool gateway, runtime, memory, browser, code
  interpreter, observability, and hardware isolation are pre-wired addons, not homework.
- **Real security posture** — Keycloak OIDC with JWT-enforced client→agent, agent→tool, and
  agent→agent authorization, plus per-workload LLM identity. The "lethal trifecta" is designed out.
- **Runs the hard patterns** — multi-agent orchestration, and an autonomous coding factory where
  untrusted, code-writing agents run inside **Kata micro-VMs** next to your control plane, safely.
- **One-command install, GitOps forever after** — `task install` provisions the hub, spokes, and
  every capability; after that, git is the source of truth.

---

## Quick Start

### Prerequisites

- AWS account with Amazon Bedrock access
- [Task](https://taskfile.dev), `kubectl`, Helm 3.x, AWS CLI, `yq`
- Podman or Docker (for the Kind-based bootstrap)
- IAM Identity Center — **required** (the ArgoCD EKS capability needs an IdC instance; an
  empty `identityCenter` block makes the install fail partway through). Its region may differ
  from `aws.region` — a cross-region IdC is supported (see [Gotchas](#gotchas-for-a-custom-domain--agentic-install)).

### Install — no domain required (fastest path)

No domain, no ACM cert, no Route53 zone. Reach the platform over HTTPS through a free
`*.cloudfront.net` hostname:

```bash
# 1. Configure
cp config.yaml config.local.yaml
# Edit config.local.yaml with your AWS / SSO values (leave domain empty)

# 2. Install everything through CloudFront
cd workshop && task install
```

That's it. `workshop/task install` reserves a CloudFront hostname, installs the platform + spokes +
agentic capabilities exactly like the root `task install` below, then attaches CloudFront to the
platform's load balancer. See [`workshop/README.md`](workshop/README.md) for how it works, prerequisites,
timing, and teardown.

### Install — with your own domain

If you already have a domain with an ACM cert + Route53 zone:

```bash
# 1. Configure
cp config.yaml config.local.yaml
# Edit config.local.yaml with your AWS / domain / SSO values

# 2. Install everything (platform + spokes + agentic capabilities)
task install
```

Either path bootstraps from Kind, provisions an EKS **hub** cluster, deploys the base platform
(ArgoCD, Crossplane, observability), provisions optional **spoke** clusters, then layers on the
agentic capabilities as ArgoCD-managed addons. The Kind bootstrap is destroyed once the hub is
self-managing.

### Gotchas for a custom-domain / agentic install

Five things that are easy to get wrong on a real own-domain install; each is annotated at its key
in [`config.yaml`](config.yaml).

- **`aws.profile` and the AWS account.** On a laptop, your configured profile in `~/.aws/config`
  is used as-is — set a **named** profile whose account equals `aws.accountId`. On an EC2 / Cloud
  Desktop host where IMDS answers, the entrypoint regenerates `AWS_CONFIG_FILE` to a `[default]`
  instance-role config that **shadows** `~/.aws/config`. Use `profile: default` there, which
  resolves to the **host instance role** (often a different account): that config has only
  `[default]`, so a named profile cannot be resolved and the install stops with an error.
  Set `aws.accountId` (12 digits): the default `kind-kro-ack` provider then stops if the identity
  it writes for ACK is in another account, instead of provisioning there. `kind-crossplane` does
  not check the account yet: on EC2 it always uses the instance role for Crossplane. On such a
  host, run on an instance whose role is in `aws.accountId`. Both Taskfiles resolve `aws.profile`
  from config, so you don't export `AWS_PROFILE` by hand.
- **`identityCenter` is required, and may be cross-region.** Empty IdC → ack + kro come up but the
  ArgoCD capability is never created and the install fails later (the root ApplicationSet CRD never
  appears). `identityCenter.region` is where the **IdC instance** lives and may differ from
  `aws.region`. Find yours: `aws sso-admin list-instances --region <idc-region>`.
- **The agent-gateway host is derived and shared per parent zone.** The registry computes
  `agents.<parent-of-domain>` (for a 3+ label domain), covered by a single-label `*.<parent>`
  cert. Every hub under the **same parent zone** derives the **same** `agents.<parent>`, so two
  hubs in one zone collide on that Route53 record. To run more than one hub in one zone, set a
  distinct `agent_gateway_host` annotation on each hub's cluster-secret (e.g. `agents-b.<parent>`);
  there is no `config.local.yaml` key for it yet (tracked in [#168](https://github.com/awslabs/open-agentic-platform/issues/168)).
- **The shared `platform` ALB is internet-facing and open by default.** All hub UIs sit behind one
  internet-facing ALB that accepts any source IP out of the box. To reduce the exposed surface,
  restrict it with the `inboundCidrs` allowlist on the shared `platform` ingress — see the platform
  base's [`docs/platform/alb-ip-allowlist.md`](https://github.com/aws-samples/appmod-blueprints/blob/main/docs/platform/alb-ip-allowlist.md).
  Include the NAT egress IPs of the hub and of the OAP spokes in the list, or in-cluster callers
  (SSO, agent traffic) are locked out
  ([pitfall 1](https://github.com/aws-samples/appmod-blueprints/blob/main/docs/platform/alb-ip-allowlist.md#1-include-the-nat-egress-ips-of-the-hub-and-of-oap-spokes)).
- **Making a spoke agentic in your own fleet repo** is a per-cluster overlay — see
  [Use your own fleet repo](#use-your-own-fleet-repo).

---

## Agent Platform Capabilities (APC)

Each capability is a GitOps addon (`gitops/addons/charts/<name>`), gated per cluster via ArgoCD
ApplicationSets. Status reflects the current reference deployment.

| Capability | Delivered by | Status | What it gives you |
|---|---|---|---|
| **Model as a Service** | `bifrost` (platform) · `litellm` (alternative) | ✅ | LLM gateway to Bedrock with routing, fallbacks, rate limiting, caching, cost tracking. Onboard a model declaratively. |
| **Agent Identities** | `agent-gateway` + Keycloak | ✅ | OIDC identities for agents, users, and MCP clients (`platform` realm). |
| **Agent Gateway** | `agent-gateway`, `gateway-api-crds` | ✅ | A2A + MCP gateway with JWT-auth policies enforced on every call. |
| **Agent Runtime** | `crossplane-agentcore` | ✅ | Crossplane compositions for Amazon Bedrock AgentCore (`agentruntimes` CRD). |
| **Agent Lifecycle** | `oam-agent-components` + KAgent | ✅ | Declarative `Agent` CRDs, KubeVela OAM components, blue/green via ArgoCD. |
| **Agent Observability** | `otel-collector`, `langfuse`, Jaeger, AMP, AMG | ✅ | End-to-end traces (user→agent→tool→agent), LLM traces/cost, metrics + dashboards. |
| **Agent Memory** | `crossplane-agentcore` | ⚠️ CRD ready | `memories.*` CRDs registered; wire an instance for persistent memory. |
| **Agent Browser** | `crossplane-agentcore` | ⚠️ CRD ready | Managed headless browser resource for agents that browse. |
| **Agent Code Interpreter** | `crossplane-agentcore` / sandbox | ⚠️ CRD ready | Sandboxed code execution for agents. |
| **Agent Isolation** | `agent-sandbox` | ✅ (V2) | **AWS Nitro Sandboxes** (default) or **Kata + Cloud Hypervisor micro-VMs** — hardware-isolated, credential-less sandboxes for untrusted agent code, with a `confidential` mode that puts the node operator outside the trust boundary — [design](docs/sandbox-agents/NITRO-DESIGN.md), [attestation example](examples/nitro-sandbox/). |
| **Agent Evaluation** | `agent-evaluation` | ✅ (Phase 1) | Online LLM-as-a-judge on agent traces, turned on from the agent's OAM `evaluation` block; pass ratios in Grafana — [design](docs/architecture/agent-evaluation.md), [example](platform/oam/examples/example-agent-evaluation.yaml). Phase 3: a per-revision harness that scores each new revision on a fixed dataset through an Argo Rollouts analysis. `mode: report` records the score and changes no rollout; `mode: gate` aborts a revision below its threshold — [design](docs/architecture/agent-harness.md), [report example](platform/oam/examples/example-agent-harness.yaml), [gate example](platform/oam/examples/example-agent-harness-gate.yaml). The harness is off by default; `agent_harness: true` next to `agent_evaluation: true` in `enabled-addons.yaml` turns it on for an environment. |
| **Agent Guardrails and Policies** | `agent-gateway`, `crossplane-agentcore` | ✅ (Phase 1, live-tested, off by default) | Runtime content and topic control on the model call via agentgateway's native `promptGuard` and Amazon Bedrock Guardrails (no new component). The agent's OAM `guardrails` block picks a platform profile; a profile cannot be lower than the namespace minimum, and `enabled: false` is rejected in namespaces the platform requires it for — [guide](docs/agent-guardrails/GUIDE.md), [design](docs/architecture/agent-guardrails.md), [example](platform/oam/examples/example-agent-guardrails.yaml). Off by default; `agent_guardrails: true` next to `agent_gateway: true` and `agent_core: true` in `enabled-addons.yaml` turns it on for an environment. Needs the agent image v1.8.0 or later, set per cluster until a public image is published. |

**Gateway note:** the platform ships **Bifrost** as the enabled AI gateway (per-workload virtual
keys, model routing); **LiteLLM** is included as an alternative chart. Both front Amazon Bedrock.

---

## Provisioning & Topology

OAP uses a **hub + spokes** model, provisioned declaratively:

- **Hub cluster** — runs ArgoCD, the platform control plane, and (by default) the agentic
  capabilities. The hub provisions the spokes through the configured cluster provider:
  kro + ACK with the default `kind-kro-ack`, or Crossplane with `kind-crossplane`.
- **Spoke clusters** (`dev`, `prod`, …) — workload environments; agentic addons deploy to them
  automatically based on their `environment` label.
- **Kind bootstrap** — a throwaway local cluster that stands up the hub, then self-destructs.

Addons are targeted through a layered ApplicationSet model in `gitops/addons/`:

```
bootstrap/default/addons.yaml     # master catalog: every addon, its chart path + selector
default/addons/                   # values applied to all clusters
environments/<env>/addons         # per-environment overrides (e.g. control-plane)
clusters/<clusterName>/addons     # per-cluster overrides (e.g. hub)
```

Enable/disable capabilities per environment via `gitops/overlays/environments/<env>/enabled-addons.yaml`:

```yaml
# gitops/overlays/environments/dev/enabled-addons.yaml
enabledAddons:
  agent_platform: true    # deploy agentic capabilities to dev
  bifrost: true
  agent_sandbox: true
```

### Configuration (`config.local.yaml`)

| Section | Key Fields | Description |
|---------|-----------|-------------|
| `platform` | `repo`, `ref`, `clusterProvider` | Base platform repo (appmod-blueprints) + version, and cluster provider (default `kind-kro-ack`; `kind-crossplane`, `terraform`, `byoc` selectable) |
| `aws` | `region`, `accountId`, `profile` | AWS settings |
| `hub` | `clusterName`, `kubernetesVersion` | Hub cluster config |
| `domain` | | Ingress domain (ACM cert + Route53 zone) |
| `albInboundCidrs` | | Optional hardening; source-IP allowlist for the shared hub ALB, applied from install time (list or comma-separated IPv4 CIDRs). The hub NAT is added for you and `task install` adds the kro spoke NATs on `kind-kro-ack` and `kind-crossplane`, waiting up to 30 minutes for a spoke still provisioning (it fails, naming the spoke, if a NAT is still missing then); re-run `task platform:seed-fleet-nat-egress` after that, and after adding or removing a spoke (a removed spoke's released NAT IP stays allowed until then). Install stops with an error on a provider other than `kind-kro-ack` / `kind-crossplane`, a platform ref without the key, `insecure: true`, or `kind-crossplane` with `spokes:` entries. Forwarded to the platform; see its `docs/platform/alb-ip-allowlist.md` |
| `spokeAlbInboundCidrs` | | Optional hardening; fleet-wide default source-IP allowlist for the spokes' own (participant-facing) ALBs: kro spokes from the fleet repo only, created after the value is set (list or comma-separated IPv4 CIDRs). Blocks participants whose IP is not listed — only for known source ranges. Install stops with an error on a provider other than `kind-kro-ack` / `kind-crossplane`, a platform ref without the key, or `kind-crossplane` with `spokes:` entries. Forwarded to the platform; see its `docs/platform/alb-ip-allowlist.md` |
| `identityCenter` | `instanceArn`, `region`, `adminGroupId` | SSO for ArgoCD |
| `agenticRepo` | `url`, `revision`, `basepath` | This repo's coordinates (for ArgoCD) |
| `fleetRepo` | `url`, `revision`, `basepath` | Optional fleet repo; defaults to this repo (see below) |
| `fleetScopeByPrefix` | | Optional; `true` on every hub sharing one fleet repo |
| `fleetSpokes` | | Optional list of fleet spokes to build, e.g. `[oap-dev]`; empty builds all (`kind-kro-ack` only) |
| `spokeDomains` | | Optional public domain per spoke, e.g. `{oap-dev: dev.example.com}`; the spoke serves its agents there. Spokes not listed stay internal (`kind-kro-ack`, `insecure: false`) |
| `spokes` | | Optional spoke clusters (below) |

```yaml
spokes:
  dev:  { region: us-west-2, kubernetesVersion: "1.37", vpcCidr: "10.1.0.0/16", autoMode: true }
  prod: { region: us-west-2, kubernetesVersion: "1.37", vpcCidr: "10.2.0.0/16", autoMode: true }
```

The `spokes` block is applied by `task spokes:install` as Crossplane `PlatformCluster` claims, so it
only applies with `clusterProvider: kind-crossplane`. With the default `kind-kro-ack`, `spokes:install`
skips and spokes are declared in the fleet repo instead (see
`gitops/fleet/members/_example/README.md`). Fleet member definitions in `gitops/fleet/members/`
control spoke discovery.

### Use your own fleet repo

By default this repo is also the fleet repo: spoke definitions (name, region, `resourcePrefix`,
`k8sVersion`, CIDR) and addon enablement are read from `gitops/fleet/` and `gitops/overlays/`
here, so changing them means a commit to this repo. To own them in a separate repo, set
`fleetRepo` in `config.local.yaml`:

```yaml
fleetRepo:
  url: "https://github.com/<org>/<fleet-repo>.git"
  revision: "main"
  basepath: "gitops/"
```

`task install` (or a re-run of `platform:install`) passes these to the platform's own `fleetRepo.*`
settings. Without the block, the generated `.platform/config.local.yaml` is unchanged.

The fleet repo needs the same layout as this repo, under `basepath`:

```
gitops/fleet/hub/values.yaml
gitops/fleet/members/<spoke>/values.yaml
gitops/fleet/spoke-values/tenants/<tenant>/kro-clusters/clusters/<spoke>.json
gitops/fleet/spoke-values/tenants/<tenant>/kro-clusters/values.yaml
gitops/overlays/environments/{control-plane,dev,prod}/enabled-addons.yaml
```

Start from a copy of `gitops/fleet/` and `gitops/overlays/` in this repo. Optional `configs/<addon>/values.yaml`
and `overlays/...` files at the fleet repo **root** are layered on top of the addon values, for both
platform and agentic addons.

- **Upgrades:** your `enabled-addons.yaml` files are a copy. When you upgrade OAP, diff them against
  `gitops/overlays/` in the new release, or new addons and enable flags will not reach your clusters.
- **Shared fleet repo:** if several hubs read one fleet repo, set `fleetScopeByPrefix: true` on **every**
  one of them and place each hub's files under `clusters/<resourcePrefix>/` and
  `fleet/members/<resourcePrefix>/`. Without it, a hub discovers the other hubs' spokes.
- **Region:** set `region` on every spoke. A spoke without it is created in `us-west-2`.
- **Existing install:** before switching a running hub to a new fleet repo, make its spoke entries
  identical to the live ones (region, prefix, `k8sVersion`, CIDR). Otherwise the next sync tries to
  change the live spoke cluster to match the new entry.

#### Make a spoke agentic

With OAP's **stock** overlays the `dev` environment is **already agentic** — a `dev` spoke comes up
with the agentic capabilities on and needs no extra step (this is what the no-`fleetRepo` path
gives you; see `gitops/overlays/environments/dev/enabled-addons.yaml`). You only need a per-cluster
override to turn the agentic tier on for a spoke whose **environment overlay does not already enable
it** — for example a spoke in your **own fleet repo** whose environment overlay you keep agent-free.
(All of OAP's stock overlays — `dev`, `prod`, `control-plane` — are already agentic, so a spoke on a
stock overlay needs no override.) Add it at your fleet repo's **root** (not under `gitops/`):

```
overlays/clusters/<spoke>/addon-overrides.yaml
```

The spoke's `fleet-secret` reads this as its **last** value file (the `$overlay` source at the
repo root), so it deep-merges over the environment overlay and affects only `<spoke>`. Each `true`
key becomes an `enable_<key>` label on the spoke's cluster-secret:

```yaml
# overlays/clusters/<spoke>/addon-overrides.yaml
enabledAddons:
  # enablers the agentic addons need
  cert_manager: true
  crossplane: true
  crossplane_aws: true
  abstractions: true        # Crossplane XRDs incl. PodIdentity
  kubevela: true            # OAM runtime for oam_components
  argo_rollouts: true
  karpenter: true
  # agentic platform
  agent_platform: true
  bifrost: true
  otel_collector: true
  monitoring: true
  agent_core: true
  agent_gateway: true
  oam_components: true
```

The same file placed under a **hub** cluster turns the hub agentic the same way.

---

## Commands

| Command | Description |
|---------|-------------|
| `task install` | Full install (platform + spokes + agentic) |
| `task platform:install` | Provision base EKS platform only |
| `task spokes:install` | Provision spoke clusters only (kind-crossplane) |
| `task spokes:status` | Check spoke provisioning progress |
| `task agentic:install` | Deploy agentic capabilities only (clones the platform if `.platform/` is missing and checks its revision, see below) |
| `task status` | Show ArgoCD application status |
| `task upgrade` | Upgrade everything |
| `task destroy` | Remove agentic capabilities (keeps base platform) |
| `task spokes:destroy` | Delete spoke clusters |

`task agentic:install` and `task agentic:upgrade` do not change the base platform, but they
now read it. When no `.platform/` checkout exists, they clone the configured platform ref
(`platform.ref`, or `repo.revision` in an appmod-style config). An existing checkout of the
same ref is left where it is, so a branch such as `main` does not move under a running
install; `task platform:clone` or `task platform:upgrade` moves it to the branch's newest
commit. When the configured ref name changes (for example after a refusal), the next
`agentic:install` or `agentic:upgrade` moves the checkout to the new ref by itself. They then
refuse a platform ref older than appmod-blueprints `7417814b` (#1383), which has no
S3BucketApp RGD for the langfuse addon. Today that is every appmod-blueprints tag. The
check covers the whole agentic install, because it cannot see whether langfuse is enabled
on the hub. A consumer whose hub does not run langfuse can pass
`SKIP_PLATFORM_REVISION_CHECK=true` (for example
`task agentic:install SKIP_PLATFORM_REVISION_CHECK=true`): `agentic:install` and
`agentic:upgrade` then clone nothing and check nothing, as before the check existed.
`platform:install` and `platform:upgrade` honour it too: they still clone, because they need
the checkout, and skip the check. Only the exact value `true` counts; `1`, `TRUE` or `yes`
leave the check on.

---

## Architecture

```
┌──────────────────────────────────────────────────────────────┐
│  open-agentic-platform (this repo)                             │
│  config.local.yaml → task install                             │
└───────────────┬─────────────────────────────┬─────────────────┘
                │                             │
       ┌────────▼─────────┐         ┌────────▼──────────┐
       │ appmod-blueprints │         │ ArgoCD Application │
       │ (base platform)   │         │ (agentic addons)   │
       │ read-only clone   │         │ points to this repo│
       └────────┬─────────┘         └────────┬──────────┘
                │                             │
                ▼                             ▼
   ┌────────────────────────────────────────────────────────────┐
   │                     EKS HUB CLUSTER                         │
   │  ArgoCD (GitOps) · Crossplane (provisions spokes)          │
   │  Capabilities: Bifrost / LiteLLM · AgentGateway · Keycloak │
   │                Langfuse · Jaeger · OTEL · AMP / AMG        │
   │                AgentCore (Crossplane) · Kata sandboxes     │
   └───────────────┬─────────────────────────────┬─────────────┘
                   │                             │
          ┌────────▼────────┐           ┌────────▼────────┐
          │  spoke: dev     │           │  spoke: prod    │
          │  agent workloads│           │  agent workloads│
          └─────────────────┘           └─────────────────┘
```

---

## Flagship Patterns

### Multi-Agent Financial Services (A2A)
A `financial-advisor` agent delegates to specialist agents (portfolio, market, risk) over the A2A
protocol — every hop authenticated through the gateway and traced through OTEL / Jaeger / Langfuse.

### Dark Factory — autonomous coding in hardware-isolated sandboxes (V2)
The Dark Factory turns a **GitHub issue into a reviewed, merged PR, autonomously**:

1. A labeled issue triggers an **Argo Workflow** on the hub.
2. A coding agent (Claude Code or Kiro CLI) implements the change inside a **credential-less Kata
   micro-VM** — an untrusted, network-locked, hardware-isolated sandbox — and opens a PR.
3. The change is reviewed by the **real AWS DevOps Agent** (release readiness) and **AWS Security
   Agent** (OWASP / secrets / IAM / dependency risk), plus a holdout gate and `terraform validate` /
   ephemeral-namespace deploy tests — every step reporting onto the PR.
4. A human approves; a separate Argo workflow squash-merges and reaps the sandbox.

<p align="center">
  <img src="docs/architecture/diagrams/img/dark-factory-flow.svg" alt="Dark Factory — issue to merged PR flow" width="100%">
</p>

> ### ⚠️ Prerequisite: "the agent never self-merges" requires branch protection
>
> The coder runs with its **own** low-privilege GitHub credential, separate from the
> orchestrator's (three scoped credentials — see
> [§10a](docs/dark-factory/README.md#10a-github-credentials-secrets-manager-setup)). That split is
> real, but it does **not** by itself make merging impossible:
>
> - The coder needs `Contents: write` to push its branch, and GitHub gates
>   `PUT /repos/{o}/{r}/pulls/{n}/merge` on **Contents** for fine-grained tokens — so the coder's own
>   token can call the merge endpoint.
> - It also needs `Pull requests: write` and `Commit statuses: write`, because it opens its own PR
>   from inside the VM and self-reports `dark-factory/implementation`.
>
> **A protected default branch requiring the `dark-factory/*` checks is what actually enforces the
> human gate.** Without it, "the agent never self-merges" holds only because the agent's code chooses
> not to — not because it is prevented. Configure it before running the factory on anything you care
> about, and verify it is in force rather than assuming:
>
> ```bash
> gh api repos/<owner>/<repo>/branches/main/protection --jq '.required_status_checks.contexts'
> ```
>
> **Branch protection and rulesets are unavailable on private repositories on the GitHub Free plan** —
> both APIs return `403 Upgrade to GitHub Pro or make this repository public`. On such a repo the
> merge gate cannot be enforced at all: make the target repo public, upgrade the plan, or accept that
> the pipeline could merge its own work.

It is the platform's proof that you can run untrusted, code-writing agents safely alongside a control
plane. See [`docs/dark-factory/`](docs/dark-factory/) and [`examples/dark-factory/`](examples/dark-factory/).

The same isolation substrate is available to **any** agent, not only the Dark Factory coder, via a
single opt-in on the OAM `agent` component: `sandbox: true` runs the agent inside a hardware-isolated
microVM with a hardened `securityContext`, while keeping blue-green delivery, `replicas`, Services and
gateway routing unchanged.

By default that microVM is an **AWS Nitro Sandbox** — a Firecracker guest the Nitro hypervisor
isolates in hardware, which on EKS Auto Mode needs no node layer of its own. Two further opt-ins
build on it, each one word:

| | What it gives you |
|---|---|
| `sandboxMode: confidential` | The **node operator is outside the trust boundary**: memory unreadable from the node, encrypted overlay, `exec` denied from the host, and the guest attesting its measurements to AWS KMS before a secret is released |

Kata remains fully supported and is one cluster annotation away. See
[`docs/sandbox-agents/NITRO-DESIGN.md`](docs/sandbox-agents/NITRO-DESIGN.md) for the design,
[`docs/sandbox-agents/DESIGN.md`](docs/sandbox-agents/DESIGN.md) for the Kata path, and
[`examples/nitro-sandbox/`](examples/nitro-sandbox/) for attestation end to end.

---

## Managed or open source — your choice, per capability

OAP is **CNCF-aligned and cloud-agnostic**. Every capability can be backed by an **Amazon Bedrock
AgentCore** managed service **or** an **open-source alternative** — same declarative manifest,
different backend. Agents are onboarded either **imageless** (CRD-defined, no container to build) or
**BYO-image** (any OCI image / SDK). The abstraction layer (Kro / KubeVela orchestrating Crossplane ·
ACK · OpenTofu) resolves your choice at deploy time.

<p align="center">
  <img src="docs/architecture/diagrams/img/oap-managed-or-oss.svg" alt="OAP — AgentCore managed or OSS alternative per capability" width="100%">
</p>

### Capabilities → charts (in this repo)

| Addon chart | Capability |
|---|---|
| `bifrost`, `litellm` | Model as a Service / AI gateway |
| `agent-gateway`, `gateway-api-crds` | Agent Gateway + identity (A2A / MCP authz) |
| `crossplane-agentcore` | Runtime, Memory, Browser, Code Interpreter (Bedrock AgentCore) |
| `oam-agent-components` | Agent lifecycle (KubeVela OAM components) |
| `otel-collector`, `langfuse` | Observability (traces + LLM analytics) |
| `agent-sandbox` | Agent isolation (AWS Nitro Sandboxes by default; Kata + Cloud Hypervisor supported) |
| `dark-factory` | Autonomous coding pipeline (Argo Workflows + agents) |
| `application-sets` | ArgoCD ApplicationSet wiring |

---

## Roadmap

- **V2 (in progress):** agent sandboxes (✅ Dark Factory + Kata), full Memory / Browser / Code-Interpreter
  instances, self-service agent onboarding (Backstage).
- **V3:** AgentCore Gateway / Runtime extensions; agentic workflow engines (Camunda, Pega); evaluation
  tooling (AgentCore Evals / RAGAS).

---

## Documentation & Design

Design docs and open work items — check these before starting a new feature:

| Document | Covers | Open items |
|---|---|---|
| [`workshop/README.md`](workshop/README.md) | No-domain install via CloudFront (`cd workshop && task install`) | — |
| [`docs/architecture/`](docs/architecture/) | Agent identity & token exchange, platform architecture | — |
| [`docs/architecture/agent-guardrails.md`](docs/architecture/agent-guardrails.md) | Guardrails **and policies**: content/topic control at the model hop via agentgateway's native `promptGuard`, and deterministic control over *how* a tool is called — caller, arguments, ordering — including the #152 boundary; research in [`agent-guardrails-research.md`](docs/architecture/agent-guardrails-research.md) | ✅ Phase 1 implemented and live-tested on a hub and a spoke, off by default (agentgateway v1.7.0 is in place for fail-closed guards, D4); still needs egress or VK work (D7) before the hop is unbypassable; call ordering has no mechanism at any hop (§3.10) |
| [`docs/OBSERVABILITY.md`](docs/OBSERVABILITY.md) | Tracing, LLM observability, metrics/dashboards | — |
| [`docs/dark-factory/README.md`](docs/dark-factory/README.md) | Dark Factory design, flows, diagrams | — |
| [`docs/dark-factory/AGENT-INSTALL.md`](docs/dark-factory/AGENT-INSTALL.md) | Connecting the AWS DevOps + Security Agents | — |
| [`gitops/DEPLOYMENT.md`](gitops/DEPLOYMENT.md) | GitOps deployment runbook (ArgoCD bootstrap, addon enablement, Pod Identity) | LiteLLM Pod-Identity step superseded by declarative Crossplane in the bifrost chart |
| [`gitops/addons/charts/bifrost/DESIGN.md`](gitops/addons/charts/bifrost/DESIGN.md) | Bifrost AI Gateway + **per-workload Virtual Key** target design | ⚠️ `is_vk_mandatory` disabled — implement per-workload VK minting before enabling |
| [`platform/oam/DESIGN.md`](platform/oam/DESIGN.md) | KubeVela OAM `agent` / `mcp-server` ComponentDefinitions | — |
| [`applications/strands-agent-base/ARCHITECTURE.md`](applications/strands-agent-base/ARCHITECTURE.md) | Strands agent internals, gateway integration, A2A | References LiteLLM — superseded by Bifrost (`OpenAIModel` + `x-bf-vk`) |

## Resources

- [Amazon Bedrock](https://aws.amazon.com/bedrock) · [AgentCore](https://aws.amazon.com/bedrock/agentcore/)
- [Bifrost](https://github.com/maximhq/bifrost) · [LiteLLM](https://docs.litellm.ai) · [Langfuse](https://langfuse.com/docs)
- [Kata Containers](https://katacontainers.io) · [Argo Workflows](https://argoproj.github.io/workflows/)
- [appmod-blueprints](https://github.com/aws-samples/appmod-blueprints) (base platform)
