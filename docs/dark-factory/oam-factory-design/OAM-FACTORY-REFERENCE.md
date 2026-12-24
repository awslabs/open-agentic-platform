# Dark Factory: reference

> Part of the Dark Factory design, in three documents with one set of section numbers: [Design](OAM-FACTORY-DESIGN.md) (§1–§3), [Reference](OAM-FACTORY-REFERENCE.md) (terms, §3.1–§3.4, §6, files) and [Details](OAM-FACTORY-DETAILS.md) (§3.5, §4 decisions D1–D22, §5, §7, §8).

## Terms

| Term | Meaning |
|---|---|
| **Hub** | A cluster that runs Dark Factories |
| **Factory** | One team's `dark-factory` Application and everything it creates, in its own namespace `dark-factory-<team>` |
| **Onboarding** | The platform-owned step that creates a factory's namespace, credentials and sandboxes (D20). The team cannot change what it creates |
| **Run** | One Argo Workflow processing one issue (or one revision of it) |
| **Sandbox component** | `type: sandbox`, the platform's OAM component for VM-isolated pods (Nitro or Kata). The only thing that renders a factory sandbox |
| **Coder** | The agent that writes the code, in a claimed sandbox |
| **Holdout** | Hidden test scenarios the coder never sees, run against its branch in a second, network-less sandbox (D17) |
| **Verdict** | A step's pass/fail result, posted as a GitHub check-run by the platform App (§3.1) |

## 3.1 The step contract

Every platform step is an image (D10) whose entrypoint reads environment variables and writes
one result file. In v1 this is an **internal contract**: one shape for every step, so all steps
are tested the same way and the renderer needs no per-step knowledge. It is written so it can
become the published ABI when team steps arrive (§8).

| Env in | |
|---|---|
| `DF_REPO` | `owner/name` |
| `DF_ISSUE_NUMBER` | The originating issue. With `DF_REPO`, forms the run key (D21) |
| `DF_PR_NUMBER` | Empty before `platform/code` opens the PR |
| `DF_BRANCH`, `DF_BASE_BRANCH` | `df/issue-<n>`, and the PR base |
| `DF_STEP_NAME` | This step instance's name; it names the step's check |
| `DF_CONTRACT` | The contract version (`v1`), so a step can refuse a contract it does not know |
| `DF_CONFIG` | JSON of this step's `config` from the Application, validated against the step's schema (D22) |
| `DF_INPUTS` | JSON of the `outputs` of earlier stages' steps, keyed by step name (D22) |
| `DF_RESULT` | The path to write the verdict to |

**Out — two channels, kept apart:**

- **The verdict:** one small JSON file at `$DF_RESULT`, and nothing else:

  ```json
  {"status": "success|failure|skipped", "summary": "one line, at most 256 characters",
   "outputs": {"optional": "small string values for later steps"}}
  ```

  `outputs` is optional and must keep the whole file well under 4 KB. It is the **only** way
  data passes between steps; larger data stays in GitHub (the PR, the branch) (D22).

- **The output:** whatever the step prints. Its logs are linked from the check-run, and on
  `onFail: revise` the coder gets the `summary` plus the log's tail (D8). **Holdout is the
  exception:** nothing derived from its test run reaches a log, a check-run or the coder except
  the judge's counts (D17).

The verdict travels as the step pod's termination message. Its 4 KB limit is far above a
two-field verdict. A non-zero exit with no result file is a `failure`. A result that cannot be
parsed is also a `failure`, never a partial pass — including an oversized one, because the
kubelet keeps the *last* 4096 bytes and the `status` at the start is lost.

**Who posts verdicts.** A step's own logic never posts its verdict. Its template reads
`$DF_RESULT` and posts it as a **check-run from the platform GitHub App** (D15). A check counts
as a verdict because of **which App created it**, not its name:

- `platform/merge` accepts a required `dark-factory/*` check only if its `app.id` is the
  platform App's. A same-named status from anyone else counts as missing, which is a refusal.
- The branch ruleset requires each `dark-factory/*` check **from the platform App**, so GitHub
  enforces the same rule when a human merges in the UI.
- Only the orchestrator token has `checks: write`. The other three tokens are minted without
  it, so nothing else in a factory can create a platform check.

**Where non-platform code runs.** Exactly two places, both sandboxes from the sandbox
component: the **coder**, and the **holdout sandbox** that runs the coder's tests. Neither has a
Kubernetes token, AWS credentials, the orchestrator token or the merge decision (D16). The coder
holds one narrow GitHub token, as a file (D15); the holdout sandbox holds no credential and has
no network at all (D13, D17).

## 3.2 The per-namespace contract

Steps find everything by a fixed name in the run's own namespace. The team's `dark-factory`
component creates the process and its plumbing; onboarding (D20) creates the credentials and
the sandboxes.

| Name | Kind | Created by | Purpose |
|---|---|---|---|
| `dark-factory` | ServiceAccount | Component | Workflow identity: claims sandboxes, drives holdout over `exec`, submits revision runs |
| `dark-factory-sandboxes` | Application (platform-owned) | Onboarding | Two `type: sandbox` components, below |
| `dark-factory-coder`, `dark-factory-holdout` | `type: sandbox` components (each renders its pool, template, ServiceAccount of the same name, ingress policy and card) | Onboarding | The two sandbox pools |
| `dark-factory-github-<role>` | Secret ×4 | Onboarding (empty), filled by D15 | The GitHub tokens. The orchestrator token is for **platform steps only** |
| `dark-factory-config` | ConfigMap (label `workflows.argoproj.io/configmap-type=Parameter`) | Component | Factory-wide settings (D11) |
| `dark-factory-holdout-scenarios` | Secret, optional | Component (ExternalSecret) | Hidden scenarios, one key per repo: `<owner>-<repo>.json` (D17) |
| `dark-factory-process` | WorkflowTemplate | Component | The rendered process (D5) |

**Sandboxes come from the sandbox component and nothing else.** One definition owns how a
sandbox is rendered. The factory never renders a sandbox spec of its own, and never builds a
`Sandbox` object at run time: both kinds of sandbox are **claimed** from pools, so a change to the
sandbox component reaches every factory with no edit here. Onboarding creates a
**platform-owned Application**, `dark-factory-sandboxes`, in each factory namespace, applied by
the platform's GitOps identity (D20), with two components:

| Component | Image | Settings beyond the component's defaults |
|---|---|---|
| `dark-factory-coder` | The coder image from the onboarding entry, digest-pinned from `allowedRegistries` (D7) | `mode: isolated` (the coder needs `exec`, which `confidential` denies); `service: false`; `envVarsInjection: Allowed`; `secretMounts` with the coder token at `/etc/secrets/gh-token` (§3.5); `env: [{name: BIFROST_URL, value: <D19>}]`; `warmPool` from the onboarding entry, default `0` (§3.4); `conntrackLimit` and `dnsQueriesPerSecond` where the entry sets them, Nitro classes only |
| `dark-factory-holdout` | The platform holdout test image (D10) | `mode: isolated`; `service: false`; `envVarsInjection: Allowed`; `warmPool: 0`; `networkIsolated: true` when the cluster's class is a Nitro class (onboarding reads the class and the Nitro class list from the same globals the sandbox component uses, D19) |

Both use the component's idle `command`: wait until the run's input appears, then start —
exactly how the chart's coder pool already behaves.

Everything else is the sandbox component's, unchanged: the runtime class from the cluster
secret, the render guards, scheduling, pod annotations, NetworkPolicy management, DNS policy,
pool health and the card. A Kata cluster sets `sandbox_runtime_class: kata-clh` and
`confidential_sandbox_runtime_class: none` through `<hub>/config` (`registry/agentcore.yaml:82-84`).
No team property reaches any of it; the coder image, pool size and throttles are onboarding
settings (§3.4).

**Why one Application per factory namespace, not one shared pool.** A claim must live in its
pool's namespace, and a pod can mount Secrets only from its own namespace. A shared pool would
mean one coder token for every team, every team's coder in one namespace, and every factory
able to see the others' claims. A per-namespace Application costs nothing at idle: both pools
default to zero.

**How the factory uses the sandboxes**

- **Coder.** `platform/code` claims from `dark-factory-coder`, passing the run's inputs as claim
  env on container `dark-factory-coder` (the component names the container after itself). The
  claim must not repeat a variable the component's `env` already sets, such as `BIFROST_URL`, or
  operator v0.5.1 rejects it. It sets `lifecycle.shutdownTime` — the run timeout plus a margin —
  with `shutdownPolicy: Delete`, because nothing else reaps a sandbox whose caller died. The coder
  reads its token from `/etc/secrets/gh-token`, as the chart's coder does today, re-reading it on each use (§3.5).
- **Holdout.** `platform/holdout` claims from `dark-factory-holdout` the same way, then drives it
  over `exec` (D4). `exec` runs over the sandbox's control channel, so it works even with no
  network device.

## 3.3 Platform steps

Each step follows §3.1 and posts its verdict as `dark-factory/<name>` (D7). Teams customize a
step through its `config`: each step publishes a typed, versioned schema of what a team may set,
validated at render (D22). The keys below are the starting set; adding a key is a compatible
change (D9).

| Step | Does | Config | Posts |
|---|---|---|---|
| `platform/code` | Claims a coder sandbox, runs the coder on the issue (or revision notes), which pushes `df/issue-<n>` and opens or updates the PR; releases the sandbox | `engine` (default from `coder-engine`), `instructions` (a repo path of team conventions the coder must follow), `model` | `dark-factory/code` |
| `platform/changeset` | Compares the PR's changed paths with each stage's `skipWhen` and emits which stages to skip, as `outputs` (D8) | none (reads the rendered `skipWhen` lists) | `dark-factory/changeset` |
| `platform/ci-check` | Waits, with a time limit, for a named GitHub check and copies its result; a timeout is a failure (D18) | `check`, `timeoutSeconds`, `failureSummary` (how much of the check's output to send on `revise`) | `dark-factory/ci-check-<check>` |
| `platform/holdout` | Runs the hidden scenarios against the PR head in a network-less sandbox, then has a judge score the results; fails if the repo has no scenarios (D4, D17) | `threshold`, `requireScenarios`, `judgeModel`, `judgeRuns`, `judgeQuorum`, `testCommand` | `dark-factory/holdout` |
| `platform/security-scan` | Waits for the Security Agent App's review and copies its verdict, failing at or above `blockLevel` (D16) | `blockLevel`, `waitSeconds`, `ignore` (finding IDs the team has accepted, each with a reason) | `dark-factory/security-scan` |
| `platform/approval` | Ends the run until a review arrives; passes when GitHub's `reviewDecision` is `APPROVED` at the PR head (D8, D20) | none | `dark-factory/approval` |
| `platform/merge` | Re-reads the PR head, requires a platform-App check for every rendered step and every `requiredSteps` entry, merges, closes the issue (D7) | none | none (merges) |

## 3.4 Component properties

These are the only things a team sets.

| Property | Type | Default | Config key |
|---|---|---|---|
| `repositories` | `{owner, names}` — **one owner** | required | — (one App installation per factory, D15) |
| `triggerLabel` | string | `dark-factory` | — |
| `catalogVersion` | string | `v1` | — (D9) |
| `process.preset` | string | `standard` | — (D6) |
| `process.stages` | `[{name, steps, onFail, skipWhen}]` | from preset | — |
| `process.addSteps` | map of stage → steps | `{}` | — |
| `process.approvals` | int | `1` | — (D7) |
| `process.maxIterations` | int | `3` | `max-iterations` |
| `maxConcurrentRuns` | int | `2` | `max-concurrent-runs` |
| `coder.engine` | `claude` \| `kiro` | `claude` | `coder-engine` |
| `coder.runTimeoutMinutes` | int | `30` | `run-timeout-seconds` |
| `webhook.host` | string | `ingressDomain` | — (D19) |
| `holdout.requireScenarios` | bool | `true` | — (D17) |
| `eventBus.create` | bool | `true` | — (D14) |

A step's own settings go in its `config` and reach it as `DF_CONFIG`, checked against the step's
schema at render; `factoryPolicy` can bound them (D22).

**Deliberately not team properties:**

- **Environment values** — account, region, Bifrost, runtime class — come from the platform (D19).
- **Sandbox settings** — coder image, pool size, `conntrackLimit`, `dnsQueriesPerSecond` — belong
  to the platform-owned sandboxes Application and are set in the onboarding entry (§3.2, D20).
  The coder image runs with the coder token mounted, so it must be digest-pinned from
  `allowedRegistries` (D7).
- **GitHub App installation IDs** live in the onboarding record (D15).
- **The secrets-store prefix** is derived as `<cluster>/dark-factory/<ns>/<name>`, with no
  override. External Secrets' identity is per cluster, so a settable prefix would let a team
  sync another factory's secrets into its own namespace.

**Why the coder pool defaults to 0.** The claim injects env, and operator v0.5.1 skips the warm
pool for any claim with env (`sandboxclaim_controller.go:1626-1627`). A warm member would never be
used — and on Nitro it holds a node while idle. Delivering run inputs without claim env is a
follow-up (§8).

**The `dark-factory` component itself** ships in `oam-agent-components` to every cluster, so,
like the sandbox component, it declares `workload: type: "autodetects.core.oam.dev"` and fails
render with a clear message where the agent-sandbox operator is absent (`global.sandboxOperator`,
the sandbox component's own guard).

## 6. Operations

**Platform, once per hub**

1. Register the platform GitHub App and store its private key in the platform namespace (D15).
2. Set the sandbox runtime on the cluster, as for any `type: sandbox`. Nitro needs nothing. A Kata cluster
   sets `sandbox_runtime_class: kata-clh` and `confidential_sandbox_runtime_class: none` through
   `<hub>/config` (`registry/agentcore.yaml:82-84`); `sandbox_runtime: kata` alone moves only the
   agent-sandbox chart's pool.
3. Make the platform step images pullable in the hub's account (D10).
4. In `<hub>/config`'s `addons`, set `enable_agent_sandbox` (via `sandbox.enabled`) for the operator and
   CRDs, and `enable_dark_factory_templates` for this chart (D21).
5. Set `factoryPolicy` for the environment (D7). The shipped default is production-shaped:
   `platform/security-scan` required, one approval, and no registries allowed until named.
6. Enable `enable_oam_components`, regenerate the component YAML with `platform/oam/generate.sh`, and
   **commit it**: `oam-agent-components/templates/dark-factory.yaml` is a generated, checked-in file, and
   the chart cannot register the type without it.
7. Land the sandbox component's `secretMounts` parameter (§3.5) before the first factory.

**Platform, per factory.** Add an `onboarding.factories` entry (D20), and give the team a per-team ArgoCD
AppProject with sync impersonation if it syncs through ArgoCD.

**Team, per factory**

1. Apply the Application, starting from `preset: standard`.
2. Install the platform App, and the Security Agent and DevOps Agent Apps, on each repo (or leave those
   steps out where policy allows).
3. Have an organization owner apply the D20 ruleset (or apply it at repo level where that is all the plan
   allows). Status reports anything missing.
4. Add the holdout scenarios at the paths status reports as missing. Tokens are minted, not added by hand.
5. Make each repo's test dependencies available without network — vendored, or in the holdout test image
   (D4).
6. Connect each repo to an Agent Space for the DevOps Agent. This is console work
   ([`AGENT-INSTALL.md`](../AGENT-INSTALL.md) A1–A3); the vendor offers no API for it.

**Team, for its own tooling.** Run it as a GitHub check where the team already runs CI, and add it with
`platform/ci-check` (D18).

**Changing the process.** Edit `process`; KubeVela re-renders it and the next run uses it. In-flight runs
finish on the old shape. A `factoryPolicy` violation fails at render.

**Upgrading platform steps.** A compatible fix keeps its version. An incompatible change ships as a new
version; factories move by bumping `catalogVersion` or that step's `version`, and the old template stays
until every factory has moved (D9). Changing the coder image is an edit to the factory's onboarding entry.

**Deleting a factory.** Deleting the team's Application removes what the component created:

- **In-flight runs** are deleted with their Workflows; their claims go with them, and `shutdownTime`
  reaps any sandbox left behind (§3.2).
- **Webhooks** are deregistered when the EventSource is deleted; status reports any that could not be.
- **Open `df/` PRs and branches stay open**, so work is not lost silently; their checks can no longer
  pass.

Offboarding (removing the onboarding entry) removes the namespace, the sandboxes Application and the token
objects. Tokens stop refreshing and expire within the hour. The team uninstalls the platform App from
repos no other factory uses.

## Appendix: files

Planned layout. Of these, only the chart sources, the sandbox component and `PROFILES.md` exist on `main`
today.

| Path | Role |
|---|---|
| `platform/oam/definitions/components/dark-factory.cue` | The component: per-namespace resources, `process` schema, step resolution, presets, policy checks, the rendered process |
| `gitops/addons/charts/oam-agent-components/templates/dark-factory.yaml` | Generated by `platform/oam/generate.sh`. **Checked in**; the chart cannot register the type without it |
| `platform/oam/definitions/components/sandbox.cue` | The sandbox component, used as merged plus the proposed `secretMounts` parameter (§3.5) |
| `docs/dark-factory/STEP-CONTRACT.md` | The step contract (§3.1), internal in v1, published when team steps arrive (§8) |
| `gitops/addons/charts/dark-factory-templates/` | Platform step templates (each pinning a digest), the catalog ConfigMap, the contract, `factoryPolicy`, and D13's two `ClusterNetworkPolicy` objects |
| `gitops/addons/charts/dark-factory-templates/` → `onboarding.factories` | One entry per factory. Renders the namespace, team Role, admission policy, quota, the sandboxes Application and the D15 External Secrets objects |
| `examples/dark-factory/platform-steps/` | One image per platform step, built from the chart's scripts (D10) |
| `platform/oam/examples/example-dark-factory.yaml` | Example: preset form, plus a `ci-check` on a team's own check |
| `gitops/addons/registry/sandbox.yaml` → `dark-factory-templates` | Registers the chart under its own `enable_dark_factory_templates` gate (D21) |
| `gitops/addons/charts/agent-sandbox/templates/30-networkpolicy.yaml`, `31-clusternetworkpolicy.yaml` | The hub chart's existing `role: coder` policies. They do not cover factory sandboxes (§3.5, D13) |
| `gitops/addons/charts/dark-factory/scripts/`, `holdout/evaluate.js` | Source for the platform step images, until the hub factory moves onto them (§8 item 7) |
| `docs/dark-factory/PROFILES.md` | Why there are no language profiles, and how presets differ (D6) |
