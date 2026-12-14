# Runbook: Agent Guardrails on the test environment
Sections 1 to 6 are the Phase 0 runbook (agentgateway v1.7.0 on the old clusters, done, kept as the format model). Sections 7 to 14 are the Phase 1 runbook for a NEW cluster install. The row list and evidence are in `LIVE-PASS1-PLAN.md` and `LIVE-PASS1.md` in this folder. Nothing in Phase 1 has been run on a cluster yet.
## Phase 0 (agentgateway v1.7.0)
PR branch `feat/agent-guardrails-phase0` (worktree `.worktrees/agent-guardrails-phase0`, not pushed). Test branch `test/agent-guardrails-phase0-live` (worktree `.worktrees/agent-guardrails-phase0-live`, pushed, never merged). Evidence: `LIVE-PASS0.md` in this folder. Contexts `hub-p7` and `oap-dev-p7`.

## 1. Pre-checks
```bash
unset AWS_PROFILE
export KUBECONFIG=/tmp/pass7-hub.kc        # recreate from your clusters if it is gone
aws sts get-caller-identity --query Account --output text    # if this fails: mwinit
for c in hub-p7 oap-dev-p7; do
  kubectl --context $c get deploy -n agentgateway-system \
    -o jsonpath='{range .items[*]}{.metadata.name} {.spec.template.spec.containers[0].image}{"\n"}{end}'
  kubectl --context $c get applications -n argocd | grep agentgateway   # on the hub only
done
```
Save the current revisions before changing anything (the file holds the whole secret, keep it out of Git):
```bash
R=<region of the cluster>
aws secretsmanager get-secret-value --region $R --secret-id hub/config --query SecretString --output text > /tmp/hub-config.bak
aws secretsmanager get-secret-value --region $R --secret-id oap-dev/config --query SecretString --output text > /tmp/oap-dev-config.bak
kubectl --context hub-p7 get application agent-platform-addons -n argocd -o json > /tmp/agent-platform-addons.bak.json
```

## 2. Test branch
Branch off the PR branch. Merge in the branch the hub tracks today (so its other add-ons keep their overlays) and add the dev grants to the control-plane overlay. Push only this branch.

## 3. Repoint (three places)
1. `hub/config`: `metadata.fleetRepoRevision` and `metadata.addons_repo_revision` to the test branch (the metadata value is a JSON string inside the secret). The ExternalSecret refreshes in about a minute.
2. `oap-dev/config`: `metadata.fleetRepoRevision` to the test branch. Without this the gateway Applications fail with "cannot reference multiple revisions for the same repository".
3. Application `agent-platform-addons`: `/spec/sources/0/targetRevision` and `/spec/sources/1/helm/valuesObject/overlayRepoURLGitRevision` to the test branch. It renders the gateway ApplicationSets from `gateway.yaml`.
Then hard refresh `agent-platform-addons` and the four `agentgateway*` Applications. Expect new pods in about two minutes.

## 4. Rollback (also the cleanup)
Reverse step 3 in order: put the saved values back into `hub/config` and `oap-dev/config`, patch `agent-platform-addons` to the revision the hub tracks (pass 11 today, so both fields agree with `hub/config`), hard refresh the same Applications. The gateway returns to the version in that branch's registry. A downgrade from v1.7.0 to v1.4.1 was run and ended Synced/Healthy.

## 5. Test
Prerequisites on each cluster: `examples/mcp-servers/mcp-time-server.yaml`, `examples/mcp-servers/my-assistant.yaml`, `platform/oam/examples/example-agent-agentcore-memory.yaml` (needs namespace `agents` and Crossplane), and the dev grants (the spoke has them; the hub gets them from the test branch). `tests/live/fixtures/delegation.yaml` is applied by the suite.

The suites read one kubeconfig, so give each cluster its own with `kubectl config view --minify --flatten --context <ctx>`.
```bash
cd tests/live
export SPOKE_KUBECONFIG=<kubeconfig of the cluster under test> HUB_KUBECONFIG=<hub kubeconfig> KEYCLOAK_HOST=<host>
uv run pytest -m identity
uv run pytest -m delegation
```
If the Keycloak host is not reachable from your network (it was not here), port-forward the hub Keycloak Service and put a local TLS proxy in front that adds `X-Forwarded-Proto: https` and `X-Forwarded-Host: <public host>`; set `KEYCLOAK_HOST=localhost:<port>` and `SSL_CERT_FILE` to the proxy's cert. The spoke cannot reach the public host either, so its user-token rows fail before and after the upgrade.

## 6. Clean up
Delete `delegation-matrix`, `my-assistant`, `mcp-time-server`, `agent-with-agentcore-memory-app`, then namespace `agents`. The AgentCore Memory can take several minutes to delete.
## Phase 1 on a new install
Branch `feat/agent-guardrails-phase0` (worktree `.worktrees/agent-guardrails-phase0`, not pushed) holds groups A, B and C. The test happens on a new hub and a new spoke, not on the clusters used for Phase 0. Replace `<hub-ctx>` and `<spoke-ctx>` with the contexts of the new clusters. Account and Region come from `aws sts get-caller-identity` and the kube context. Never write them into a file in Git.
## 7. Prerequisites
| Need | Check |
|---|---|
| AWS login | `unset AWS_PROFILE; aws sts get-caller-identity --query Account --output text` (if it fails: `mwinit`) |
| Bedrock model access for the model Bifrost serves | `aws bedrock list-foundation-models --region $R --query "modelSummaries[?contains(modelId,'claude')].modelId"`; the model must be enabled for the account |
| Bedrock Guardrails permission for the person running the test | `bedrock:ListGuardrails`, `bedrock:GetGuardrail`, `bedrock:ApplyGuardrail`; check with `aws bedrock list-guardrails --region $R` |
| Cross-Region guardrail profile (Standard tier) | the chart derives `us.guardrail.v1:0` from the Region for the four US Regions and fails at render elsewhere. In another Region set `crossRegion.profileId` from the AWS cross-Region support page, or `tier: CLASSIC` where cross-Region routing is not allowed (GUIDE 3.5) |
| Quotas (Standard tier, per account and Region), read only | `aws service-quotas get-service-quota --region $R --service-code bedrock --quota-code <code>` for L-6B3D3DE4, L-5755FAB6, L-CFCAAB0E, L-9F4DB459, L-9072D6F0, L-124DCF3D. Record the values in LIVE-PASS1.md. Reading quotas does not throttle anything |
| Gateway role | created by the chart (`bedrock:ApplyGuardrail` on guardrails tagged for the cluster, Pod Identity). Rows R26 and R27 check it |
| Crossplane bedrock provider role | created by the chart (`provider-aws-bedrock` v2.9.0, its own ServiceAccount and Pod Identity role, limited to guardrails tagged for the cluster). It must create Guardrails and versions. Rows R27 and R29 check it |
| Agent image v1.8.0 in the registry the cluster pulls from | section 9 |
| Tools | `kubectl`, `aws`, `uv`, `helm`, `vela` (1.10.3 as in CI), `jq`, `awscurl` (`uvx awscurl`) for AMP queries |
**Cost estimate** (rates from the AWS pricing page: $0.15 per 1,000 text units for content filters and denied topics, $0.10 for PII, one text unit per 1,000 characters). These are planning numbers to be replaced by the measured ones in R20:
| Part | Calls | Text units per call | Guard cost |
|---|---|---|---|
| Functional rows (R01 to R15, R23, R26) | about 60 | 1 to 2 | under $0.05 |
| Latency and text-unit measurement (R19, R20), 300 calls | 300 | about 20 | about $1.50 |
| Optional quota run (R16, R17), not part of the default run | thousands, about 120 s on two clusters | 20 | about $5 to $10 |
Model tokens through Bifrost are extra and small for `max_tokens: 80`. Throttled calls are not charged for the guard.
## 8. Install and enable (new cluster)
1. Install the platform on the new hub and spoke as for any new install (`task install`, see the README). Use the test branch below for the fleet and addons revisions from the start, so no repointing is needed (compare section 3).
2. Test branch, never merged and never pushed by the agent: `git -C .worktrees/agent-guardrails-phase0 switch -c test/agent-guardrails-phase1-live` is done by the user, not the agent. On it, set:
   - `gitops/overlays/environments/<env>/enabled-addons.yaml`: `agent_guardrails: true`, with `agent_gateway`, `agent_core` and `oam_components` true for both the hub and the spoke environments. No collector change and no access-log setting is needed.
   - `gitops/overlays/environments/<env>/agent-gateway/values.yaml`: `guardrailAccess.observe.agents: [<ns>/<granted-agent>]` (the granted agent for R07).
   - the `oam-agent-components` values: `global.guardrails.requiredNamespaces: "<required-ns>=strict"` (for R03 and R04; use a namespace that exists on the cluster; with several entries escape the comma when using `--set-string`).
3. Wait for Argo: `kubectl --context <hub-ctx> get applications -n argocd | grep -E "agentgateway|agent-gateway|crossplane-agentcore|oam-agent-components|otel-collector"`. All Synced/Healthy.
4. Wait for the binder: `kubectl --context <spoke-ctx> get job,cronjob -A | grep guardrail-binder`, then confirm no policy still says `pending`: `kubectl --context <spoke-ctx> get agentgatewaypolicies -n agentgateway-system -o json | jq -r '.items[] | select(.metadata.name|endswith("-guard")) | .metadata.name, .spec.backend.ai.promptGuard.request[0].bedrockGuardrails.identifier'`.
5. Prerequisites for the identity and delegation suites on each cluster are the same as section 5.
## 9. Image build and push (gate: before any guarded call)
Gate: v1.8.0 must be pushed and `global.agentImage` set to it before any guarded call can succeed. The chart default stays at v1.7.0, which sends no token on model calls, so a guarded agent on v1.7.0 gets 401. Do not enable the flag on an agent first, and set `global.agentImage` for the test cluster after the push.
```bash
cd applications/strands-agent-base
R=<region of the registry>; ACCT=$(aws sts get-caller-identity --query Account --output text)
aws ecr get-login-password --region $R | docker login --username AWS --password-stdin $ACCT.dkr.ecr.$R.amazonaws.com
aws ecr describe-repositories --region $R --repository-names strands-agent >/dev/null 2>&1 || aws ecr create-repository --region $R --repository-name strands-agent
./build.sh push          # AMD64 build, tag from pyproject.toml (1.8.0), as in the README ECR section
aws ecr describe-images --region $R --repository-name strands-agent --image-ids imageTag=v1.8.0 --query 'imageDetails[0].imagePushedAt'
```
Check that the repository, the tag and the `global.agentImage` value agree. If the cluster pulls from another registry, follow `applications/strands-agent-base/README.md`.
## 10. Run the tests
```bash
cd tests/live
export SPOKE_KUBECONFIG=<kubeconfig of the spoke> HUB_KUBECONFIG=<hub kubeconfig> KEYCLOAK_HOST=<host>
export GUARDRAILS_OBSERVE_AGENT=<ns>/<granted-agent> GUARDRAILS_REQUIRED_NS=<required-ns> GUARDRAILS_REQUIRED_MIN=strict
export GUARDRAILS_PUBLIC_HOST=<agents public host>     # for R23
# G7 and G8 read the proxy metrics Service (agentgateway-proxy-metrics, port 15020); override with
# GUARDRAILS_METRICS_SERVICE and GUARDRAILS_METRICS_PORT if the chart values differ.
uv run pytest -m guardrails -v 2>&1 | tee <evidence>/pytest-guardrails.txt
GUARDRAILS_PRESERVE_TOKEN_CHECK=1 uv run pytest -m guardrails -k G11 -s   # R28, needs a Bifrost that logs the bearer
GUARDRAILS_FAULT_INJECTION=1 uv run pytest -m guardrails -k F1 -s    # R14, after the rest passed
uv run pytest -m identity ; uv run pytest -m delegation               # R24, R25, on hub and spoke
```
The suites read one kubeconfig, so make one per cluster with `kubectl config view --minify --flatten --context <ctx>`.
## 11. Gate: the optional quota run
R16 and R17 are not part of the default run. They raise the guardrail request rate until Bedrock throttles. The Bedrock Guardrails quota is per account and Region, so this throttles every user of the account, not only the test clusters. Never run them in a shared account. Do not run them until the user has approved in writing, in the conversation, all of: the account ID (a dedicated one), the Region, a start time and duration (planned: 5 minutes), and the cost ceiling. Stop at once on request. Record the approval text in LIVE-PASS1.md.
## 12. Rollback
Set `agent_guardrails: false` on the test branch for each environment and let Argo sync. Delete the test Applications (`gr-*`, `guardrails live test`) and the namespace used for the required-namespace rows. Existing Bedrock guardrails stay until the `Guardrail` objects are deleted: `kubectl --context <spoke-ctx> delete guardrails.bedrock.aws.upbound.io -l <cluster tag label>` after listing them first. Confirm with `aws bedrock list-guardrails --region $R`. If F1 left a policy pointing at `gr00000000000`, `kubectl annotate` a hard refresh of the gateway Application, or rerun the binder Job.
## 13. Clean up
Remove the test branch from the fleet configuration, delete the two `gr-deny-*` and `gr-allow-*` MCP Applications and any `gr-a*` agent Applications, delete the clusters if they are temporary, and keep the evidence folder.

### 13.1 VPC Block Public Access exclusions (remove at cleanup)
The test account (`****2816`, `us-west-2`) has VPC Block Public Access in `block-ingress` mode, which drops inbound internet traffic to the internet-facing hub ALB before security groups apply. The block mode was not changed. Two subnet-level exclusions (`allow-bidirectional`) were created on 2026-12-14 at 16:42Z for the two ALB subnets, tagged `purpose=oap-guardrails-test-alb` and `remove-at=cleanup`. The public endpoint answered from 16:43Z, after which `jwt-auth-policy` attached by itself on both clusters (LIVE-PASS3.md).

| Exclusion | Subnet | Mode |
|---|---|---|
| `vpcbpa-exclude-0010ddfc9380314b5` | `subnet-08624199f697cf52d` | `allow-bidirectional` |
| `vpcbpa-exclude-05354b687f86541b5` | `subnet-0c770d402887c96c8` | `allow-bidirectional` |

Remove them when the public endpoint is no longer needed (the test is over, or before `task destroy`). Nothing else depends on them after that:
```bash
R=us-west-2
for id in vpcbpa-exclude-0010ddfc9380314b5 vpcbpa-exclude-05354b687f86541b5; do
  aws ec2 delete-vpc-block-public-access-exclusion --region $R --exclusion-id $id
done
# confirm: state goes to delete-complete, then the list is empty
aws ec2 describe-vpc-block-public-access-exclusions --region $R --max-results 50 \
  --query 'VpcBlockPublicAccessExclusions[].[ExclusionId,State]' --output text
aws ec2 describe-vpc-block-public-access-options --region $R --query 'VpcBlockPublicAccessOptions.InternetGatewayBlockMode'   # still block-ingress
```
To recreate one: `aws ec2 create-vpc-block-public-access-exclusion --region $R --subnet-id <subnet> --internet-gateway-exclusion-mode allow-bidirectional --tag-specifications 'ResourceType=vpc-block-public-access-exclusion,Tags=[{Key=purpose,Value=oap-guardrails-test-alb},{Key=remove-at,Value=cleanup}]'`. After removal the ALB is unreachable from the internet again, so R23 to R25 user-token rows need the exclusions back. Status at 2026-12-14 21:41Z (end of the workflow): both exclusions still exist (create-complete), mode `block-ingress`. Not removed. Removing a security-control exception is the safe direction, but the user decides when.
## 14. Stop and ask
Ask before: the quota run, any change that costs more than the ceiling in the plan, anything that touches an existing (non-test) cluster, a push, or a PR.
