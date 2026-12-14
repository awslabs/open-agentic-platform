# Merge of origin/main (47e5ccfe) into the guardrails branches

## Heads
- Feature branch feat/agent-guardrails-phase0: bd0fd9fa (merge commit 3df0e178, then bd0fd9fa syncs applications/agent-evaluation/uv.lock to pyproject 0.3.1, which main bumped without the lock). Pushed fast-forward from 6b1edfde.
- Test branch test/agent-guardrails-phase1-live: merge commit of the feature branch on top of local 6f6b4e26 (clean, no conflicts). Head recorded in the final report; pushed fast-forward from 485da738.

## Conflict resolution
Taskfile.yml only, two hunks. Kept both sides in each: INGRESS_INBOUND_CIDRS, INGRESS_INBOUND_PREFIX_LISTS, then FLEET_SPOKES as vars; the same order for the platform:configure forwarding. Each key renders only when set.

## Checks (on the feature merge)
- `task --dry platform:configure`: ingressInboundCidrs, ingressInboundPrefixLists and fleetSpokes render when set, absent when unset.
- scripts/test-platform-clone.sh: 5 of 5 pass.
- applications/agent-evaluation: 617 passed. applications/strands-agent-base (no integration): 207 passed.
- platform/oam/generate.sh: no drift. helm lint clean: agent-gateway, crossplane-agentcore, oam-agent-components, agent-evaluation, otel-collector.

## agent-evaluation image
- Chart 0.2.2 resolves <account>.dkr.ecr.<region>.amazonaws.com/agent-evaluation:0.2.4 (registry override in observability.yaml). The repository did not exist in the test account (****2816, us-west-2), so it was created (scanOnPush on) and the image built with applications/agent-evaluation/build.sh, multi-arch linux/amd64 + linux/arm64.
- Tags 0.3.1 (build.sh default, pyproject version) and 0.2.4 (the tag the registry renders) point at one index, digest sha256:197137a4474863b2bb8ebba1724df43f3dee4de4808b0c73cc7c8cc2bc274d30.
- Finding for main: the registry pins image tag 0.2.4 while build.sh, values.yaml and pyproject say 0.3.1. The comment in the registry says they move in lockstep. Not changed here.
- The addon is not enabled on hub or oap-dev (no enable label on the cluster secrets, no pods in the agent-evaluation namespace), so the push does not start the reconciler by itself.

## Correction
Commit 485da738 says "22 pass"; the correct count is 21. Pushed history is not rewritten.

## 4dedd7ee (oap-prod exclusion) and fleetSpokes
4dedd7ee deletes the oap-prod fleet member files and kro-clusters trigger json in git. Reverting it on the live test branch would add oap-prod to the running fleet, so it stays. config.local.yaml was not changed. For a future install, set fleetSpokes: [oap-dev] in config.local.yaml instead of carrying 4dedd7ee (never merge 4dedd7ee).
