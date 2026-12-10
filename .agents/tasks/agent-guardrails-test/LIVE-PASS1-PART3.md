# Live pass 1, part 3: other sync causes

Account `****2816`, region from `config.local.yaml`. IPs are masked.

## (a) agent-gateway-hub, agent-gateway-oap-dev
- Cause: the binder hook finished after part 2. The apps stayed OutOfSync only on the HTTPRoutes `llm-observe`, `llm-standard` and `llm-strict`. The API server defaults `backendRefs[].weight` to 1, and the chart did not set it.
- Fix: test-branch commit `18765b40` sets `weight: 1` in `guardrail-routes.yaml`. It is not on the feature branch yet.
- Result: both apps are Synced and Healthy.

## (b) oap-dev JWKS fetch from Keycloak
- Done: added the oap-dev NAT /32 to `metadata.alb_inbound_cidrs` in the hub `<hub>/config` secret. This is the same value the install seeds from `ingressInboundCidrs`. The ALB security group on 443 now holds the operator /32, the hub NAT /32 and the oap-dev NAT /32. It has no 0.0.0.0/0 inbound rule.
- Still failing: the JWKS fetch still times out. The operator host and a hub pod also time out on TCP 443 to the ALB.
- Root cause: the account has VPC Block Public Access `block-ingress` in this region. It was set on 2026-11-19 by an Epoxy security mitigation. Inbound internet traffic to the internet-facing ALB is dropped before the security group applies. Exclusions are allowed, and none exists.
- Same cause: `argo-server` (SSO, waits for OIDC) and `backstage` (init `wait-for-oidc-discovery`, attempt 4000+) are not ready, so `argo-workflows-hub` and `backstage-hub` are Degraded.
- Not done: a BPA exclusion turns off a security control. It needs your decision.
- Open follow-up: the install should add the spoke NAT to the ALB allowlist.

## (c) oap-dev LoadBalancer pending (LB controller has no credentials)
- Root cause (appmod product bug): `rg-eks.yaml` writes `hub_cluster_name: "<resourcePrefix>-hub"` onto the spoke cluster secret. This install has hub `clusterName: hub` with prefix `peeks`, so the spoke gets `peeks-hub`. No cluster has that name.
- Effect: the `ack-pod-identities` ApplicationSet (destinationHub) fails with "no clusters with this name: peeks-hub". No `ack-pod-identities-oap-dev` app exists, so oap-dev has no Pod Identity association for `aws-load-balancer-controller-sa`.
- Proposed fix (appmod): add a `hubClusterName` schema field to the EksCluster and EksclusterWithVpc RGDs, defaulting to `<resourcePrefix>-hub`. `clusters-kro` would pass the hub's `aws_cluster_name`.
- Install-only alternative: reinstall with hub `clusterName` equal to `<resourcePrefix>-hub`.

## (d) Other apps
- bifrost-oap-dev: now Synced and Healthy. The drift cleared on its own.
- cluster-addons: Degraded because its child ApplicationSet `ack-pod-identities` has an error. Same cause as (c).
- argo-workflows-hub, backstage-hub: same cause as (b).

## Argo after the fixes (86 apps; the 36 oap-dev apps run on the hub)
| App | Sync | Health |
|---|---|---|
| argo-workflows-hub | Synced | Degraded |
| backstage-hub | Synced | Degraded |
| cluster-addons | Synced | Degraded |
| every other hub and oap-dev app (83) | Synced | Healthy |
