# Dark Factory: design details

> Part of the Dark Factory design, in three documents with one set of section numbers: [Design](OAM-FACTORY-DESIGN.md) (§1–§3), [Reference](OAM-FACTORY-REFERENCE.md) (terms, §3.1–§3.4, §6, files) and [Details](OAM-FACTORY-DETAILS.md) (§3.5, §4 decisions D1–D22, §5, §7, §8).

## 3.5 Changes to the sandbox component, and how isolation finds factory sandboxes

The factory uses the sandbox component as merged, with **one proposed addition**, `secretMounts`,
and selects its sandboxes for network policy **without** changing the component's role label.

#### Proposed: a `secretMounts` parameter

**Why.** The coder needs its GitHub token as a file. The sandbox component's only volumes are the
`workspace` and `tmp` emptyDirs (`sandbox.cue:444-450`), and a claim carries only literal env. Env
is the wrong place for a token: it appears in the claim, the `Sandbox` and the pod spec, which
anyone who can read pods in the namespace can see — including the team (D20).

**The parameter.**

```cue
// +usage=Secrets mounted read-only into the sandbox's container, as files.
secretMounts: *[] | [...{
    secretName: string               // a Secret in the sandbox's namespace
    mountPath:  string               // must not overlap workspacePath or /tmp
    items?: [...{key: string, path: string}]
}]
```

Each entry renders as a Secret volume with `defaultMode: 0400` and a `readOnly` mount in the main
container. Guards, in the component's existing style: `mountPath` must not overlap `workspacePath`,
`/tmp` or another mount; `secretName` must be a literal. It changes nothing for existing users (the
default is empty), and it is generally useful: any sandbox that needs a credential without putting
it in env.

**It works on both runtimes.** A Secret volume is standard Kubernetes, and both runtimes deliver it
into the guest:

- **Kata:** the hub chart's coder already runs on Kata with exactly this mount —
  `dark-factory-github-coder` as a read-only, 0400 Secret volume at `/etc/secrets`
  (`agent-sandbox/templates/20-sandboxtemplate.yaml`, `secretsMount` in `values.yaml`).
- **Nitro:** AWS documents that `secret` volumes "work without changes. Their contents are
  delivered into the Nitro Sandbox at pod startup and refreshed when the source changes on the
  parent instance" ([Storage with Nitro Sandboxes](https://docs.aws.amazon.com/eks/latest/userguide/sandboxing-storage.html)).
  Such volumes are visible to the parent instance, which matters only for `confidential` mode; the
  coder is `isolated`.

**Three rules for using it:**

1. **Token rotation reaches a running sandbox, but nothing depends on it.** D15 rewrites the token
   every 20 minutes. Nitro refreshes Secret volumes in the guest; Kata propagates updates through
   its watched mounts, which have size limits a one-key Secret is far inside (§7 confirms both).
   With the coder pool at its default of 0, a sandbox starts at claim time with a token at most
   20 minutes old, valid for at least 40 more — enough for a 30-minute run with no refresh at all.
   A warm pool above 0 would depend on refresh, so the coder **re-reads the file each time it uses
   the token** rather than caching it.
2. **No `subPath`.** Kubernetes never updates a `subPath` mount, on any runtime. The component
   mounts the whole Secret directory; `items` renames a key without breaking updates.
3. **The coder's filename.** `entrypoint.js` reads `/etc/secrets/gh-token`, so the coder's entry is
   `secretMounts: [{secretName: dark-factory-github-coder, mountPath: /etc/secrets, items: [{key: token, path: gh-token}]}]`.

**Alternatives.** Passing the token in claim env exposes it to anyone who can read pods. Writing it
into a tmpfs file over `exec` after the claim binds avoids a component change, but makes every
claimer reimplement credential delivery and leaves a window where the coder runs without its token.

#### Not proposed: a role parameter — the factory selects its sandboxes another way

The component labels every pod `agent-sandbox.io/role: "session"` (`sandbox.cue:334-342`),
deliberately: `role: coder` selects the hub chart's coder egress policies
(`agent-sandbox/templates/30-networkpolicy.yaml`, `31-clusternetworkpolicy.yaml`), which should not
apply to unrelated workloads. So a factory coder rendered by the component is **not** covered by
those policies, and the factory must provide its sandboxes' egress itself (D13).

**Chosen: select by onboarded namespace and component name.** Two labels identify a factory
sandbox, and only the platform can set either:

- **The namespace label `dark-factory.io/onboarded: "true"`**, set by onboarding on every factory
  namespace (D20). Teams have no write access to namespaces.
- **The pod label `app.kubernetes.io/name`**, which the component sets to its own name
  (`sandbox.cue:335`): `dark-factory-coder` or `dark-factory-holdout`, fixed by the contract.

D13's policies select pods matching **both**. A team elsewhere can name a sandbox
`dark-factory-coder`, but its namespace lacks the label; inside a factory namespace a team cannot
create pods (D20). To confirm (§7): EKS's `ClusterNetworkPolicy` accepts a subject combining a
namespace selector with a pod selector. If not, each policy selects on the namespace label alone
and its rules key on the pod label.

| Option | Verdict |
|---|---|
| **Onboarded namespace + component name** (**chosen**) | No component change; both labels are platform-controlled; uses labels the component already sets |
| **A platform-settable `role` parameter** | `role: *"session" \| "coder" \| "step"`, plus a cluster-wide `ValidatingAdmissionPolicy` admitting a non-`session` role only from the platform's GitOps identity (the role selects network rules), plus a matrix row. Explicit, but a second component change and a new admission rule. The fallback if the chosen option fails §7 |
| A generic pod-labels parameter | Also a component change, and still needs a platform-only admission rule |
| Make D13 select `session` | Applies the factory's rules to every interactive session in the cluster |

---

## 4. Decisions

### D1. The platform owns the merge decision and the steps; teams own the process

The process — stages, order, where humans approve, what happens on failure — is not a security
control, because anyone who can create a Workflow can bypass a fixed shape. What holds is the
merge decision and the ruleset (D7, D20). So the process belongs to the team.

Some steps, though, *are* controls:

| Step | Why platform-owned | Team-ownable later? |
|---|---|---|
| `merge` | It *is* the merge decision | **Never** |
| `approval` | It decides that a human approved | **Never** |
| `holdout` | It is the only reader of the hidden scenarios | **Never** (the evaluator, possibly — §8) |
| `security-scan` | Policy may require its verdict | **Never** |
| `changeset` | Feeds `skipWhen`; a wrong answer skips gates | Once the platform evaluates skips from a team-supplied path list (§8) |
| Contract tests, licence scans, compliance tools | Report a verdict; cannot weaken anything else | **Yes, later** (§8). In v1 they gate through `platform/ci-check` (D18) |

**The rule for what stays reserved:** a step is reserved only if a team version could weaken a
security control — not merely because it could be wrong. In v1 every step is platform-built
anyway; this rule decides what the later version may open up.

**Costs.** A check that is not already a GitHub check cannot join the process in v1. And a team
can compose a process that passes policy while verifying very little (§5).

### D2. One contract for every platform step

| Option | Verdict |
|---|---|
| **Env in, result file out, the same for every step** (**chosen**) | One shape to test; the renderer needs no per-step knowledge; it is also what team steps would build against later |
| Argo parameters per step | Every step's template becomes its own interface |
| A step SDK or base image | Ties every step to one language |

The contract does not give a step's own logic credentials or verdict posting; the step's template
provides both (§3.1).

**Testing.** A local runner, `df-step-test`, runs a step image with a `DF_*` environment and a
local checkout, then checks the result file. A **process** change is tested by running it on a
factory in a dev environment against a scratch repo.

**Cost.** None while internal. Once teams build against it (§8), a breaking change becomes a new
*contract* version (D9).

### D3. Step addressing

A step is addressed `<tier>/<name>`. v1 has one tier, `platform/`; any other tier fails render.
The shape exists so `<team>/<name>` and `shared/<name>` can be added later without changing the
developer API. The platform publishes the `platform/` catalog — name, version, `config` schema,
docs — as the §3.3 table and as a ConfigMap status can read.

### D4. Holdout runs in a claimed sandbox, driven over `exec`

Holdout runs the coder's tests against the hidden scenarios. That code is untrusted and the
scenarios are confidential, so it runs in its own sandbox with no network and no credential.

| Option | Verdict |
|---|---|
| **Claim from a `type: sandbox` pool and drive it over `exec`** (**chosen**) | Isolation is the sandbox component's, unchanged; the factory builds no pod or `Sandbox` spec; code and scenarios go in, results come out, over the control channel |
| Build a `Sandbox` from the component's template and add fields at run time | Needs a per-run volume, an init container, a result path and one-shot settings the component does not offer — four more component parameters — and the added fields are a second place isolation can drift |
| An ordinary pod, Job or Argo task | A shared kernel: a container escape reaches the node and other pods. An Argo task also adds `wait`/`init` containers that need a ServiceAccount token and API access in the same pod |
| A factory-built pod or Job with `runtimeClassName` | VM-isolated, and per-run inputs could be volumes (a PVC filled by a clone pod, plus this repo's Secret key). But the factory would render its own sandbox pod spec — class choice, Nitro guards, annotations, securityContext, `networkIsolated` — which is the copy of the sandbox component §3.2 removes, and it drifts |
| Extend the sandbox component with per-claim volumes, init containers and a result path | Three or four more component parameters, and the per-repo scenario key is still a per-run choice that needs `exec` or one pool per repo |

**How `platform/holdout` runs** (a platform step pod, SA `dark-factory`):

1. **Claim** a sandbox from `dark-factory-holdout`, with the run's `DF_*` as claim env and
   `lifecycle.shutdownTime` (step timeout plus a margin) with `shutdownPolicy: Delete`. On Nitro
   the sandbox has no network device (`networkIsolated`); on Kata, D13 denies all its egress.
2. **Gate on isolation (Kata).** Over `exec`, run a probe to a public IP. It must **time out** — a
   Deny drops packets rather than refusing them. If it connects, the step fails without going
   further. This closes the window in which a new pod can send traffic before its policy is
   programmed. On Nitro there is no device to probe.
3. **Copy the code in.** The step fetches the PR head commit (pinned by SHA) with the **reader**
   token (D15) — in the step's own pod, never the sandbox — and streams it as a `git archive` tar
   over `exec` into the sandbox's `workspace`. The stream is capped at the component's
   `workspaceSizeGi`. No submodules, no LFS objects.
4. **Copy the scenarios in.** The step mounts `dark-factory-holdout-scenarios` itself, selecting
   only this repo's key, and streams that one file over `exec` into `/tmp`. The sandbox never sees
   another repo's scenarios, and the Secret is never mounted in the sandbox.
5. **Run the tests.** Over `exec`, run `testCommand` in the workspace. Its exit code and output come
   back over the `exec` stream into the step's memory.
6. **Judge.** The step passes the results to the judge, in memory. Only the judge's counts leave the
   step (D17).
7. **Release** the claim.

**Why `exec` and not a volume.** The sandbox has no network, so it cannot fetch anything; `exec`
uses the sandbox's control channel, which works with no network device. It needs no PVC, clone pod,
StorageClass, availability-zone pinning, init container or termination path, and the factory
never adds fields to a sandbox spec.

**Dependencies.** The sandbox has no network, so a repo's test dependencies must be vendored in the
repo or present in the holdout test image. A repo that needs a registry fails holdout with a status
saying so, rather than passing untested. An install step with network access is a follow-up (§8).

**Costs.** `pods/exec` for the `dark-factory` ServiceAccount in its own namespace (the team Role has
none); the workspace travels through the API server, so it is size-capped; and holdout can never be
`confidential`, because that mode denies `exec`.

### D5. The process is rendered to a per-namespace WorkflowTemplate

| Option | Verdict |
|---|---|
| **The component renders `process` into `dark-factory-process`; each task is a `templateRef` with `clusterScope: true`** (**chosen**) | KubeVela renders and reconciles it, so a process change is a normal Application update. Readable and diffable; holds no step code |
| One cluster-scoped template that interprets the process at run time | Nothing per factory, but it cannot express per-stage `onFail` cleanly, debugging means reading the interpreter, and the UI shows a generic loop |
| KubeVela's Application `workflow` field | Runs per deployment of the Application, not per issue |

A stage's tasks depend on the previous stage's; steps within a stage run in parallel. Every task
references a platform step at the factory's `catalogVersion`.

**Costs.** A per-factory object holds the shape, so a process bug can be unique to one factory. The
renderer caps stages and steps per stage (D7) to stay well inside object-size limits.

### D6. Presets

`process.preset` names a platform-defined process that the component expands before applying
overrides. `standard` is the README's Level 3 process — implement; verify with holdout,
security-scan and the DevOps Agent (via `platform/ci-check`); approve; merge — and the recommended
start. A team can add catalog steps without leaving the preset:

```yaml
process:
  preset: standard
  approvals: 1
  maxIterations: 3
  addSteps:
    verify: [{use: platform/ci-check, config: {check: "ci/contract-tests"}}]
```

**Presets describe processes, not languages.** `PROFILES.md` rejected per-language profiles because
the coder detects toolchains itself. A preset describes who approves and what gates, which no repo
inspection can infer. The preset list must not grow language-shaped entries.

**Cost:** a process can come from a preset, `addSteps` or explicit `stages`, so status reports the
**expanded** process (D20).

### D7. Guardrails: platform minimums at three enforcement points

```yaml
factoryPolicy:
  requiredSteps: [platform/security-scan]
  minApprovals: 1
  allowedRegistries: ["<acct>.dkr.ecr.<region>.amazonaws.com/"]   # for the coder image
  stepConfig:                                                      # bounds on step config (D22)
    platform/security-scan: {blockLevel: {atMost: high}}
  maxStages: 12
  maxStepsPerStage: 8
```

1. **Render.** A non-compliant process fails the Application, naming the broken rule. Checks
   `requiredSteps`, `minApprovals`, `stepConfig` bounds, size caps, that every `use:` is a
   `platform/` step, and that `repositories` has one owner. Onboarding applies `allowedRegistries`
   and digest pinning to the coder image.
2. **Merge.** `platform/merge` requires the verdict of every step in the rendered process **and**
   every `requiredSteps` entry, so deleting a required step does not make a PR mergeable.
3. **GitHub.** The ruleset requires the `dark-factory/*` checks from the platform App.

Each covers the others' gaps: render gives the clear error but only covers the component path; merge
catches a hand-written Workflow that skipped a step; the ruleset catches one that skipped merge.

**Verdicts are recognised by App, not name.** The platform App posts every `dark-factory/<name>`
check, and merge and the ruleset both check the App (§3.1), so a same-named status from another
token counts for nothing. When team tiers arrive (§8), `requiredSteps` must stay limited to
`platform/` steps, or a team could satisfy a required gate with its own stub.

**Cost.** Policy lives in Helm values per environment, out of the team's sight, so one Application
can be valid on one cluster and rejected on another. That is intended (dev versus production), but it
makes promotion something to test.

### D8. Failure handling, fast paths and one iteration budget

| `onFail` | Behaviour |
|---|---|
| `stop` (default) | The run fails; checks stay red; the PR is not mergeable |
| `revise` | The failing steps' `summary` and log tail go back to the coder, using one iteration. For **holdout**, only the judge's counts go back (D17) |
| `notify` | Post to the PR and continue. For advisory checks |

**One iteration budget.** `onFail: revise` and human PR comments share one `maxIterations`, counted
per PR. Separate counters would let `revise` on several stages plus comments loop without a real cap.
A round that would exceed it posts a "human needed" comment naming the stages involved, and stops.

**Fast paths.** `skipWhen: {pathsOnly: [...]}` on a stage skips it when **every** changed path
matches. `platform/changeset` runs early, compares the changed paths with each stage's list and emits
`skip.<stage>: "true"|"false"` as `outputs`, which the stage's `when:` reads (D22). "All paths
match", never "any path matches", so a PR touching `docs/` and one line of `src/` still runs the stage.

**Concurrency.** `maxConcurrentRuns` is an Argo semaphore per factory. A per-issue mutex, keyed on
the run key (D21), makes a revision run wait for its original instead of both claiming a sandbox.

**Human approval ends the run.** `platform/approval` is a stage boundary, not a wait: the run posts
`dark-factory/approval=pending`, releases its sandbox, mutex and concurrency slot, and ends. A GitHub
review event starts a **continuation run** from the next stage, with the same run key. It re-checks
every earlier verdict at the PR head, so a push after approval invalidates it. The hub chart's merge
workflow already works this way. Stages after an approval are rendered as a second entry point of
`dark-factory-process` (D5).

**Cost:** a process with N approvals is N+1 runs, which status shows as one (D20).

### D9. Versioning

Each platform step is a template `df-step-<name>-<version>` that pins an image digest. A factory
pins `catalogVersion` (or one step's `version`), and every reference renders at it, so a run never
mixes versions.

- A **compatible fix** ships as a new digest inside the same template. Factories pick it up without
  changing anything.
- An **incompatible change** (a new required `config` key, changed verdict meaning) ships as a new
  version of **that step**.
- Each run records the digests it used, and status reports them (D20).

The step contract is versioned separately (D2).

### D10. Platform steps are images

Platform step logic comes from the `dark-factory` chart (`merge.js`, `iterate.js`,
`security-wait.js`, `holdout/evaluate.js`), which the chart mounts from a ConfigMap. A ConfigMap can
only be **mounted** in its own namespace, so that does not work across factories. (Reading a
ConfigMap by name, which D11 uses, is a different path and does work.)

| Option | Verdict |
|---|---|
| **One image per platform step, digest-pinned in its template** (**chosen**) | One way to run and test every step, and the shape a team step would have later |
| Scripts embedded in templates as Argo artifacts | No image build, but it fuses code into templates and adds symlinks and build plumbing |
| One image for all steps | Fewer artifacts, but a change to `merge` re-releases `holdout`, and per-step versions stop meaning anything |

**Why images:** steps can later move to teams as a catalog change rather than a rewrite (D1);
`df-step-test` and §7's suite cover every step the same way; and it avoids `.Files.Get`, artifacts
and symlinked scripts.

**Drift is prevented by the digest.** Each template pins its image by digest, so `df-step-merge-v1`
always means one known image, and only a reviewed platform commit changes it. Teams cannot change
it: the digest lives in a cluster-scoped, platform-owned template.

**Publishing.** The design only needs templates to pin an immutable digest. The recommendation:
build once into a platform account and **mirror** to each hub; ECR replication keeps the digest,
whereas rebuilding per account would not. Outside our accounts the shipped digests are placeholders
that an operator re-pins through chart values; a placeholder left in place fails render, like the
sandbox component's placeholder-digest guard, so a missed re-pin is loud.

**Costs.** A build-and-publish pipeline, and several small images instead of one.

### D11. Factory-wide settings in a ConfigMap

Step parameters default from `dark-factory-config` using `valueFrom.configMapKeyRef`, which Argo
resolves in the **run's** namespace, so one cluster-scoped template serves every factory. Keys are
only genuinely factory-wide settings: `coder-engine`, `max-iterations`, `max-concurrent-runs`,
`run-timeout-seconds`. Per-step settings travel in `DF_CONFIG`. (The alternative, the Sensor passing
every setting as an argument, makes every trigger carry everything.) There are no sandbox TTL
settings: sandbox lifetime is `shutdownTime`, set on each claim (§3.2, D4).

Settings are read when a run starts. The ConfigMap needs the label
`workflows.argoproj.io/configmap-type: Parameter`, and the controller's `argo-cluster-role` must
grant `configmaps get/list/watch`. That grant was checked on `dora-showcase`; the Argo version and an
excerpt of the role are recorded with the implementation's go/no-go (§7).

One behaviour is still unobserved: that these defaults resolve in the run's namespace when the
template is cluster-scoped. §7 makes it a go/no-go with a fallback.

A step a team does not want is simply absent from its process, so there are no `*-enabled` keys.

### D12. Fixed names; one factory per namespace

Fixed names keep templates readable, and some fields (ConfigMap references used to resolve
parameters) cannot safely be templated. The namespace is Kubernetes' boundary for RBAC, Secrets,
NetworkPolicy and quota; two factories in one would share credentials, blast radius and sandboxes.

The workflow ServiceAccount is `dark-factory`, not `context.name` as
[`.kiro/steering/oam-authoring.md` §3](../../../.kiro/steering/oam-authoring.md) prescribes ("A
component that runs a workload owns its ServiceAccount, named `context.name`"). It must never gain
an AWS identity (D16), so not being an identity-trait anchor is the point.

### D13. Sandbox egress: factory-owned Admin policies

**Why the factory owns this.** The hub chart's coder egress policies select
`agent-sandbox.io/role: coder`. Sandboxes from the sandbox component are labelled `session`, so
those policies **do not cover factory sandboxes** (§3.5). Without D13, a factory coder would get
only what the sandbox component and the operator give it: the component's claimer-only **ingress**
policy, and the operator's `<template>-network-policy`, which allows public egress only — so no
Bifrost, which sits on a private ClusterIP, and every public port, not just 443.

On EKS VPC-CNI a namespaced NetworkPolicy does not reliably apply to sandbox pods, so the
factory's isolation is Admin-tier `ClusterNetworkPolicy`. A `ClusterNetworkPolicy` has one subject,
so there is **one policy per subject**, each with ordered rules that **end in a deny**, and each at
its own priority. Both subjects are selected by the platform-controlled labels in §3.5 (onboarded
namespace and component name), so coverage never depends on an image or a team.

**`df-coder-egress`** — subject: pods `app.kubernetes.io/name: dark-factory-coder` in onboarded
namespaces. Rules, in order:

| # | Action | To | Why |
|---|---|---|---|
| 1 | Allow | UDP/TCP 53 to the resolvers the operator configures for a `Managed` template's claimed sandboxes: `8.8.8.8/32`, `1.1.1.1/32` (`dnsPolicy: None`, `extensions/controllers/utils.go:34-43`) | The coder must resolve GitHub and registries. §7 confirms the resolver list |
| 2 | Allow | The Bifrost ClusterIP `/32`, TCP 8080 (D19) | The model gateway. An Admin **Allow** is final, so this also overrides the operator's public-only namespaced policy; it must come before rule 3 |
| 3 | Deny | The cluster's service and pod ranges, the VPC's private ranges, the instance metadata endpoint | The control plane, other factories and the node. The service range is listed explicitly, because VPC-CNI matches egress before Service translation |
| 4 | Allow | TCP 443 to any remaining address | GitHub, package registries |
| 5 | Deny | Everything | Nothing else, on any port |

**`df-holdout-egress`** — subject: pods `app.kubernetes.io/name: dark-factory-holdout` in onboarded
namespaces. One rule: **Deny everything**, port 53 included. The sandbox runs coder-written code with
the scenarios in it, and even DNS queries could carry them out. On Nitro it is also
`networkIsolated`, with no network device at all. Holdout needs no network: code, scenarios and
results all travel over `exec` (D4).

**Ingress.** The sandbox component already limits ingress to the claimer's namespace on the ports it
declares — none here — so the factory adds no ingress rule.

**The start-up window.** In VPC-CNI's default `standard` mode, a new pod can send traffic until its
policies are programmed (observed in `30-networkpolicy.yaml:48`). Strict mode would close this but is
cluster-wide and needs a policy for every pod. Instead, `platform/holdout` probes before it copies the
scenarios in, and proceeds only once the probe **times out** (D4). The coder holds a token, not
scenarios, and its token already allows only what the coder is meant to do (D15).

**Where the rules are enforced.** These are CIDR rules, enforced by `ClusterNetworkPolicy` with
VPC-CNI 1.21.1 or later. EKS documents network policy for **EC2 Linux nodes**: that covers the Kata
pools (self-managed Karpenter) and, per the EKS security-model page for Nitro Sandboxes, Nitro on Auto
Mode. §7 confirms it per runtime.

**Why not per-host allowlists yet.** `domainNames` rules are enforced only on Auto Mode nodes;
elsewhere they are accepted and silently ignored. On Kata such a rule would be ignored. On Nitro,
per-host egress for the coder becomes an option once §7 confirms it works for a guest (§8).

| Option | Verdict |
|---|---|
| **CIDR rules, one ordered policy per subject, ending in deny** (**chosen**) | Enforced on both runtimes; no unmatched traffic falls through to the default allow; nothing new to run |
| Rely on the operator's managed policy | Public egress on every port; no Bifrost |
| `domainNames` rules | Ignored on Kata. A later option for Nitro clusters |
| A forward proxy | Works everywhere, but a new service and failure point |

**Cost:** the coder can reach any public host on 443, so it can send out the source it is working on
(§5). An environment that needs a host allowlist adds one at the VPC (AWS Network Firewall or Route 53
Resolver DNS Firewall). The hub's existing Admin policy (`31-clusternetworkpolicy.yaml`) is separate
and keeps its own priority; the factory's two take distinct priorities of their own, confirmed on a
live cluster.

### D14. Event plumbing per namespace

Each factory namespace has its own EventBus, EventSource, Sensor and Ingress. Each receives only its
own repos' webhooks under its own secret, and a broken factory cannot affect another. One central
EventSource would be fewer components but a single point of failure holding every factory's webhook
secrets.

**Cost:** a JetStream EventBus per namespace (3 small pods), shareable with `eventBus.create: false`.
Webhook paths include the namespace (`/dark-factory/<ns>/<name>`), so factories share one
load-balancer host.

### D15. One platform GitHub App; four short-lived tokens per factory

The platform registers **one GitHub App per environment**, and each team installs it on its repos.
The App's private key stays **only in a platform namespace**, because whoever holds it can mint tokens
for every repo the App is installed on. The App does not have `administration: write`, so no token
from it can weaken the ruleset (D20).

**The four tokens**

| Token | Used by | Can |
|---|---|---|
| coder | The coder sandbox, as `/etc/secrets/gh-token` (mode 0400, via `secretMounts`, §3.5) — never in env | Read issues; write contents and PRs. **No checks** — `platform/code` posts for it |
| orchestrator | **Platform steps only** | Also `checks: write` and issues write. The only token that can post a verdict merge accepts |
| events | The EventSource only | Write repository webhooks, to register them |
| reader | `platform/holdout`'s own pod only (D4) — never a sandbox | Read contents |

**Who can merge.** GitHub has no separate merge permission: any token with contents write (the
coder's and the orchestrator's) can *call* merge. Whether it *succeeds* is the ruleset's call, and the
ruleset requires every `dark-factory/*` check from the platform App, approval included, to be green
at the PR head. The coder token cannot create those checks, so it cannot merge what a human has not
approved and every gate has not passed. `platform/merge` just makes the call once they have.

**How tokens are made: External Secrets, no new service.** Everything that touches the key stays in
the platform namespace:

1. Per factory and role, a **`GithubAccessToken` generator** in the platform namespace. It uses the
   App key, which must be in the same namespace, and carries the factory's installation ID, repo
   names and the role's permissions. The token's scope is set here.
2. Per factory, a **`SecretStore` using External Secrets' Kubernetes provider**, in the platform
   namespace, with `remoteNamespace: dark-factory-<team>`. For this provider the "remote store" is the
   Kubernetes API: pushing to it writes an ordinary Secret in that namespace. Its ServiceAccount's Role
   in the factory namespace allows only `get` and `update` on the four `dark-factory-github-*`
   Secrets. RBAC cannot limit `create` by name, so **onboarding creates the four Secrets empty** and
   the Role never needs `create`.
3. Per factory and role, a **`PushSecret`** in the platform namespace, with `selector.generatorRef` set
   to that role's generator and `refreshInterval: 20m`. Each refresh mints a token and writes it into
   `dark-factory-github-<role>`. (The default of one hour is a token's whole life; 20 minutes leaves at
   least 40 minutes of validity, which covers a 30-minute run.)

So the chain is generator → `PushSecret` → Kubernetes-provider `SecretStore` → an ordinary Secret in
the factory namespace. The factory namespace holds only the four Secrets — no key, no generator,
nothing that pulls.

**What limits a factory to its repos.** Onboarding creates all of these objects in the platform
namespace, where teams have no access. Together they are the factory's **onboarding record**: the
repos and the one installation ID its tokens may name. A factory covers **one repo owner**, because an
installation covers one owner; render rejects a second. Editing `repositories` in the Application
cannot widen a token; a repo missing from the record gets no token, and status says so (D20).

**Why minting happens in the platform namespace.** External Secrets' generators, including
`ClusterGenerator`, need the key in the same namespace as the object they fill. Minting directly into
a factory namespace would put the key in every factory.

| Option | Verdict |
|---|---|
| **One App; External Secrets mints in the platform namespace and pushes through a scoped Role** (**chosen**) | GitHub enforces who posted a verdict; tokens are short-lived and scoped; no machine users; the key stays in one place; nothing new to run |
| The same, minted by a token service or CronJob | Same security, but platform code to run. The fallback if a hub's External Secrets cannot do the above |
| A generator in each factory namespace | One hop, but the key sits in every factory |
| Fine-grained PATs | No App, but GitHub checks names only, tokens are long-lived, and the orchestrator needs a machine user |
| One App per factory | Smaller blast radius, but the key sits in a namespace that runs untrusted code — a coder escape could forge its own factory's verdicts — and every team runs its own App |

**Costs:** one more App per repo for teams; a high-value private key; nine External Secrets objects per
factory (four generators, four `PushSecret`s, one `SecretStore`); the External Secrets controller can
read every token (as it already can every Secret it manages); if minting stops, tokens expire within
the hour and runs fail closed.

### D16. No AWS identity anywhere in a factory

No factory ServiceAccount has IAM, and nothing may attach an identity trait. The coder and the holdout
sandbox run untrusted code in the factory namespace, so having no AWS credentials there at all is
simpler and stronger than scoping them per step. The sandboxes also hold no Kubernetes token
(`automountServiceAccountToken: false`, the component's default). Workflow pods do hold a token for
the `dark-factory` ServiceAccount — they are platform code, and that ServiceAccount's RBAC is limited
to the factory's own namespace.

`platform/security-scan` waits for the Security Agent **GitHub App** and copies its verdict, instead of
calling AWS APIs; the chart's IRSA-plus-S3 mode is not ported. A scoped identity for the Security
Agent's API path was considered and rejected for v1: it would still sit on a ServiceAccount in a
namespace that runs untrusted code, and it needs account-specific values a public chart must not
default. Revisit if the App path proves unworkable.

**Cost:** `security-scan` needs the App installed per repo, and a future `deploy` step is harder than
with IRSA.

### D17. Holdout scenarios, and keeping them out of the coder's reach

Scenarios live in `dark-factory-holdout-scenarios`, one key per repo (`<owner>-<repo>.json`), synced
from the secrets store. They are the factory's one piece of confidential team data, so they belong in
the secrets store, not a hand-applied ConfigMap outside GitOps and status. They stay out of the
Application, because an Application in the target repo would let the coder read them. A repo with no
scenarios fails (`NOT VERIFIED`) while `requireScenarios` is true, the default.

**Where scenarios go.** Only `platform/holdout`'s own pod mounts the Secret, selecting this repo's key;
it copies that one file into the holdout sandbox over `exec` (D4). The holdout sandbox has no network
(D13). Neither the coder sandbox nor any other step ever sees them.

**Where results go.** Everything the test run produces was written by coder code with the scenarios in
reach, so all of it is treated as confidential:

- the test output and result come back over `exec` **into the step's memory** — never written to the
  step's log, an Argo output parameter or artifact, or any file outside the step pod;
- the judge receives them in memory and returns **only counts** (passed, failed, total);
- only those counts leave the step: in the check-run, in `outputs`, and to the coder on `revise` (D8);
- the step's own log records progress and the counts, never test output.

**Cost:** one sandbox claim per holdout run, and the evaluator splits into a test image and a judge.

### D18. `ci-check`: gating on checks that run elsewhere

`platform/ci-check` waits, with a time limit, for a named GitHub check and makes merge require it:

```yaml
- {use: platform/ci-check, config: {check: "ci/unit-tests"}}
```

In v1 this is how a team brings its **own tooling** into the process. Anything it already runs as a
GitHub check — contract tests, a licence scanner, a compliance tool — gates the factory through
`ci-check`, and a failure feeds `onFail: revise` like any other step. Running tooling *inside* the
factory is the later team-step version (§8). A timeout is a failure.

The DevOps Agent is wired this way: `standard` includes
`{use: platform/ci-check, config: {check: "aws-devops-agent/release-readiness-review"}}`. On timeout,
the status names the likely cause (repo not connected to the Agent Space), so a missing connection
fails loudly. The chart's `devopsAgent.gate: label` mode is dropped; a team using the coding-agent
plugin wires its own check.

### D19. Platform-supplied environment values

Developers never set account, region, cluster name, webhook host or Bifrost's address. These flow from
the cluster secret's annotations, through the addon registry, into the `dark-factory-templates` chart's
Helm globals and on into onboarding and CUE defaults:

| Global | Used for |
|---|---|
| `awsAccountId`, `awsRegion`, `clusterName` | Naming and the secrets-store prefix |
| `ingressDomain` | `webhook.host` (below) |
| `bifrostUrl`, `bifrostClusterIp` | The coder's `BIFROST_URL` env and D13's `/32` |
| `sandboxRuntimeClass`, `nitroSandboxRuntimeClasses` | Onboarding's choice of `networkIsolated` for the holdout component — the same values the sandbox component reads |

**Bifrost** is one cluster value: a pinned ClusterIP by default, overridable with the cluster's
`bifrost_url` annotation. The ClusterIP exists because claimed sandboxes get `dnsPolicy: None` with
public resolvers and cannot resolve cluster names. It is allowed by D13's `/32` rule (VPC-CNI matches
egress on the pre-translation ClusterIP) and must match in three places: the bifrost chart's
`staticService.clusterIP`, agent-sandbox's `networkPolicy.bifrostClusterIp`, and this value.

**`webhook.host`** defaults to `ingressDomain`; factories are told apart by D14's
`/dark-factory/<ns>/<name>` path, as the hub factory does today (`registry/sandbox.yaml`). A
per-factory host would sit two labels below the domain, which a single-level wildcard certificate does
not cover. Override it only with a host the cluster's certificate matches.

### D20. Status, onboarding and tenancy

**Status.** A factory that silently fails because a secret is missing is an abstraction leak.
`customStatus` and `healthPolicy` report:

- the **expanded** process: stages, steps, resolved versions and digests;
- each prerequisite: the App installation and the four tokens, scenarios per repo, the
  `dark-factory-sandboxes` Application's health (the sandbox component's own pool health), webhook
  registration;
- which `factoryPolicy` applied.

**Onboarding.** The namespace is the tenant boundary, so the team must not administer it. Onboarding is
an entry in the `dark-factory-templates` chart's `onboarding.factories` values, reviewed and synced like
any platform change. One entry per factory: namespace, repo owner and names, installation ID, coder
image, pool size and throttles. It creates:

- in the platform namespace, the factory's **onboarding record**: the External Secrets objects that mint
  and push its tokens (D15);
- the namespace `dark-factory-<team>`, labelled `dark-factory.io/onboarded: "true"` — the label D13
  selects on (§3.5), which teams cannot set or remove — with:
  - the four empty token Secrets and the push Role (D15);
  - the platform-owned `dark-factory-sandboxes` Application (§3.2);
  - a **team Role** that may apply and read its `Application` and read Workflows, pods and logs — and
    write nothing else: no Secrets, Pods, Workflows, RBAC or `pods/exec`;
  - the **admission policy** on Applications (below);
  - a **ResourceQuota** for the coder pool and `maxConcurrentRuns` coder and holdout claims, **including
    each pod's runtime overhead**, which counts toward quota: on Nitro, 256Mi (isolated) plus one
    `eks.amazonaws.com/nitro-sandbox` slot per pod.

**The admission policy — the tenancy control.** Permission to apply an Application is not narrow by
itself: vela-core applies resources with its own identity (unless `authentication.enabled`, default
`false`), and `k8s-objects`, `ref-objects`, the `json-patch` and `json-merge-patch` traits, policies and
workflow steps can each create or rewrite objects the team Role forbids. So in factory namespaces a
`ValidatingAdmissionPolicy` (`failurePolicy: Fail`, on CREATE, UPDATE and DELETE) enforces an
**allowlist**:

- an Application's `spec` may contain **only `components`**;
- each component may contain **only `name`, `type: dark-factory`** (no `@version`) **and `properties`**;
- a second binding denies any `*Definition` kind in the namespace, because KubeVela looks up `type` in
  the Application's own namespace first, so a local `dark-factory` definition would win.

Because it is an allowlist, fields vela adds later (such as `spec.workflow.ref` or vela 1.12's
`spec.sources`) are rejected by default.

**The one exemption** is the platform's own `dark-factory-sandboxes` Application. It is exempt only when
**both** the object is named `dark-factory-sandboxes` **and** the request comes from the platform's
onboarding identity — the ServiceAccount of the platform ArgoCD project that syncs
`dark-factory-templates`. Every other request to create, change or delete `dark-factory-sandboxes` is
denied. That identity must be one no team sync uses: team Applications that sync through ArgoCD do so
in a per-team AppProject with **sync impersonation** (`destinationServiceAccounts`) set to a team
ServiceAccount bound to the team Role. Without impersonation, ArgoCD would apply team Applications with
the same controller identity, and they would bypass the allowlist.

With that, vela can create only what the platform's `dark-factory` definition renders. That definition
exposes **no pod fields** — no raw pod spec, volumes, env-from-secret, labels or image — so no
team-controlled path produces a pod that mounts a factory token. This is the only tenancy control; what
remains is a cluster administrator granting a team more RBAC (§5).

**GitOps is recommended, not a substitute.** A team should keep its Application in a repo ArgoCD syncs
(with impersonation, above) and with its own review. Platform review is optional and does not replace
the admission rule: the risk is not extra resources (quota caps those) but a few lines — a `json-patch`
trait, a `k8s-objects` pod — that mount the orchestrator token and forge every gate. That is easy to
miss in review, and mandatory platform review would put the platform back in every process change (D1).

**The ruleset — the hard barrier on merging.** GitHub enforces a ruleset on every push and merge, from
the API, UI or git, so it is what stops a merge no factory component should make. It holds only if the
default branch's ruleset has all of:

| Setting | Required value | Why |
|---|---|---|
| Required status checks | Every `dark-factory/*` check of the rendered process and `requiredSteps`, each pinned to the **platform App** | A same-named check from anyone else does not count (§3.1) |
| Required approvals | At least `process.approvals` and `factoryPolicy.minApprovals`; stale approvals dismissed on push; code-owner review where the team uses CODEOWNERS | `platform/approval` reads GitHub's `reviewDecision`, which GitHub computes from these rules, so they cannot disagree. Limit approvers to a team with CODEOWNERS |
| Force pushes, deletions | Blocked | History cannot be rewritten around the checks |
| Enforcement | **Active** | "Evaluate" only logs |
| Bypass list | **Empty** | Any bypass actor skips every rule |
| Level | **Organization ruleset** (recommended) | Repo admins can change a repo ruleset; only organization owners can change an organization one |

Organization rulesets on private repos need GitHub Team or Enterprise. With only a repo ruleset, the
team's repo admins can still turn it off — the check below notices (§5).

**The ruleset is checked, not assumed.** At startup and before every merge, the factory reads the default
branch's rules with the orchestrator token and reports in status whether the App is installed and every
row above holds. Any gap fails closed: runs proceed, merge refuses, and status names the missing setting.

**Cost:** status needs state from objects the component does not own, so its expressions get long. A
reconciler would be better (§8).

### D21. Smaller choices

| Choice | Reason |
|---|---|
| Run key is `<owner>-<repo>-<issue-number>`, sanitized and hashed | The number is in every payload, including a revision run found from a PR, which `issue.id` is not. The bare number is unique only per repo, so the key includes owner and repo. Repo names can contain `_` and `.`, which Kubernetes names reject, and joining with `-` is ambiguous (`acme-api/web` vs `acme/api-web`). So: lowercase, every character outside `[a-z0-9-]` becomes `-`, and an 8-character hash of the exact `owner/repo#number` is **always** appended, truncating the readable part to fit 63 characters |
| `synchronization.mutexes` (list form) | Argo v4 removed `mutex`: `argo lint` on v4.1.4 rejects it; the list form works on v3.6+ |
| No issue title in the claim | Raw issue text broke the claim manifest on quotes; the coder reads the title itself |
| Revision notes base64-encoded | Arbitrary markdown cannot break the claim manifest |
| Deterministic Workflow names per event | GitHub redelivers webhooks; duplicates collide (`AlreadyExists`) instead of racing |
| Addon gate: an `enable_dark_factory_templates` label | Not `enable_dark_factory`, which also starts the agent-sandbox chart's own coder pool. The label goes in `<hub>/config`'s `addons` (labels), not `metadata`, and the registry entry's `selector.matchExpressions` requires both `enable_dark_factory_templates` and `enable_agent_sandbox`, as `registry/sandbox.yaml:284-288` does |

### D22. Customization now, team logic later: keeping both doors open

Teams need two kinds of control over platform steps. v1 delivers the first and is built so the second
can be added later **without changing the developer API or the platform steps**.

**1. Parameters, in v1.** Every platform step publishes a **config schema** in the catalog (D3): each
key's type, default, allowed values and description. The component validates every step's `config`
against it at render, so a typo or a wrong type fails the Application rather than a run. Schemas only
grow compatibly: adding a key is a compatible change; renaming, removing or changing a key's meaning is a
new step version (D9). §3.3 lists the starting keys — for example the coder's `instructions` (a repo file
of team conventions), holdout's `testCommand`, security-scan's `ignore` list.

Where a parameter could weaken a gate, the platform bounds it in `factoryPolicy`, per environment:

```yaml
factoryPolicy:
  stepConfig:
    platform/security-scan: {blockLevel: {atMost: high}, ignore: {requireReason: true}}
    platform/holdout:       {threshold: {atLeast: 0.8}}
```

Render enforces these bounds like every other policy rule (D7), naming the violated bound. A parameter a
team needs that a step does not have is a request for a new key — a compatible, additive change to that
step.

**2. Team logic between steps, after v1.** Teams will eventually want small pieces of their own logic
between platform steps — a script that reformats output, enforces a house rule, or prepares data for the
next step. That is the team-step version (§8 item 1), possibly with a lighter "inline script" form that
runs a team-supplied script in a platform-provided image. v1 does not build it, but every choice below
keeps it a **two-way door**:

| What a later team step or script needs | What v1 already provides |
|---|---|
| A place in the process | Steps are generic DAG tasks addressed `<tier>/<name>` (D3, D5). A team step is a new tier, rendered like any other task; a stage can mix tiers |
| A way to run untrusted code | Holdout already runs untrusted code in a claimed, credential-less sandbox driven over `exec` (D4). A team step is one more sandbox component and image in the same path |
| Its source | Holdout's code-in-over-`exec` path (D4) is generic; any sandboxed step can use it |
| Data from earlier steps, and a way to pass data on | `outputs` in the verdict and `DF_INPUTS` (§3.1) are part of the contract in v1, used by `changeset` today |
| A contract it can build against | The §3.1 contract is the same for every step, carries `DF_CONTRACT`, and is written as an ABI (D2) |
| A way to gate or not | Its verdict is posted by the platform under `dark-factory/team/<step>`; `onFail` works the same; it cannot satisfy `requiredSteps` (D7) |
| No change to the Application's shape | A team step is one more entry in `process.stages[].steps`, inside `properties`, so D20's admission allowlist is unchanged |

**What v1 must not do**, because each would close that door:

- **No hidden coupling between steps.** Platform steps must not share a pod, files, or in-memory state,
  and must not assume which step runs before or after them. Everything a step consumes arrives through
  `DF_*`, `DF_INPUTS` or GitHub.
- **No step-specific rendering.** The renderer treats every step as a task with an image, config and
  contract; a step that needed special rendering would be one a team step could never sit next to.
- **No platform step that depends on running last in a stage**, or on the order of steps within a stage,
  since a team step may be inserted anywhere.
- **The `platform/`-only rule is a v1 render rule, not part of the schema.** Lifting it later is a policy
  change, not a migration.

**Cost:** each platform step owns a schema to maintain; `factoryPolicy` gains per-step bounds; and the
`outputs` channel must stay small and documented, since a team step will rely on it.

---

## 5. Security model

| Threat | Control |
|---|---|
| Coder code reaches credentials | VM-isolated sandbox; no Kubernetes token, no IAM; only a narrow, hour-long GitHub token as a 0400 file (D15, D16) |
| Coder reaches the control plane or another factory | `df-coder-egress`: resolvers and Bifrost only among private addresses, private ranges denied, public 443 only, everything else denied (D13) |
| Another token posts a passing check with the same name | Merge and the ruleset accept only check-runs from the platform App; only the orchestrator token can create them (§3.1, D15) |
| A team runs its own code as a step | Not possible in v1: every `use:` must name a `platform/` step, checked at render (D3, D7) |
| Coder games its own tests | Hidden scenarios only holdout can reach; a judge from a different model family; fails if scenarios are missing (D17) |
| Holdout's scenarios leak | Only holdout's step pod mounts them, one repo's key; the holdout sandbox has no network, DNS included; the step proceeds only after its egress probe times out; only the judge's counts ever leave the step (D4, D13, D17) |
| Team creates arbitrary objects through its Application | Allowlist admission on CREATE, UPDATE and DELETE: only `type: dark-factory` components with `name` and `properties`; no `*Definition` kinds (D20) |
| Team bypasses admission through ArgoCD | Team syncs use AppProject impersonation as a team ServiceAccount; the exemption requires both the platform's onboarding identity and the `dark-factory-sandboxes` name (D20) |
| Team pod mounts a factory token | The team can create only its Application, which can produce only the platform's pods; the definition exposes no pod fields or image choice; the coder image is set by onboarding (D7, D20) |
| A team's own sandbox falls under, or escapes, the factory's network rules | D13 selects only pods in platform-labelled namespaces with the platform's fixed component names; teams can set neither (§3.5, D20) |
| A factory gets tokens for repos it was not onboarded for | Tokens are minted from the onboarding record, which teams cannot write; the push Role can only update that factory's own Secrets (D15) |
| A factory syncs another factory's secrets | The secrets-store prefix is derived from namespace and name, with no override (§3.4) |
| Unreviewed or failing code is merged | Merge only after human approval; `platform/merge` refuses unless every required check is green at the PR head; a missing check is a refusal |
| Platform step code is tampered with | Each step's image is digest-pinned in a cluster-scoped, platform-owned template; only a reviewed platform commit changes it; each run records its digests (D9, D10) |
| A team's process drops a required gate | Three overlapping checks: render, merge and the ruleset (D7) |
| Runaway revision loop | One iteration budget shared by `revise` and comments; the factory's own comments are filtered at the Sensor (D8) |
| Two runs for one issue | Mutex and claim keyed on owner, repo and issue number; a concurrency semaphore (D8, D21) |
| Cross-factory interference | One factory per namespace; per-namespace events and secrets; namespace-scoped Argo locks (D12, D14, D15) |

**Residual risks**

- **The ruleset is the only hard stop on self-merge** (D20). Private-repo rulesets need a paid GitHub
  plan. With a repo-level ruleset, the team's repo admins can turn it off; the factory then refuses to
  merge, but a human could still merge in the UI. An organization ruleset closes this.
- **Render-time policy covers only the component path.** Team RBAC stops teams submitting raw Workflows
  (D20), but a cluster admin can bypass it. `templateReferencing: Strict` would close this cluster-wide
  (§8).
- **A valid process can still be a weak one.** A team can compose a process that passes policy but
  verifies little, or gate on a `ci-check` that always passes. Policy sets a floor for our gates, not the
  quality of the team's.
- **The coder can leak the source it works on.** It can reach any public host on 443; v1 has no
  per-host limit (D13). An environment needing a host allowlist adds one at the VPC.
- **The App private key is the highest-value secret.** It can mint any of the App's permissions on every
  installed repo, across every factory. It lives only in a platform namespace, used only by External
  Secrets' generators (D15).

---

## 7. Validation

**Already established** (on the existing hub, not this design's shape): `mutexes` accepted and `mutex`
rejected on Argo v4.1.4; a server-side dry run on `dora-showcase` of the component's namespaced objects
(the Sandbox and ExternalSecret CRDs are absent there); and the holdout evaluator against sample scenarios
with a judge that always says yes — an honest implementation passed 4/4, a hard-coded one failed 2/4. To
be re-run in the `platform/holdout` image (D10).

**Gates owned by the implementation.** The live end-to-end run and the go/no-go checks below are run
before the implementation merges, by the implementation's author (@zjaco13), with results — commands,
cluster, Argo and agent-sandbox versions, dates — recorded in that PR. If a go/no-go fails, its fallback
applies. This design doc does not wait on them.

**Go/no-go checks**

- **`configMapKeyRef` resolves in the run's namespace** for a run of the namespaced `dark-factory-process`
  whose tasks reference cluster-scoped templates, with `argo-cluster-role` granting
  `configmaps get/list/watch` (excerpt recorded). If not, the component renders settings into
  `dark-factory-process` as literal defaults (D11).
- **Selecting factory sandboxes (§3.5).** EKS's `ClusterNetworkPolicy` accepts a namespace selector
  combined with a pod selector. If not, select on the namespace label alone; if that fails too, the
  component's `role` parameter (§3.5) is the fallback.
- **`exec` into a sandbox (D4).** Streaming a tar in, running a command and reading its output back works
  against a claimed Kata sandbox and a claimed Nitro `networkIsolated` sandbox, within the size cap.

**Tests**

- **Sandbox component (§3.5):** `secretMounts` renders a 0400 read-only Secret volume with no
  `subPath`; an overlapping `mountPath` fails render. **Token rotation, per runtime:** in a running
  claimed coder on Kata and on Nitro, the file at `/etc/secrets/gh-token` changes to the new token
  after `PushSecret` rewrites the Secret, within the kubelet's sync period plus the runtime's
  refresh; record how long it took. New `test-isolation-matrix.sh` rows render `dark-factory-sandboxes` through
  `type: sandbox` with Nitro and with Kata settings, including the holdout component's `networkIsolated`
  on Nitro only.
- **Tokens (D15):** a namespace gets tokens only for repos in its onboarding record; a repo only in the
  Application gets none and shows in status; the push store can only update that factory's four Secrets
  and cannot read the key; tokens refresh every 20 minutes and stop after offboarding; a second repo owner
  fails render. The coder token is readable at `/etc/secrets/gh-token` in the coder and appears in no
  pod's env.
- **Tenancy (D20):** in a factory namespace, admission rejects an Application with any `spec` field but
  `components` (including `workflow`, `workflow.ref`, `policies`, `sources`), any component field but
  `name`, `type` and `properties`, any `type` but `dark-factory` or one with `@version`, and any trait; any
  `*Definition` is rejected; creating, changing or deleting `dark-factory-sandboxes` is denied to every
  identity but the platform's onboarding identity — including a team Application synced through ArgoCD
  with impersonation; no property reaches a pod's spec, volumes, env sources, labels or image; a
  non-`platform/` `use:` fails render; a tag-pinned or off-registry coder image fails onboarding; the
  secrets-store prefix cannot be overridden.
- **Holdout (D4, D17):** the sandbox's DNS queries and connections time out; the step stops if its probe
  connects; only this repo's scenario file reaches the sandbox; nothing from the test run appears in the
  step's log, Argo outputs, GitHub or revision notes — only the judge's counts; a repo whose tests need a
  registry fails with a status saying so.
- **Network (D13):** both policies admitted with distinct priorities; **per runtime** (Kata on Karpenter,
  Nitro on Auto Mode), the coder resolves names through exactly the operator's resolvers, reaches Bifrost
  on 8080 and public hosts on 443, and reaches nothing else on any port — not the service, pod or VPC
  ranges, IMDS, or public hosts on other ports. On Nitro, also whether `domainNames` rules work (§8).
- **Step config (D22):** a `config` key a step's schema does not define, or of the wrong type, fails
  render naming the step and key; a value outside a `factoryPolicy.stepConfig` bound fails render naming
  the bound; a step's `outputs` reach a later stage's steps as `DF_INPUTS`; an oversized `outputs` makes the
  result unparseable and the step a `failure`.
- **Step contract:** a conformance suite with a reference step in two languages, plus adversarial cases — no
  result file, malformed JSON, non-zero exit, `success` after an internal error. A `dark-factory/*` check not
  created by the platform App must be refused by merge. The suite later becomes the team-step conformance
  test (§8).
- **Render:** CUE checks for each preset, `addSteps`, an explicit process, each `factoryPolicy` violation
  (must fail naming the rule), and a non-`platform/` `use:` or `requiredSteps` entry (must be rejected); the
  `dark-factory` component fails render clearly where the agent-sandbox operator is absent; a golden test per
  preset for stage order, steps and the checks merge requires; per-step tests against the contract, each
  starting with an empty `DF_PR_NUMBER`; `helm lint` and `argo lint` on every template; every
  `configMapKeyRef` key present in the rendered config.
- **Isolation:** `scripts/nitro/verify-isolation.sh` against a claimed coder and a claimed holdout sandbox,
  showing each has its own guest kernel.
- **Timing:** sandbox cold-boot time per runtime for holdout, to decide whether it needs a warm pool.
- **End to end:** a live run on `preset: standard` (label → sandbox → PR → steps → approval → merge), then
  one with a `ci-check` failure and `onFail: revise`.

---

## 8. Follow-ups

1. **Team-written steps — the next version.** Lets a team run its own step image in the factory, as
   `use: <team>/<name>`. It adds: the §3.1 contract published as a versioned ABI; a step registry, and later
   a `shared/` tier; team images run in claimed, credential-less sandboxes driven like holdout's (D4);
   per-step capabilities (source, egress, secrets from a team-owned prefix); `allowedRegistries` with digest
   pinning for team images; and possibly a lighter **inline script** form — a team script run in a
   platform-provided image between platform steps. D22 lists what v1 already provides for it. It must keep
   three rules: a team step holds **no credentials** and cannot post a check; it has **no merge authority**,
   because `requiredSteps` stays limited to `platform/` steps; and it runs **isolated**, like holdout (D4,
   D13). Starts once the platform steps run end to end.
2. **Shrink the reserved set** per D1, once team steps exist: `changeset` decided from a team-supplied path
   list, and holdout's evaluator as a team step given scenarios it cannot leak.
3. **Holdout dependency installs with network access**: a separate, scenario-free install sandbox with
   public egress, whose result is copied into the test sandbox over `exec` (D4, D17).
4. **Cosign verification of images**, alongside `allowedRegistries`.
5. **A warm pool for holdout**, if boot time matters.
6. **Deliver run inputs without claim env**, so the warm pools are actually used and can default above 0
   (§3.4).
7. **Move the hub factory onto the step templates**, removing the duplicated pipeline, and **port the
   chart's templates to `mutexes`** — they fail on Argo v4 today.
8. **Evaluate `templateReferencing: Strict`** on the hub's Argo controller — the only way to close the
   inline-Workflow bypass.
9. **Update `setup-secrets.sh`** for the App key, per-factory paths and holdout scenarios.
10. **Implement D10:** one image per platform step, honoring the contract, pinned by digest, with a
    build-and-publish pipeline.
11. **A status reconciler** instead of long `customStatus` expressions (D20).
12. **Per-host egress for the coder**: `domainNames` on Nitro once §7 confirms it, or a VPC firewall
    elsewhere (D13).
13. **Per-repo concurrency limits** alongside `maxConcurrentRuns` (D8).
14. **A second forge**, through the four seams in §2.
