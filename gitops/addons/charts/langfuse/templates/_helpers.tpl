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
Another AWS customer may already hold the name, in which case the Crossplane
Bucket fails to create. That failure is loud, unlike silent sharing.

The naming rules are checked here rather than left to AWS, because a rejected
name surfaces as a Bucket that never becomes Ready with the reason buried in a
provider log: 3-63 characters, lowercase, no underscore.
*/}}
{{- define "langfuse.s3Bucket" -}}
{{- $name := "" -}}
{{- if .Values.s3.bucket -}}
{{- $name = .Values.s3.bucket -}}
{{- else -}}
{{- $prefix := include "langfuse.resourcePrefix" . -}}
{{- $cluster := required "langfuse: clusterName must be set to derive the S3 bucket name, or set s3.bucket explicitly" .Values.clusterName -}}
{{- if hasPrefix $prefix $cluster -}}
{{- $name = printf "%s-langfuse-events" $cluster -}}
{{- else -}}
{{- $name = printf "%s-%s-langfuse-events" $prefix $cluster -}}
{{- end -}}
{{- end -}}
{{- if or (lt (len $name) 3) (gt (len $name) 63) -}}
{{- fail (printf "langfuse: S3 bucket name %q is %d characters; S3 allows 3-63. Set s3.bucket explicitly to something shorter." $name (len $name)) -}}
{{- end -}}
{{- if ne $name (lower $name) -}}
{{- fail (printf "langfuse: S3 bucket name %q must be lowercase" $name) -}}
{{- end -}}
{{- if contains "_" $name -}}
{{- fail (printf "langfuse: S3 bucket name %q must not contain an underscore" $name) -}}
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
it only governs the Crossplane deletion policy — so including it would roll both
pods for a change that cannot affect them, which is exactly the over-hashing
this helper's scoping rule warns against.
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
