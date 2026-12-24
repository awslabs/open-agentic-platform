# Design: Dark Factories as OAM components

| | |
|---|---|
| Status | Proposed; implementation in progress |
| Components | `dark-factory` OAM component, `dark-factory-templates` platform chart |
| Depends on | The sandbox component (`type: sandbox`), plus one proposed parameter, `secretMounts` (§3.5) |
| More | [Reference](OAM-FACTORY-REFERENCE.md) — terms, contracts, properties, operations · [Details](OAM-FACTORY-DETAILS.md) — every decision in full, security, validation, follow-ups |

## 1. Summary

A **Dark Factory** turns a labelled GitHub issue into a reviewed, gated pull request. A team gets
one by applying a KubeVela `Application` that describes **its own delivery process**, built from
the platform's catalog of steps:

```yaml
apiVersion: core.oam.dev/v1beta1
kind: Application
metadata: {name: acme-factory, namespace: dark-factory-acme}
spec:
  components:
    - name: acme-factory
      type: dark-factory
      properties:
        repositories: {owner: acme, names: [api]}
        process:
          stages:
            - {name: build,  steps: [{use: platform/code}]}
            - name: verify
              steps:
                - {use: platform/holdout, config: {threshold: 0.9}}
                - {use: platform/ci-check, config: {check: "ci/contract-tests"}}
                - {use: platform/security-scan}
              onFail: revise
            - {name: review, steps: [{use: platform/approval}]}
            - {name: release, steps: [{use: platform/merge}]}
```

Teams differ on which checks gate a change, in what order, where humans approve and what happens
on failure, so **the team owns the process**. **The platform owns the steps** (customized by
typed parameters), the **merge decision**, **isolation** and per-environment **guardrails**. A
fixed pipeline shape is not a security control — anyone who can create a Workflow can bypass it —
so what holds is the merge decision and the GitHub ruleset.

**How a run works**

1. A labelled issue reaches the factory's webhook, which starts a run of the team's process.
2. `platform/code` claims a **coder sandbox**; the coder writes code, pushes a branch and opens a PR.
3. Verify steps run in parallel. `platform/holdout` runs **hidden scenarios** the coder never sees,
   in a second, network-less sandbox; `ci-check` and `security-scan` wait for external checks.
4. Each verdict is a check-run **from the platform GitHub App**. `onFail: revise` sends the coder
   back with the failure summary.
5. `platform/approval` ends the run until a human approves; approval starts a continuation run.
6. `platform/merge` re-checks every required verdict at the PR head and merges. The GitHub ruleset
   enforces the same checks, so nothing can merge around it.

## 2. Scope

**v1 builds:** the platform steps (`code`, `changeset`, `ci-check`, `holdout`, `security-scan`,
`approval`, `merge`); a `process` schema with presets, stages, `onFail` and `skipWhen`;
`factoryPolicy` guardrails; and the per-namespace factory — identities, short-lived GitHub tokens,
sandboxes, holdout scenarios, webhook trigger and status. It is **GitHub only**; a second forge
plugs in at four seams (intake, verdict posting, token minting, merge barrier).

**Not in v1:** team-written step images (the next version — v1 keeps that door open, D22);
holdout dependency installs with network access; per-host egress; forges other than GitHub;
`deploy`/promotion; auto-merge; more than one factory per namespace.

## 3. Architecture

```
       ┌──────────────────── cluster scope (platform) ─────────────────────┐
       │ PLATFORM STEPS (ClusterWorkflowTemplates, one image each)         │
       │ GUARDRAILS factoryPolicy · ClusterNetworkPolicies (coder, holdout)│
       └─────────────────────────────▲────────────────────────────────────┘
                                     │ templateRef
      ┌──────────── namespace dark-factory-acme (one per team) ───────────┐
GitHub ─webhook─► EventSource ─► Sensor ─► Workflow (rendered process)    │
      │   claim dark-factory-coder   ─► coder sandbox (token as a file)    │
      │   claim dark-factory-holdout ─► holdout sandbox (no network)       │
      │          └ code + scenarios in, results out, over exec             │
      │ SANDBOXES  type: sandbox, in a platform-owned Application          │
      └────────────────────────────────────────────────────────────────────┘
```

**The key decisions** (each in full in [Details](OAM-FACTORY-DETAILS.md)):

| | Decision |
|---|---|
| D1 | The platform owns the merge decision and the steps; teams own the process. A step stays reserved only if a team version could weaken a security control |
| D2–D3 | One env-in, result-file-out contract for every step, addressed `<tier>/<name>`; v1 has only `platform/` |
| D4 | Holdout runs in a **claimed, network-less sandbox driven over `exec`**: code and one repo's scenarios go in, only the judge's counts come out |
| D5–D8 | The process renders to a per-namespace WorkflowTemplate; presets; guardrails enforced at render, at merge and by the ruleset; one iteration budget; approval ends the run |
| D9–D11 | Platform steps are digest-pinned images versioned per step; factory settings come from a ConfigMap |
| D12 | One factory per namespace; the namespace is the tenant boundary |
| D13 | Sandbox egress is factory-owned Admin network policy — the coder gets DNS, Bifrost and public 443 only; holdout gets nothing |
| D14–D15 | Per-namespace webhooks; one platform GitHub App with four short-lived tokens, minted in the platform namespace so the App key never enters a factory |
| D16–D17 | No AWS identity in a factory; hidden scenarios reach only holdout, and nothing from the test run leaves except counts |
| D18–D19 | Teams bring their own tooling through `ci-check`; environment values come from the platform |
| D20 | Onboarding creates the namespace, tokens and sandboxes; an allowlist admission policy limits teams to `type: dark-factory`; the ruleset is checked, not assumed |
| D21–D22 | Smaller choices; typed step parameters now, team steps and scripts later, without a one-way door |

**What a team can and cannot reach.** Untrusted code runs in exactly two sandboxes, both VM-isolated
with no Kubernetes token and no AWS identity. The coder holds one narrow GitHub token that cannot
post a verdict; holdout holds nothing and has no network. Verdicts count only if the platform App
posted them. A team can create only its Application, which admission limits to the platform's
component. The full threat model is in [Details §5](OAM-FACTORY-DETAILS.md#5-security-model).

**Depends on, and still to confirm.** One proposed parameter on the sandbox component,
`secretMounts`, so the coder's token is a file rather than env (§3.5). Before the implementation
merges, its author runs the live end-to-end run and three go/no-go checks, each with a fallback:
Argo resolving settings in the run's namespace, EKS network policy selecting by namespace and pod
label, and `exec` into Kata and Nitro sandboxes (§7).
