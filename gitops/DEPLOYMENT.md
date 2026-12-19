# Agent Platform GitOps Deployment Guide

Deploy the AI agent platform on an EKS cluster using the ArgoCD EKS Capability.

## What Gets Deployed

| Wave | Addon | Source | Namespace |
|------|-------|--------|-----------|
| 3 | litellm (LLM gateway) | Local chart | litellm |
| 4 | crossplane-agentcore | Local chart | crossplane-system |
| 5 | langfuse (LLM tracing + PostgreSQL) | Local chart | langfuse |
| 5 | jaeger (distributed tracing) | Helm: `jaegertracing/jaeger:3.4.1` | jaeger |
| 5 | otel-collector | Local chart | otel |
| 5 | prometheus-operator-crds | Helm: `prometheus-community/prometheus-operator-crds:28.0.1` | monitoring |
| 5 | bifrost (AI gateway) | Helm: `maximhq/bifrost:2.1.16` | bifrost |
| 5 | oam-agent-components (KubeVela ComponentDefinitions) | Local chart | vela-system |
| 7 | gateway-api-crds | Local chart (Job) | agentgateway-system |
| 7 | agentgateway-crds | OCI: `cr.agentgateway.dev/charts/agentgateway-crds:v1.4.1` | agentgateway-system |
| 8 | agentgateway (control plane) | OCI: `cr.agentgateway.dev/charts/agentgateway:v1.4.1` | agentgateway-system |
| 9 | agent-gateway (Gateway + Policies) | Local chart | agent-core-infra |

### AgentCore via Crossplane (wave 4)

The `crossplane-agentcore` chart provisions Bedrock AgentCore resources using Crossplane compositions:

- **Provider**: `provider-aws-bedrockagentcore` (v2.5.3) with its own Pod Identity
- **XRDs**: `AgentCoreMemory`, `AgentCoreBrowser`, `AgentCoreCodeInterpreter`
- **Compositions**: Pipeline mode using `function-patch-and-transform`
- **Claims**: Create Memory, Browser, and Code Interpreter with cluster-unique names (`{clusterName}_{projectName}_{type}`)

Prerequisites: Crossplane must be installed with `provider-family-aws`, `provider-aws-iam`, and `provider-aws-eks` (provided by appmod-blueprints or installed separately).

### Langfuse blob storage (wave 5)

Langfuse stores its event blobs in a real S3 bucket, created by the **ACK S3
controller**. The chart (`templates/s3-blob-store.yaml`) renders one
`S3BucketApp` instance (`kro.run/v1alpha1`) of appmod-blueprints'
`s3bucketapp.kro.run` RGD
(`gitops/addons/charts/kro/resource-groups/manifests/rg-s3-bucket-app.yaml`),
and kro renders the ACK `Bucket` and its `IAMRoleSelector` from it. That RGD
must be installed on the hub: appmod-blueprints #1383 (which adds it) is a hard
prerequisite on the hub's appmod revision, not only a merge order. Without it the
`s3bucketapps.kro.run` CRD does not exist, the apply of the instance at wave -4
fails, and Argo CD stops the langfuse sync at that wave. No later wave is applied:
on a fresh install the Langfuse Deployments are never created and Langfuse does
not start; an existing install receives no chart update. `SkipDryRunOnMissingResource`
only keeps the dry run from failing; it does not let the later waves through. The
sync retries, so a fresh hub converges once kro has processed the RGD. The IAM role and the Pod Identity associations use
Crossplane, as everywhere else in this chart; only the bucket uses ACK, because
the platform does not install `provider-aws-s3`.

**Which controller serves the Bucket.** On these hubs ACK runs as the **EKS managed
capability**, not as the in-cluster open-source controllers: `rg-eks.yaml` declares
`kind: Capability` / `name: ack` / `type: ACK`, and every `ack_*` flag in
`gitops/overlays/environments/control-plane/enabled-addons.yaml` is `false`
(`ack_iam`, `ack_eks`, `ack_ec2`, `ack_ecr`, `ack_s3`, `ack_dynamodb`, `ack_efs`)
while spokes are nonetheless provisioned by ACK. So the
`buckets.s3.services.k8s.aws` CRD comes from the capability, and **`ack_s3` should
stay `false`** — enabling it would install a second, self-managed S3 controller on
top of the capability, and appmod creates no Pod Identity association for it.

**The prerequisite is an IAM one, and the chart ships it.** On hubs built by the
kro/ACK provider (`rg-eks`), the capability role is
`<cluster-name>-ack-capability-role` (named after the cluster in appmod `rg-eks.yaml`,
not after the resource prefix). It is scoped, not empty: on a control-plane hub it
carries `AssumeWorkloadRoles` (`sts:AssumeRole` on `<resourcePrefix>-cluster-mgmt-*`),
`ManageIRSARoles` and `SelfManageHub`, but no per-service data-plane permission such
as S3. ACK assumes a `cluster-mgmt` role only in a namespace an `IAMRoleSelector`
covers. The hub's `multi_acct` selectors cover the hub's own namespace, not
`langfuse`, so the S3BucketApp RGD creates one more:
`<namespace>-langfuse-blob-store-s3app`, mapping the `s3.services.k8s.aws` Bucket
kind in the Langfuse namespace, and only this instance's Bucket (by the label
`s3bucketapp.kro.run/instance=langfuse-blob-store`), to
`arn:aws:iam::<accountId>:role/<resourcePrefix>-cluster-mgmt-s3`.
The cluster providers create that role with `AmazonS3FullAccess`. The account id comes
from the cluster secret's `aws_account_id` annotation. The RGD writes the `aws`
partition, so on an `aws-cn` or `aws-us-gov` hub the managed mode fails the render;
use `s3.manageBucket: false` there. On an `rg-eks` hub, without the selector ACK falls
back to the capability role and `CreateBucket` is denied, the same failure the
overlay documents for `ec2:CreateVpc` on spoke namespaces. On a `kind-crossplane` hub
the capability role is `<hub>-ACKCapabilityRole`, which assumes `cluster-mgmt-*`
through its `ack-assume-role` inline policy; the same selector works there.

Do not fix a denial by granting S3 to the capability role: it is shared by every
cluster in the fleet, and it is itself a kro/ACK-managed role, so an imperative
`put-role-policy` is reconciled away.

**Permission boundary.** The selector's label narrows which Bucket CRs ACK routes
to `<resourcePrefix>-cluster-mgmt-s3`; it does not narrow that role, which is the
cluster provider's account-level S3 management role rather than one scoped to
this bucket. Least privilege for the Langfuse namespace therefore also depends on
Kubernetes RBAC: keep create, update and delete on `buckets.s3.services.k8s.aws`
and `s3bucketapps.kro.run`
in that namespace, and on the cluster-scoped `IAMRoleSelector` kind, with Argo CD
and platform operators, as for any other ACK resource on the hub. A
bucket-scoped management role would remove that dependency; it belongs in the
cluster providers, which own the `cluster-mgmt-*` roles, not in this chart. The
pods themselves never use that role: they run with the bucket-scoped Pod
Identity role described in the chart.

**Health.** Argo CD has health checks for `*.services.k8s.aws/*` and
`*.aws.upbound.io/*` (appmod `gitops/addons/configs/argo-cd/values.yaml`, and the
upstream built-ins on the managed Argo CD capability), but none for kro
instances. The chart applies the `S3BucketApp`, not the Bucket, so the instance
reads Healthy as soon as it is applied and does not hold the Deployments' sync
wave while kro and ACK create the bucket; uploads fail until the bucket exists.
A denied or Terminal create shows on the kro-rendered Bucket, which Argo CD
lists as a child of the instance. Confirm with
`kubectl -n <langfuse-namespace> get s3bucketapp` and
`kubectl -n <langfuse-namespace> describe bucket` rather than the Application's
colour.

**Bucket name.** Unless `s3.bucket` is set, the name is
`<resourcePrefix>-<clusterName>-langfuse-<accountId>-<region>` (the prefix is not
repeated when the cluster name already starts with it). S3 names are global, so
the account id and the Region are what let every account and Region run the same
prefix and cluster name. The render fails when the result exceeds 63 characters,
which leaves 26 characters for `<resourcePrefix>-<clusterName>` with the longest
Region names, and when the pods' IAM role name would exceed 64.

#### Reinstalling or adopting a bucket

With the `retain` deletion policy (the default, and always with an explicit
`s3.bucket`), the S3BucketApp sets `adoptionPolicy: adopt-or-create`, and the RGD
renders `services.k8s.aws/adoption-policy: adopt-or-create` and
`adoption-fields: {"name":"<bucket>"}` on the Bucket. When a bucket of that name already
exists, ACK takes it over instead of setting `ACK.Terminal` with the message
`Resource already exists`. With `retainOnDelete: false` the chart sets
`create-only` instead, because the RGD forces `retain` under any adoption
policy; an existing bucket of the derived name then goes `ACK.Terminal`. Two
cases need adoption:

- **a reinstall after the default retain**: removing the addon kept the bucket,
  and re-enabling it derives the same name;
- **an explicit `s3.bucket`** naming a bucket created elsewhere.

The annotation is honoured only where the ACK controller runs with the
`ResourceAdoption` feature gate. On the managed capability that gate is not
yours to set (see `docs/dark-factory/FLOW-D-ENABLEMENT.md`), so check the result
rather than assume it:

```bash
kubectl -n <langfuse-namespace> get buckets.s3.services.k8s.aws \
  -o custom-columns='NAME:.spec.name,ADOPTED:.status.conditions[?(@.type=="ACK.Adopted")].status,SYNCED:.status.conditions[?(@.type=="ACK.ResourceSynced")].status,TERMINAL:.status.conditions[?(@.type=="ACK.Terminal")].message'
```

If the TERMINAL column reads `Resource already exists`, adoption is not
available there. The pods start anyway (the S3BucketApp does not hold the sync
wave, see "Health"), and their uploads fail until this is resolved. Either export the old bucket's objects and delete it, so the
next sync creates it, or set `s3.bucket` to a new, unused name.

What adoption does to the bucket: ACK reconciles it to the chart's spec, which
removes that bucket's policy, lifecycle, tagging, CORS and encryption
configuration. With an explicit `s3.bucket` the chart forces the `retain`
deletion policy, so it never deletes a bucket it did not create.
The explicit bucket must be in `global.awsRegion`. Adoption finds the name with
ListBuckets, which lists the buckets of every Region of the account, so a bucket
of that name in another Region is found. The controller then calls the
`global.awsRegion` endpoint for it, S3 answers `PermanentRedirect`, and the CR
stays `ACK.Terminal` without being adopted.

#### Using an existing bucket without ACK

To keep an existing bucket's configuration, do not let ACK adopt it. Set
`s3.manageBucket: false`. The chart then renders no Bucket CR and no
`IAMRoleSelector`, so ACK never reconciles the bucket and leaves its policy,
encryption (SSE-KMS included), lifecycle, tags and CORS as they are. The chart
uses only the bucket name: in `langfuse-config`, and in the pods' bucket-scoped
Pod Identity role, which is rendered as in the managed mode. The name is
`s3.bucket` if set, otherwise the derived name, which is how a bucket retained by
an earlier install is reused unchanged.

The chart checks none of the following, so the operator does:

- the bucket exists in `global.awsRegion` (otherwise uploads fail at runtime,
  typically as `NoSuchBucket` or `PermanentRedirect` in the worker log);
- its bucket policy does not deny the role `<base>-langfuse-s3-role`, and a
  KMS key policy, if any, lets that role use the key (`kms:GenerateDataKey`,
  `kms:Decrypt`), since the chart's role grants S3 object actions only;
- nothing in the chart deletes it: `retainOnDelete` has no effect in this mode,
  and `task langfuse:empty-blob-store` refuses (it finds no Bucket CR).

**Switching a live install from the managed mode to `false`.** The switch stops
rendering the S3BucketApp, but only a prune removes it from the cluster; kro
then deletes the Bucket CR and its `IAMRoleSelector`. The bucket is unmanaged
only once the Bucket CR is
gone: while it exists, ACK keeps reconciling the bucket to its spec. Deleting the
CR is safe only under the `retain` deletion policy, which removes it with no AWS
call. Under `delete` (`retainOnDelete: false`, no `s3.bucket`), ACK calls
`DeleteBucket`, which fails on a non-empty bucket but succeeds on an empty one.
In `false` mode the chart renders no Bucket CR to carry the annotation, so
`retain` has to be live on the CR before the switch:

1. Read the live policy:

   ```bash
   kubectl -n <langfuse-namespace> get buckets.s3.services.k8s.aws \
     -o custom-columns='NAME:.spec.name,POLICY:.metadata.annotations.services\.k8s\.aws/deletion-policy'
   ```

   If POLICY is not `retain`, set `s3.retainOnDelete: true` in git (keeping
   `manageBucket: true`), sync, and read it again. Go on only when it reads
   `retain`.
2. Set `s3.manageBucket: false` in git and sync. A hub whose Application
   prunes (this repo's `_defaults.yaml`) deletes the S3BucketApp in that sync,
   and kro deletes the Bucket CR and the `IAMRoleSelector`. A hub that
   overrides prune to `false` (see "Upgrading an existing install") keeps the
   instance; it shows the Application OutOfSync, and the Bucket CR is still
   reconciled. Prune it once:

   ```bash
   argocd app sync <langfuse-application> --prune
   ```

3. Check that all three are gone before treating the bucket as unmanaged:

   ```bash
   kubectl -n <langfuse-namespace> get s3bucketapps.kro.run
   kubectl -n <langfuse-namespace> get buckets.s3.services.k8s.aws
   kubectl get iamroleselectors.services.k8s.aws <langfuse-namespace>-langfuse-blob-store-s3app --ignore-not-found
   ```

   All must print nothing (`No resources found` for the first two). A Bucket CR
   still listed with a `deletionTimestamp` waits on its ACK finalizer; it is
   still managed until the controller releases it.

**Configuration the chart does not set.** The Bucket the RGD renders sets only
the name, placement, the four public-access flags and an empty tag set. ACK resets every other field it
manages to the spec on each reconcile, on the chart's own bucket as well as an
adopted one: encryption (S3 then applies its default SSE-S3), versioning, the
bucket policy, lifecycle rules and tags. Set any of these out of band and they do
not survive. In particular there is no lifecycle expiry, so blob storage grows
until objects are deleted; the former MinIO volume capped it at 10Gi. If you
need retention limits, an `aws:SecureTransport` policy or KMS encryption, they
have to be added to the Bucket spec in the chart.

#### Upgrading an existing install

Replacing the former in-cluster MinIO removes the `langfuse-minio` StatefulSet
and Service from the chart. This repo's `gitops/addons/registry/_defaults.yaml`
sets `automated.prune: true`, so Argo CD deletes them on the next sync. A hub that
overrides prune to `false` (appmod's own default) keeps them running: prune them once
with

```bash
argocd app sync <langfuse-application> --prune
```

which prunes for that operation only. Either way, two objects stay behind, because
neither is owned by the Application any more:

- the StatefulSet's volume (`persistentvolumeclaim/minio-data-langfuse-minio-0`),
  created from `volumeClaimTemplates`, whose default retention is Retain — it
  keeps billing as a 10Gi EBS volume until deleted by hand;
- the last PostSync hook Job `langfuse-minio-init`.

```bash
kubectl -n <langfuse-namespace> delete pvc minio-data-langfuse-minio-0
kubectl -n <langfuse-namespace> delete job langfuse-minio-init --ignore-not-found
```

Event blobs already in MinIO are **not** migrated to S3. Traces ingested before
the upgrade keep their metadata, but the blobs they point at are discarded with
the volume, so delete the PVC only once you accept losing them.

**The application Secret is renamed.** The pods now read `langfuse-app-secrets`.
The former `langfuse-secrets` held the MinIO access key, secret key and root
password, written through `stringData`; under ServerSideApply, keys dropped that
way are not reliably removed from the live Secret, and a static key left in a
Secret the pods load with `envFrom` would take precedence over Pod Identity. A
new name means the pods never read the old keys. The old Secret is no longer
referenced; with prune it is deleted on sync, otherwise delete it once:

```bash
kubectl -n <langfuse-namespace> delete secret langfuse-secrets --ignore-not-found
```

**Events in flight at the switch.** The worker processes ingestion jobs queued in
Redis, and each job names an object key in the bucket the worker is configured
with. Jobs queued before the sync point at MinIO; after it the worker looks for
them in S3 and those events are lost. To keep them:

1. stop the trace senders for the duration (for example, disable the OTel
   Collector's Langfuse export, or the agents' tracing), so nothing new is queued;
2. keep the worker running and wait until every ingestion queue is empty, read
   from the queue counters, not from the worker log. A quiet log proves nothing:
   a failed job is retried with exponential backoff, and while it waits it sits
   in the `delayed` set with nothing logged. Langfuse counts a queue as
   `waiting` (BullMQ `wait` plus `paused`), `active` and `delayed`
   (`worker/src/features/queue-metrics-runner/index.ts` in Langfuse 4.72.0,
   `collectDepth`); `prioritized` is included below for the same reason. The
   queues that carry object keys are `ingestion-queue`,
   `secondary-ingestion-queue`, `otel-ingestion-queue` and
   `secondary-otel-ingestion-queue`, each possibly sharded as `<queue>-<n>`.
   This chart's Redis has no password and sets no `REDIS_KEY_PREFIX`, so BullMQ
   keys are `bull:<queue>:<state>`:

   ```bash
   kubectl -n <langfuse-namespace> exec deploy/langfuse-redis -- sh -c '
     K=$(redis-cli --scan --pattern "bull:*ingestion-queue*") ||
       { echo "key scan failed; NOT drained" >&2; exit 1; }
     Q=$(printf "%s\n" "$K" | cut -d: -f2 | sort -u)
     [ -n "$Q" ] || { echo "no ingestion queue keys found: check REDIS_KEY_PREFIX"; exit 1; }
     n() {
       v=$(redis-cli "$@") || v=
       case "$v" in ""|*[!0-9]*)
         echo "read failed: redis-cli $* -> ${v:-<no output>}; NOT drained" >&2; exit 1;; esac
       echo "$v"
     }
     T=0
     for q in $Q; do
       w=$(n llen "bull:$q:wait") || exit 1;   p=$(n llen "bull:$q:paused") || exit 1
       r=$(n zcard "bull:$q:prioritized") || exit 1
       a=$(n llen "bull:$q:active") || exit 1; d=$(n zcard "bull:$q:delayed") || exit 1
       echo "$q waiting=$((w+p)) prioritized=$r active=$a delayed=$d"
       T=$((T+w+p+r+a+d))
     done
     echo "pending=$T"'
   ```

   Switch only when `pending=0`, and read it twice a few seconds apart: a job
   moves from `delayed` back to `wait` when its backoff expires, so one zero
   between two moves is not a drain. "No ingestion queue keys found" is not an
   empty queue: the worker creates its queue keys when it starts, so it means
   the scan is looking in the wrong place. Nor is `key scan failed` or
   `read failed ... NOT drained`: the check stops, with no `pending` line, when
   the key scan exits non-zero (it may have printed only some of the queues
   first) or as soon as one counter read returns anything but a number, so
   rerun it until every read succeeds. Jobs in `failed` have exhausted
   their retries and are not processed again; their events are already lost;
3. sync the Langfuse Application, then re-enable the senders;
4. send one trace and confirm it in the Langfuse UI, with its input and output,
   before deleting the MinIO PVC above.

On a workshop or test hub, where earlier traces do not matter, skip steps 1-2.

#### Upgrading from the directly managed Bucket to the S3BucketApp

The previous revision of this chart rendered the ACK `Bucket` itself, and its
own `IAMRoleSelector`. This revision renders an `S3BucketApp` instead, and kro
renders the Bucket from it. Both Buckets carry the **same name in the same
namespace** (the bucket name, `metadata.name` = `spec.name`), so the upgrade is a
handoff of one live object from Argo CD to kro, not a replacement. The order of
the two writers is not fixed: Argo CD decides to prune the old Bucket when the
sync starts, because the new render no longer contains it, while kro takes the
object over asynchronously, after the instance is applied. A procedure must
therefore be safe whichever happens first.

What happens when the old Bucket CR is pruned depends only on the
`services.k8s.aws/deletion-policy` annotation live on it at that moment:

- `retain`: the CR is removed with no AWS call, and the bucket and its objects
  stay. kro then recreates the Bucket under the instance, which with
  `adopt-or-create` adopts the bucket, but only where the ACK controller honours
  the `ResourceAdoption` feature gate (see "Reinstalling or adopting a bucket").
  Where it does not, the recreated CR goes `ACK.Terminal` with
  `Resource already exists` and uploads fail until that is resolved.
- `delete` (the previous revision with `s3.retainOnDelete: false` and no
  `s3.bucket`), or no annotation, which ACK reads as `delete`: ACK calls
  `DeleteBucket`. On an empty bucket the call succeeds and the bucket is gone; on
  a non-empty one it fails, and the CR stays in Deleting on its finalizer, so kro
  cannot recreate it and the instance never becomes ready.

So the bucket is protected by `retain` on the live CR **before** the upgrade sync,
and the recreate is avoided by keeping Argo CD from pruning the old CR at all.
That guard has to live in git: the langfuse Application self-heals
(`selfHeal: true` in `_defaults.yaml`), and the previous revision renders
`argocd.argoproj.io/sync-options` on the Bucket itself, so a hand-written
`Prune=false` annotation is written back to the rendered value within seconds.
The procedure therefore turns automatic prune off for the langfuse Application
for the duration of the handoff, and prunes only once kro owns the Bucket.

The steps assume Argo CD's annotation tracking (`argocd.argoproj.io/tracking-id`),
the default from Argo CD 3.x. With label tracking the old
`app.kubernetes.io/instance` label stays on the Bucket and a later prune removes
the CR; do not run this procedure on such a hub without adapting step 4.

1. **Make the live policy `retain`, on the previous revision.** Read it:

   ```bash
   kubectl -n <langfuse-namespace> get buckets.s3.services.k8s.aws \
     -o custom-columns='NAME:.metadata.name,POLICY:.metadata.annotations.services\.k8s\.aws/deletion-policy'
   ```

   If POLICY is anything but `retain` (`delete`, or `<none>`), set
   `s3.retainOnDelete: true` in git **while still on the previous chart
   revision**, sync, and read it again. Go on only when it reads `retain`. Do not
   annotate the CR by hand: the annotation is in the rendered manifest, so
   self-heal writes the rendered value back. An explicit `s3.bucket` already
   renders `retain`.
2. **Turn automatic prune off in git, still on the previous revision.** Add a
   `syncPolicy` to the `langfuse` entry in `gitops/addons/registry/observability.yaml`.
   The appset-chart takes an addon's `syncPolicy` instead of the `_defaults.yaml`
   one, as a whole block (see the `kata-nodepool` note in `sandbox.yaml`), so the
   override repeats every default and changes only `prune`:

   ```yaml
   langfuse:
     # Temporary, for the Bucket handoff: remove after step 4 passes.
     syncPolicy:
       automated:
         selfHeal: true
         allowEmpty: true
         prune: false
       retry:
         limit: -1
         backoff:
           duration: 5s
           factor: 2
           maxDuration: 10m
       syncOptions:
         - CreateNamespace=true
         - ServerSideApply=true
   ```

   Sync the bootstrap Application that renders the addon ApplicationSets
   (`agent-platform-addons`), and check that the langfuse Application took it
   before going on:

   ```bash
   kubectl -n argocd get applications.argoproj.io <langfuse-application> -o json \
     | jq -r '.spec.syncPolicy.automated.prune // false'
   ```

   Expect `false`. Argo CD up to 3.3 omits a false `prune` from the
   Application, which the `// false` reads as `false`; `true` means the override
   has not reached the Application yet. A hub that already runs with prune off needs no change here.
   Annotating the Bucket with `argocd.argoproj.io/sync-options=Prune=false` is no
   substitute: it holds only where self-heal is off.
3. **Upgrade, then prune the old selector once kro owns the Bucket.** Three
   operations, in this order:
   1. Move the hub to this revision and let it sync.
      This revision does not carry the step 2 override: move to a commit that
      contains both this revision and the override (merge this revision into the
      branch that holds it), not to the upstream ref itself. Both coordinates move to that commit:
      `OAP_REVISION`, from which the registry files are read, and
      `addons_repo_revision`, from which the chart is read. Rerun the step 2
      check before the sync. With prune off the sync applies the `S3BucketApp`
      and prunes nothing: the old Bucket and the previous revision's
      `IAMRoleSelector` `<langfuse-namespace>-langfuse-s3` stay.
   2. Wait until the tracking-id check of step 4 passes: kro has applied its
      Bucket template onto the existing object, with its label
      `s3bucketapp.kro.run/instance` and the instance's tracking-id.
   3. Prune the old selector, and only it:

      ```bash
      argocd app sync <langfuse-application> --prune \
        --resource services.k8s.aws:IAMRoleSelector:<langfuse-namespace>-langfuse-s3
      ```

      `--resource` limits the sync, and its prune, to that one cluster-scoped
      object. Do not drop it: on a hub that already ran with prune off, other
      objects can be waiting for a prune, such as the former `langfuse-minio`
      StatefulSet and Service and the `langfuse-secrets` Secret (see "Upgrading
      an existing install"), and an application-wide prune would delete them
      before their own steps are done.

   Between 2 and 3 two selectors match the Bucket (the old one by the
   `app.kubernetes.io/component` label, kro's
   `<langfuse-namespace>-langfuse-blob-store-s3app` by its instance label), and
   ACK is expected not to reconcile a resource two selectors claim (appmod #813). The Bucket
   then shows no sync until the old selector is gone; nothing changes in AWS.
   After the prune ACK routes it through kro's selector. If it briefly falls back
   to the capability role, whose S3 calls are denied, the Bucket shows the denial
   and still nothing changes in AWS. Keep 3 right after 2 so that window is short.
4. **Check that kro owns the Bucket** before treating the upgrade as done. First
   the tracking-id, which must equal the one of the `S3BucketApp` (kro copies the
   instance's value onto the Bucket):

   ```bash
   kubectl -n <langfuse-namespace> get s3bucketapps.kro.run langfuse-blob-store \
     -o jsonpath='{.metadata.annotations.argocd\.argoproj\.io/tracking-id}{"\n"}'
   kubectl -n <langfuse-namespace> get buckets.s3.services.k8s.aws <bucket-name> \
     -o jsonpath='{.metadata.annotations.argocd\.argoproj\.io/tracking-id}{"\n"}'
   ```

   The two lines must be identical, and name the `S3BucketApp`, not
   `s3.services.k8s.aws/Bucket`. Then the rest:

   ```bash
   kubectl -n <langfuse-namespace> get buckets.s3.services.k8s.aws <bucket-name> \
     -o jsonpath='{.metadata.labels.s3bucketapp\.kro\.run/instance}{"\t"}{.metadata.ownerReferences[?(@.kind=="S3BucketApp")].name}{"\t"}{.metadata.annotations.services\.k8s\.aws/deletion-policy}{"\t"}{.status.conditions[?(@.type=="ACK.ResourceSynced")].status}{"\n"}'
   ```

   Expect `langfuse-blob-store	langfuse-blob-store	retain	True`, and the CR's
   `creationTimestamp` unchanged from before the upgrade (a newer one means it was
   deleted and recreated; check adoption as in "Reinstalling or adopting a
   bucket"). Also check that the Langfuse Application no longer lists the Bucket
   as requiring pruning. kro's takeover of an object another field manager
   applied is the expected behaviour, not one this repo has verified on a
   cluster: if the tracking-id stays the Bucket's own, the old CR is still Argo
   CD's, so keep prune off and do not run step 3.3.
5. **Restore automatic prune** by removing the step 2 override, only after step 4
   passes and once Argo CD's prune list holds nothing you still need. Read it
   first:

   ```bash
   argocd app get <langfuse-application> --refresh -o json \
     | jq -r '.status.resources[] | select(.requiresPruning) | "\(.group // ""):\(.kind):\(.namespace // "")/\(.name)"'
   ```

   With prune back on, the next sync deletes every object listed. It must list
   neither the Bucket nor the `S3BucketApp`; if it lists the Bucket, kro does not
   own it yet, so go back to step 4. If it lists the former `langfuse-minio`
   StatefulSet or Service or `langfuse-secrets`, finish "Upgrading an existing
   install" (the drain of "Events in flight at the switch" first) before
   restoring prune, or delete them there by hand. Restore prune once the list is
   empty or holds only objects you mean to delete.

Only after step 5 is it safe to set `s3.retainOnDelete: false` again, if you want
`delete` on removal. With this revision that also renders `create-only`, which
changes nothing for a Bucket that already exists and is synced.

`scripts/test-langfuse-bucket-handoff.sh` pins the offline half of this: that the
two revisions render the same name, that step 1 yields `retain` on both sides
for every values set, and that a `delete` policy at the handoff is reported as
unsafe. It also renders the MinIO-era revision, so the objects a prune-off hub
can still hold pending (the old selector, the Bucket, `langfuse-minio`,
`langfuse-secrets`) are known, and checks that the `--resource` of step 3.3
matches the old selector and nothing else. It does not run Argo CD, kro or ACK:
steps 2 to 5 (the prune guard, the selector order and kro's takeover) are
otherwise only checked as text in this section.

#### Removing Langfuse and tearing down the hub

**Bucket encryption is reset on every create.** Right after `CreateBucket`, the
ACK S3 controller calls `DeleteBucketEncryption`, because the chart sets no
encryption and ACK resets every field the spec leaves unset. On a bucket the chart
creates this changes nothing: S3 applies its default SSE-S3 (`AES256`) encryption,
which is what the bucket reports afterwards. On an **adopted** bucket (`s3.bucket`
set) that uses SSE-KMS, the same call removes the KMS default encryption: the
bucket falls back to SSE-S3, and new objects are no longer encrypted with your key.
Objects already written keep their encryption. Do not adopt a KMS-encrypted bucket
unless that fallback is acceptable; use it with `s3.manageBucket: false` instead
(see "Using an existing bucket without ACK").

**`retain` protects the bucket from the addon, not from an account sweep.** With
the default `retainOnDelete: true`, removing the Langfuse Application (or the
whole hub) deletes the Bucket CR without any AWS call, and the bucket and its
objects stay in the account. That is all the deletion policy controls. A teardown
that deletes AWS resources by name prefix, outside Kubernetes, ignores it. The
PEEKS workshop CloudFormation teardown runs such a sweep: its on-delete CodeBuild
step deletes every bucket in the Region whose name starts with `<resourcePrefix>-`
and that no CloudFormation stack owns, objects included. That covers
`<resourcePrefix>-<clusterName>-langfuse-<accountId>-<region>`, and also an
**adopted** bucket (`s3.bucket`) whose name carries the prefix, even though the
chart forces `retain` on it: name an adopted bucket you want to keep without the
prefix.
On a PEEKS environment, traces therefore survive turning the addon off, but not
the stack deletion. Export what you want to keep (for example
`aws s3 sync s3://<bucket> <local-dir>`) before deleting the stack.

### OAM Agent Components (wave 5)

The `oam-agent-components` chart registers KubeVela ComponentDefinitions for declaratively deploying agents and MCP servers:

- **`agent`** — A2A agent with blue-green deployment via Argo Rollouts and pluggable memory backends
- **`mcp-server`** — MCP server with blue-green deployment and AgentGateway registration
- **`agentcore-memory`** — Bedrock AgentCore Memory provisioned via the `crossplane-agentcore` Composition

Prerequisite: KubeVela must be installed (provided by appmod-blueprints `kubevela` addon at sync wave 3).

## Deployment via appmod-blueprints

When deployed through the [appmod-blueprints](https://github.com/aws-samples/appmod-blueprints) platform, the `enable_agent_platform` label is set declaratively via `gitops/overlays/environments/<env>/enabled-addons.yaml` in this repo. The platform's fleet-secrets mechanism reads these overlays and applies the label to cluster secrets automatically — no manual labeling required.

## Standalone Deployment

### Prerequisites

- EKS cluster with ArgoCD EKS Capability active
- ArgoCD Capability Role with `AmazonEKSClusterAdminPolicy` on the local cluster
- Local cluster registered in ArgoCD using its EKS ARN
- `kubectl` and `aws` CLI configured
- Crossplane installed with `provider-aws-bedrockagentcore` (for AgentCore resources)
- KubeVela installed (for OAM components)

### Pod Identity (EKS Auto Mode)

LiteLLM needs Bedrock access. Create an IAM role with Pod Identity:

```bash
CLUSTER_NAME="<your-cluster>"
REGION="<your-region>"
ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)

aws iam create-role --role-name ${CLUSTER_NAME}-LiteLLMBedrockRole \
  --assume-role-policy-document '{
    "Version": "2012-10-17",
    "Statement": [{
      "Effect": "Allow",
      "Principal": {"Service": "pods.eks.amazonaws.com"},
      "Action": ["sts:AssumeRole", "sts:TagSession"]
    }]
  }'

aws iam put-role-policy --role-name ${CLUSTER_NAME}-LiteLLMBedrockRole --policy-name BedrockInvoke \
  --policy-document '{
    "Version": "2012-10-17",
    "Statement": [{
      "Effect": "Allow",
      "Action": ["bedrock:InvokeModel", "bedrock:InvokeModelWithResponseStream"],
      "Resource": ["arn:aws:bedrock:*::foundation-model/*",
                    "arn:aws:bedrock:*:'${ACCOUNT_ID}':inference-profile/*"]
    }]
  }'

aws eks create-pod-identity-association \
  --cluster-name $CLUSTER_NAME --region $REGION \
  --namespace litellm --service-account litellm \
  --role-arn arn:aws:iam::${ACCOUNT_ID}:role/${CLUSTER_NAME}-LiteLLMBedrockRole
```

### Deploy

The `appset-chart` generator (sourced from the platform repo, appmod-blueprints — **not** vendored here) generates one ApplicationSet per addon from this repo's `gitops/addons/registry/` files. Deploy it as a multi-source ArgoCD Application.

> **The canonical, maintained copy is [`gitops/bootstrap/agent-platform-app.yaml`](bootstrap/agent-platform-app.yaml)** — a template whose repo coordinates are injected with `envsubst` by `task agentic:bootstrap` (or `scripts/bootstrap.sh`). Prefer that file over the illustrative YAML below: **add new `registry/*.yaml` entries there**, since a hand-maintained duplicate drifts (this block was missing `registry/sandbox.yaml` until it was spotted, which silently omitted every agent-sandbox addon).

```yaml
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: agent-platform-addons
  namespace: argocd
spec:
  project: default
  sources:
    - ref: values
      repoURL: https://github.com/aws-samples/sample-open-agentic-platform.git
      targetRevision: main
    # Source B — the generator chart, pulled from the PLATFORM repo (reference model).
    - repoURL: https://github.com/aws-samples/appmod-blueprints.git
      path: platform-charts/appset-chart
      targetRevision: main
      helm:
        releaseName: agent-platform-addons
        ignoreMissingValueFiles: true
        # Registry files (from THIS repo via $values) supply _defaults + addon entries.
        valueFiles:
          - $values/gitops/addons/registry/_defaults.yaml
          - $values/gitops/addons/registry/gateway.yaml
          - $values/gitops/addons/registry/observability.yaml
          - $values/gitops/addons/registry/agentcore.yaml
          - $values/gitops/addons/registry/sandbox.yaml
        valuesObject:
          # Umbrella gate only; per-addon enable_<addon> selectors (useSelectors:true
          # from _defaults) govern placement. Do NOT re-set repoURLGitBasePath here.
          globalSelectors:
            enable_agent_platform: "true"
  destination:
    namespace: argocd
    name: "<REGISTERED_CLUSTER_NAME>"
  syncPolicy:
    automated:
      selfHeal: true
      prune: true
    syncOptions:
      - CreateNamespace=true
      - ServerSideApply=true
```

The hub cluster secret must have `enable_agent_platform: "true"` label for the generated ApplicationSets to match. This label is set declaratively by the fleet-secret chart, which reads `enabledAddons.agent_platform: true` from `gitops/overlays/environments/<env>/enabled-addons.yaml` in this repo. To disable the agentic platform on a specific environment, set `agent_platform: false` in the corresponding overlay.

## How the Agent Platform Works

### Path 1: Agent A2A (direct chat, no auth for internal access)

```
┌──────────┐     ┌───────────────────┐     ┌─────────────┐     ┌─────────┐
│  Client  │────▶│  Agent Pod        │────▶│   LiteLLM   │────▶│ Bedrock │
│  (curl/  │ A2A │  deployed via     │     │  (proxy via │     │  (LLM)  │
│   UI)    │     │  OAM Application  │     │  Pod ID)    │     │         │
└──────────┘     └───────────────────┘     └─────────────┘     └─────────┘
```

1. Client sends JSON-RPC `message/send` to the agent's Service (port 8083)
2. Agent (deployed as a KubeVela `agent` ComponentDefinition + Argo Rollout) handles the A2A protocol
3. Agent calls LiteLLM (OpenAI-compatible) which routes to Bedrock via Pod Identity
4. For tool-using agents, the agent calls MCP servers via the AgentGateway

### Path 2: Authenticated MCP via AgentGateway + KeyCloak

```
┌──────────┐  1.Get Token  ┌──────────────┐
│  Client  │──────────────▶│  KeyCloak    │
│          │◀──────────────│  (platform   │
│          │   JWT Token   │   realm)     │
└────┬─────┘               └──────────────┘
     │
     │ 2. MCP request + JWT
     ▼
┌──────────────────┐  3. Validate JWT   ┌──────────────┐
│  AgentGateway    │───────────────────▶│  KeyCloak    │
│  Proxy (:8080)   │   (JWKS fetch)     │  (JWKS)      │
│  - JWT validation│◀───────────────────│              │
│  - Group authz   │                    └──────────────┘
└────────┬─────────┘
         │ 4. Forward (if in "admin" group)
         ▼
┌─────────────────────────────────────┐
│  MCP Servers (code/browser/memory)  │
└─────────────────────────────────────┘
```

### Testing

```bash
# Chat with an agent (A2A, no auth) — assumes agent deployed in 'default' namespace
kubectl run chat --rm -i --restart=Never --image=curlimages/curl -n default -- \
  -s -X POST http://<agent-name>-stable.default.svc.cluster.local/ \
  -H "Content-Type: application/json" \
  -d '{"jsonrpc":"2.0","id":1,"method":"message/send","params":{"message":{"role":"user","messageId":"msg-1","parts":[{"type":"text","text":"Hello"}]}}}'

# Get JWT from KeyCloak and test AgentGateway
TOKEN=$(curl -s -X POST "https://<DOMAIN>/keycloak/realms/platform/protocol/openid-connect/token" \
  -d "grant_type=password&client_id=mcp-client&username=user1&password=<PASSWORD>" | jq -r .access_token)

curl -N http://agentgateway-proxy.agentgateway-system.svc.cluster.local:8080/sse \
  -H "Authorization: Bearer $TOKEN"
```

## EKS ArgoCD Capability Notes

- Custom Lua health checks are not supported
- Sync timeout is fixed at 120 seconds
- Git cache refreshes every 3-10 minutes
- Cluster secrets must use EKS ARNs, not `kubernetes.default.svc`
- Pod Identity (not IRSA) for AWS credentials on EKS Auto Mode
- Duplicate cluster secrets with the same ARN are rejected

## Troubleshooting

| Symptom | Cause | Fix |
|---|---|---|
| LiteLLM "Unable to locate credentials" | Missing Pod Identity | Create Pod Identity association, restart LiteLLM |
| LiteLLM "model version has reached end of life" | Outdated model IDs | Update to `us.anthropic.*` inference profiles in litellm chart |
| ApplicationSet "map has no entry" | Cluster secret missing annotations | Use `useSelectors: false` with `globalSelectors` |
| langfuse ApplicationSet "map has no entry for key \"hub_cluster_name\"" (blocks all agentic addons — parent `agent-platform-addons` app retries forever and never applies later sync-wave ApplicationSets) | langfuse `secretManagerKey` referenced a non-existent `hub_cluster_name` annotation | Template must use `aws_cluster_name` (the per-cluster annotation set by the fleet-secret chart), not `hub_cluster_name`. Fixed in the langfuse entry of `gitops/addons/registry/observability.yaml`. The `<cluster>/keycloak-clients` Secrets Manager secret must also exist. |
| Gateway API CRDs Job fails | No outbound internet or image pull issue | Verify NAT gateway, check `bitnami/kubectl:latest` availability |
| AgentGateway proxy not starting | Missing Gateway API CRDs or JWKS fetch failure | Verify CRDs installed, check KeyCloak reachability |
| JWT validation fails | Wrong issuer URL | Ensure issuer matches `iss` claim (`https://<domain>/keycloak/realms/platform`) |
| OAM Application stuck "no matches for kind ComponentDefinition" | KubeVela not installed | Install kubevela addon (platform side); verify `oam-agent-components` synced |
| ArgoCD reverts manual changes | selfHeal enabled | Push changes to git instead of patching directly |
