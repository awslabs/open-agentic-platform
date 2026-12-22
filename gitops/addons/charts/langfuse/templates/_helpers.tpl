{{/*
Resource prefix for this deployment (e.g. "peeks"), sourced from the
cluster-secret resource_prefix annotation via the registry entry's
valuesObject.global.resourcePrefix.

Fail the render if it is unset/empty rather than silently producing an
identifier like "-hub/langfuse-otel": that bogus path would make the OTEL
Secrets Manager seed and every ExternalSecret that reads it resolve the wrong
(or a cross-event-colliding) secret. Helm's `required` treats an empty string
as missing, so an absent annotation is caught here.
*/}}
{{- define "langfuse.resourcePrefix" -}}
{{- required "langfuse: global.resourcePrefix must be set (from the cluster-secret resource_prefix annotation); refusing to render a secret path like \"-hub/langfuse-otel\"" .Values.global.resourcePrefix -}}
{{- end -}}

{{/*
Name of the S3 bucket for Langfuse event upload (#186).

An explicit .Values.s3.bucket wins, so an existing bucket can be adopted.
Otherwise the name is DERIVED, never defaulted to a fixed string:

  <base>-langfuse-<accountId>-<region>

where <base> is langfuse.s3NameBase below (<resourcePrefix>-<clusterName>, or
<clusterName> alone when it already carries the prefix).

Why every part. S3 bucket names are one global namespace across all AWS
accounts and Regions:
  - prefix + cluster keep two events in ONE account apart, so neither writes
    into the other's traces (the same cross-event collision the
    langfuse.resourcePrefix helper prevents for the OTEL secret path);
  - the account id keeps two accounts apart: on the defaults every install is
    "peeks-hub", and without it the second account's CreateBucket fails;
  - the Region keeps two installs of the same prefix and cluster in one account
    but different Regions apart.
The same name therefore always means this account's own bucket for this
install, which is what makes adopting it on a reinstall safe (see the
S3BucketApp adoptionPolicy in templates/s3-blob-store.yaml).

With a 12-digit account id and a Region of up to 14 characters the suffix is
37 characters, so the base has 26 left before S3's 63-character limit. The
validation below fails the render past that.

The naming rules are checked here rather than left to AWS, because a rejected
name surfaces as a Bucket that never becomes Ready with the reason buried in a
controller condition.
*/}}
{{/*
Shared naming base for this deployment's S3 resources: "<resourcePrefix>-<clusterName>",
collapsed to "<clusterName>" when the cluster name already carries the prefix.

The hyphen in the hasPrefix test is load-bearing. Comparing the bare prefix makes
prefix "peeks" with cluster "peeksdemo-hub" look already-prefixed, so it would
collide with prefix "peeksdemo" and cluster "hub" on the same name.

Kept separate from the bucket name so the IAM role does NOT inherit it. Deriving
the role from the bucket meant an adopted bucket produced a role with no resource
prefix, breaking the "<prefix>-" convention that account-wide cleanup relies on,
and a valid 63-character bucket produced a role name over IAM's 64-character cap.
*/}}
{{- define "langfuse.s3NameBase" -}}
{{- $prefix := include "langfuse.resourcePrefix" . -}}
{{- $cluster := required "langfuse: clusterName must be set to name the S3 resources" .Values.clusterName -}}
{{- if hasPrefix (printf "%s-" $prefix) $cluster -}}
{{- $cluster -}}
{{- else -}}
{{- printf "%s-%s" $prefix $cluster -}}
{{- end -}}
{{- end -}}

{{/*
AWS account id of this hub, validated once for every place that uses it: the
derived bucket name and the S3BucketApp accountId, from which the RGD builds
the ARN of the role its IAMRoleSelector points at.
From the cluster secret's aws_account_id annotation; empty in values.yaml so the
render fails instead of committing an account id to git.
*/}}
{{- define "langfuse.accountId" -}}
{{- $account := required "langfuse: global.accountId must be set (from the cluster secret's aws_account_id annotation)" .Values.global.accountId | toString -}}
{{- if not (regexMatch "^[0-9]{12}$" $account) -}}
{{- fail (printf "langfuse: global.accountId %q is not a 12-digit AWS account id" $account) -}}
{{- end -}}
{{- $account -}}
{{- end -}}

{{- define "langfuse.s3Bucket" -}}
{{- $name := "" -}}
{{- if .Values.s3.bucket -}}
{{- $name = .Values.s3.bucket -}}
{{- else -}}
{{- $region := required "langfuse: global.awsRegion must be set to name the S3 bucket" .Values.global.awsRegion -}}
{{- $name = printf "%s-langfuse-%s-%s" (include "langfuse.s3NameBase" .) (include "langfuse.accountId" .) $region -}}
{{- end -}}
{{- /*
Full bucket-name validation, not just length and case. S3's rules are stricter
than they look and the earlier length/lowercase/underscore checks let through
names that create a resource AWS then rejects, surfacing only as a Bucket that
never reconciles: a name with a space, a leading or trailing hyphen, something
shaped like an IP address, or dots -- and dots additionally break the
virtual-hosted TLS addressing this chart now relies on, having dropped
LANGFUSE_S3_EVENT_UPLOAD_FORCE_PATH_STYLE.
*/ -}}
{{- if not (regexMatch "^[a-z0-9][a-z0-9-]{1,61}[a-z0-9]$" $name) -}}
{{- fail (printf "langfuse: S3 bucket name %q is not valid. It must be 3-63 characters, lowercase letters, digits and hyphens only, and start and end with a letter or digit. No dots (they break virtual-hosted addressing), no underscores, no spaces. Set s3.bucket explicitly to override the derived name." $name) -}}
{{- end -}}
{{- /*
No separate IP-address check. S3 refuses a bucket named like an IP, but such a
name necessarily contains dots, which the expression above already rejects, so
the check was unreachable -- verified by scripts/test-langfuse-render.sh, where
192.168.1.1 fails on the character class and never reached it.
*/ -}}
{{- if hasPrefix "xn--" $name -}}
{{- fail (printf "langfuse: S3 bucket name %q must not start with xn--" $name) -}}
{{- end -}}
{{- if or (hasSuffix "-s3alias" $name) (hasSuffix "--ol-s3" $name) -}}
{{- fail (printf "langfuse: S3 bucket name %q uses a suffix S3 reserves for access points" $name) -}}
{{- end -}}
{{- $name -}}
{{- end -}}

{{/*
Name of the Crossplane IAM role the web and worker pods assume. Built from the
naming base, not the bucket, so an adopted bucket keeps the "<prefix>-" role
convention. IAM caps role names at 64 characters; the derived bucket already
bounds the base, but an explicit s3.bucket does not, so check it here rather
than let a Role that never syncs block the wave.
*/}}
{{- define "langfuse.s3RoleName" -}}
{{- $role := printf "%s-langfuse-s3-role" (include "langfuse.s3NameBase" .) -}}
{{- if gt (len $role) 64 -}}
{{- fail (printf "langfuse: IAM role name %q is %d characters; IAM allows 64. Shorten clusterName or global.resourcePrefix." $role (len $role)) -}}
{{- end -}}
{{- $role -}}
{{- end -}}

{{/*
Checksum of everything that feeds langfuse-config and langfuse-app-secrets.

Used as a pod annotation on the web and worker Deployments so that a config
change actually rolls them. Kubernetes does NOT restart a pod when a ConfigMap
it consumes with envFrom changes, so without this a new key sits in the
ConfigMap while every running container keeps the values it booted with.
Observed exactly that: LANGFUSE_LLM_CONNECTION_WHITELISTED_HOST was present in
langfuse-config while a 93-minute-old pod went on refusing the evaluation
judge's LLM connection.

Deliberately scoped to the values those two objects are built from rather than
all of .Values: a change that only affects the Deployment (image tag, resources)
already triggers its own rollout, and hashing everything would roll the pods a
second time for no reason.

Keep this list in step with the ConfigMap and Secret in langfuse.yaml. A value
missing here is not a render error — it is a silent staleness bug of exactly the
kind this helper exists to prevent.
*/}}
{{- define "langfuse.configChecksum" -}}
{{/*
"s3Bucket" below is the DERIVED bucket name, not .Values.s3. Two reasons. The
ConfigMap carries the derived name, so that is what has to roll the pods: a
change to resourcePrefix or clusterName changes the bucket while
.Values.s3.bucket itself stays empty, and hashing the raw values would miss it.
And .Values.s3.retainOnDelete appears in neither the ConfigMap nor the Secret —
it only sets the S3BucketApp's deletionPolicy and adoptionPolicy, which kro turns
into annotations on the Bucket — so including it
would roll both pods for a change that cannot affect them, which is exactly the
over-hashing this helper's scoping rule warns against.
*/}}
{{- $inputs := dict
  "ingressHost"    (.Values.ingress).host
  "keycloak"       .Values.keycloak
  "s3Bucket"       (include "langfuse.s3Bucket" .)
  "postgres"       .Values.postgres
  "clickhouse"     (.Values.clickhouse).password
  "awsRegion"      (.Values.global).awsRegion
  "nextauthSecret" .Values.nextauthSecret
  "salt"           .Values.salt
  "evaluation"     .Values.evaluation
  "migrationV4"    .Values.migrationV4
-}}
{{- toJson $inputs | sha256sum -}}
{{- end -}}
