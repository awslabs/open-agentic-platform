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

  <clusterName>-langfuse-events                 (clusterName already prefixed)
  <resourcePrefix>-<clusterName>-langfuse-events (otherwise)

Why derived. S3 bucket names are globally unique across every AWS account, so a
fixed "langfuse" is already taken and would fail on first create. More
importantly, within ONE account two events must not share a bucket: they would
write into each other's traces, and the second event's users would read the
first one's data. That is the same cross-event collision the
langfuse.resourcePrefix helper above exists to prevent for the OTEL secret
path, so the bucket follows the same convention.

The prefix is skipped when clusterName already starts with it, because the
usual pairing is prefix "peeks" with cluster "peeks-hub" and the naive form
yields "peeks-peeks-hub-langfuse-events".

Caveat this cannot solve: uniqueness is only guaranteed within the account.
Another AWS customer may already hold the name, in which case the ACK S3
controller's CreateBucket fails and the Bucket never syncs. That failure is
loud, unlike silent sharing.

The naming rules are checked here rather than left to AWS, because a rejected
name surfaces as a Bucket that never becomes Ready with the reason buried in a
provider log: 3-63 characters, lowercase, no underscore.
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

{{- define "langfuse.s3Bucket" -}}
{{- $name := "" -}}
{{- if .Values.s3.bucket -}}
{{- $name = .Values.s3.bucket -}}
{{- else -}}
{{- $name = printf "%s-langfuse-events" (include "langfuse.s3NameBase" .) -}}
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
Checksum of everything that feeds langfuse-config and langfuse-secrets.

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
it only sets the ACK deletion-policy annotation on the Bucket — so including it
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
