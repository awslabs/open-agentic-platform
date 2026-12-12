# Install result: agent guardrails test environment (pass 1)
Verdict: the install finished, but the guardrail objects never became Ready. Rows R26, R27 and R29 fail. Rows R01 onward were not run. R16 and R17 were not run. Nothing created by the install was changed.
Checks ran at 2026-12-09T21:21Z to 21:40Z. Account is `****2816`, Region `us-west-2`.

## Timeline (UTC)
| Time | Event |
|---|---|
| 2026-12-09 20:04:42 | `task install` started (PID 35213) |
| about 20:46 | Last write to `install.log`. Total about 42 min, hub bootstrap 2107 s |
| 20:11 to 20:35 | Hub EKS cluster created (EKS createdAt 15:11 local) and `oap-dev` created 15:35 local (20:35Z) |
| 21:21 to 21:40 | Verification (this step) |
Both EKS clusters are ACTIVE on Kubernetes 1.37.

## Versions
| Item | Hub | oap-dev |
|---|---|---|
| agentgateway controller | v1.7.0 | v1.7.0 |
| agentgateway proxy | v1.7.0 | v1.7.0 (my first check missed it; corrected, see findings) |
| provider-aws-bedrock | v2.9.0, Installed and Healthy | not installed (the chart installs it on the hub only) |
| Crossplane provider family | v2.7.0 | v2.7.0 |
| `strands-agent` | `v1.8.0` from the test account ECR in every rendered `oam-agent-components` Application | same |
Image index digest `sha256:05d61980b6b21e58f970abcd47ea4ed73515ace7d3cc1c8c18cd8809ecb26011`, pushed 2026-12-09 19:03:54Z (matches the runbook). No agent pod runs yet, so the pull from ECR is not exercised.
Repo: test branch `test/agent-guardrails-phase1-live` head `4dedd7ee` (three test-only commits on the feature branch `feat/agent-guardrails-phase0` at `0826a219`). `origin/main` is `9483a5b3`.

## Argo health (hub, 86 apps; 78 Synced and Healthy)
`oap-dev` has no Argo of its own: its apps run on the hub (`*-oap-dev`).
| App | Sync | Health | Compared with earlier notes |
|---|---|---|---|
| argo-workflows-hub | Synced | Degraded | Not in the LIVE-PASS6/7 notes. Last sync Succeeded. Cause not found |
| backstage-hub | Synced | Degraded | Seen before (PASS6 lists it as Degraded or OutOfSync) |
| cluster-addons | Synced | Degraded | Seen before (PASS6 and PASS7). No unhealthy child found |
| crossplane-agentcore-hub | OutOfSync | Degraded | New. Sync fails and retries (attempt 9). OutOfSync: AgentCoreBrowser, CodeInterpreter, Memory and their Compositions |
| agent-gateway-hub | OutOfSync | Healthy | New |
| agent-gateway-oap-dev | OutOfSync | Healthy | New. Sync fails and retries (attempt 8). OutOfSync includes the `guardrail-binder` ConfigMap and ServiceAccount, the proxy metrics Service and the AgentgatewayBackends. |
| bifrost-oap-dev | OutOfSync | Healthy | New |
| crossplane-agentcore-oap-dev | OutOfSync | Healthy | New |
The OutOfSync apps are core to this test (agent gateway, agentcore). I did not find the sync error text for them. Files: `evidence/pass1/environment/argo-apps-hub.txt`.

## Rows R26, R27, R29
| Row | Result | Evidence |
|---|---|---|
| R29 | FAIL. Three `Guardrail` objects (`hub-observe`, `hub-standard`, `hub-strict`) have SYNCED False and READY empty. No `GuardrailVersion` exists. `aws bedrock list-guardrails` returns none | `guardrail-condition.txt` |
| R26 | FAIL. `llm-standard-guard` still holds `identifier: pending` and `version: pending`. The `guardrail-binder` job fails (two Failed, one Running) | `commands-guardrails.sh` |
| R27 | FAIL at the first step. The `CreateGuardrail` call never happened, so there is no tagged or untagged create to compare. CloudTrail lookup did not return in time and was not retried |  |
Root cause (found, not fixed). The provider's first call is `GetGuardrail` on a placeholder name (`xpstubguardrail0`) that does not exist. The role `hub-bedrock-provider-role` allows `GetGuardrail` only when the resource carries the tag `platform.gitops.io/cluster=hub`. For a name that does not exist, AWS returns AccessDenied instead of not-found, so the provider reports a 403 and never reaches `CreateGuardrail`. A fix changes an IAM policy (an unconditioned `GetGuardrail` or a different tag scheme). That is a product and security decision, so I stopped. I did not open a pull request and did not edit IAM.

## ALB check
Passed for the internet-facing ALB. `k8s-platform-afe3b38032` (internet-facing) admits TCP 443 from `<operator IP>/32` and from the hub NAT address `44.252.143.11/32` only. Nothing is open to 0.0.0.0/0 on it. `k8s-agentgat-agentgat-f728b6dfb9` is scheme internal, and its own security group allows TCP 8080 from 0.0.0.0/0. That is reachable only inside the VPC, but decide whether you want it narrowed. Files: `alb-security-groups.txt`.

## Kubeconfig and contexts
| Cluster | File | Context |
|---|---|---|
| hub | `~/.kube/hub-guardrails.kc` (created now, mode 600) | `hub` |
| oap-dev | `~/.kube/oap-dev-guardrails.kc` (created now, mode 600) | `oap-dev` |
The `oap-dev` context in `~/.kube/config` points to a stale endpoint (no such host), so use the new file. The `otel-obs-*` contexts there are from earlier runs. For the test suites: `export HUB_KUBECONFIG=~/.kube/hub-guardrails.kc SPOKE_KUBECONFIG=~/.kube/oap-dev-guardrails.kc`. Passwords for Keycloak and ArgoCD were not read or printed.

## Costs to watch
Two EKS clusters plus their nodes, one internet-facing and one internal ALB, NAT gateway, AMP and Grafana workspaces, and the guardrail binder retrying every 15 minutes (no Bedrock charge until guardrails exist). The earlier `otel-obs-*` clusters in the kubeconfig may still be running from earlier passes; I did not check. Do not start R16 and R17 (quota run) without approval naming account and window.

## Run next
1. Decide how to fix the `GetGuardrail` 403 (options above). Then wait for the Guardrail objects, the GuardrailVersions and the binder to turn READY, and confirm the policies hold real ids (R26, R27, R29).
2. Find why `agent-gateway-*`, `crossplane-agentcore-*` and `bifrost-oap-dev` fail to sync (`kubectl --kubeconfig ~/.kube/hub-guardrails.kc -n argocd get application <name> -o yaml`, read `status.operationState`).
3. After that, follow `LIVE-PASS1-PLAN.md` from R01. Runbook section 6 order.

## Correction
`oap-dev` does have the agentgateway proxy (`agentgateway-proxy` v1.7.0, 1/1 Running, Gateway Programmed=True). My first version check printed only the controller and I wrongly reported no proxy. The earlier line about `agent-gateway-oap-dev` explaining a missing proxy is withdrawn.

## Root causes of the unhealthy apps (read-only, 2026-12-09 about 23:55Z to 00:05Z)
Nothing was edited, synced, restarted or deleted. `evidence/pass1/environment/` holds the base data.

| App | Root cause | Caused by our branch? |
|---|---|---|
| crossplane-agentcore-hub, crossplane-agentcore-oap-dev | Sync retries (attempt 24 and 23) fail on the Guardrail resources: `observe failed: read resource request failed: setting Amazon Bedrock Guardrail ("xpstubguardrail0"): operation error Bedrock: GetGuardrail, https response error StatusCode: 403, ... AccessDeniedException: User: arn:aws:sts::****2816:assumed-role/<cluster>-bedrock-provider-role/... is not authorized to perform: bedrock:GetGuardrail on resource: arn:aws:bedrock:us-west-2:****2816:guardrail/xpstubguardrail0 because no identity-based policy allows the bedrock:GetGuardrail action`. The same on `oap-dev-*` and `hub-*` Guardrails (three each) | Yes. The guardrail chart and its IAM role are the Phase 0/1 feature work. Pre-existing apps are not involved |
| agent-gateway-hub, agent-gateway-oap-dev | Sync phase stays Running: `waiting for completion of hook batch/Job/guardrail-binder` (PostSync hook, retry 6 and 11). The app stays OutOfSync only on the three `HTTPRoute` objects `llm-observe`, `llm-standard`, `llm-strict` plus the unfinished hook. All other resources are Synced and the app is Healthy | Yes, consequence of the 403 above. The hook never finishes while guardrails are not Ready |
| guardrail-binder (hub and oap-dev) | Only the guardrail wait. Pod log: `profile observe not bound: Guardrail oap-dev-observe not Ready and Synced` (same for standard and strict). No other error | Same 403. It is the only failure, so fixing the 403 should unblock it, not proven |
| bifrost-oap-dev | Last sync Succeeded. OutOfSync only on `ServiceAccount`, `Role` and `RoleBinding` named `bifrost-admin-init` in ns `bifrost`. Cause of the drift not read | Probably not. Nothing in our changes touches Bifrost. Not confirmed |
| argo-workflows-hub, backstage-hub, cluster-addons | Last sync Succeeded. No child resource reports unhealthy, so the Degraded status has no visible cause. PASS6 and PASS7 recorded `cluster-addons` and `backstage-hub` the same way | Pre-existing for `cluster-addons` and `backstage-hub`. `argo-workflows-hub` is not in the earlier notes, but it syncs from appmod `feat/alb-inbound-cidrs`, not from our branch. Cause unknown |

## Other findings on oap-dev
1. Keycloak JWKS fetch times out. The controller logs, retry 607: `error fetching jwks ... https://idp.<domain>:443/keycloak/realms/platform/protocol/openid-connect/certs: dial tcp <ip>:443: i/o timeout`. As a result the `jwt-auth-policy` is not applied (`jwks keyset ... isn't available`). Likely cause: the internet-facing ALB admits only `<operator IP>/32` and the hub NAT `44.252.143.11/32`. The `oap-dev` NAT `35.155.194.130/32` is not on the list, so oap-dev pods cannot reach Keycloak through the public host. Inference, not tested (testing needs a pod exec or a change). This will break every JWT-dependent row (R07, R08, R24, R25) on oap-dev. The hub reaches it through its own NAT.
2. `service/agentgateway-proxy` on oap-dev is type LoadBalancer and has `EXTERNAL-IP <pending>` for 150 min. Event: `FailedBuildModel ... DescribeLoadBalancers, get identity: get credentials: failed to refresh cached credentials, no EC2 IMDS role found`. The AWS Load Balancer Controller on oap-dev has no AWS credentials. Not caused by us as far as I can tell (Service type comes from the chart). No load balancer is created, which is also the safe outcome. I did not check whether the hub has the same issue (hub ingress hosts resolve, so its controller works).
3. Kyverno warns (audit) on the agentgateway controller and proxy: `policy restrict-seccomp-strict/check-seccomp-strict fail: ... Use of custom Seccomp profiles is disallowed`. Warning only, pods run.

## Proposed fixes (not applied)
| # | Fix | Scope |
|---|---|---|
| 1 | Make `GetGuardrail` work for a name that does not exist yet. Option A: add an unconditioned `bedrock:GetGuardrail` (read-only) statement to `<cluster>-bedrock-provider-role`. Option B: let the chart add a resource-name-scoped statement for the placeholder name. Option C: tag-based condition kept, but accept the 403 by setting an initial external-name the provider does not probe (provider behavior, needs upstream check) | Feature branch `feat/agent-guardrails-phase0` (the role is created by the chart or composition). For this test only, an IAM change by hand in the account would be install-only, but it would not survive `task destroy` and does not test the product |
| 2 | Add the oap-dev NAT `/32` to `ingressInboundCidrs` and re-apply the appmod ingress annotation | Install-only: `config.local.yaml` (untracked) plus a re-sync, or an extra annotation on the test branch. The appmod branch only needs a change if the install should add spoke NATs automatically |
| 3 | Give the AWS Load Balancer Controller on oap-dev its pod identity, or set the oap-dev proxy Service to ClusterIP | Install-only if via the test branch values; otherwise a pre-existing platform issue |
| 4 | After fix 1, check that the three HTTPRoutes sync and that the binder writes ids. If the HTTPRoutes stay OutOfSync, read the diff in the Argo UI (cause not read yet) | none yet |
| 5 | Bifrost, argo-workflows, backstage, cluster-addons: no action for this test. Compare again after fix 1 | none |
No fix was applied. I need your decision on fix 1 and fix 2 before the test can continue.
