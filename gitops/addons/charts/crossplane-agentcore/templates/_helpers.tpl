{{/*
  The package-runtime container of a provider DeploymentRuntimeConfig: resources and the
  GOMEMLIMIT/GOGC env vars from .Values.provider.resources. Shared by every provider
  runtime config in this chart. Takes the root context and returns the list item, so call
  it as: {{ include "crossplane-agentcore.runtimeContainer" . | nindent 12 }}
*/}}
{{- define "crossplane-agentcore.runtimeContainer" -}}
- name: package-runtime
  {{- /* Same mechanism as appmod-blueprints crossplane-base
         (gitops/addons/charts/crossplane-base/templates/provider-config.yaml); see the
         provider.resources comment in values.yaml for the measurements.
         hasKey, not `| default`, so an explicit "" for goMemLimit/goGC means
         "do not set the env var". */}}
  {{- $r := dict "cpuRequest" "100m" "memoryRequest" "320Mi" "memoryLimit" "512Mi" "goGC" "50" }}
  {{- range $k, $v := (.Values.provider.resources | default dict) }}{{ $_ := set $r $k $v }}{{ end }}
  {{- /* GOMEMLIMIT defaults to 90% of the memory limit (Go GC guide: 5-10% headroom
         for non-Go memory), so it cannot drift away from the limit it protects. */}}
  {{- if not (hasKey $r "goMemLimit") }}
  {{-   $lim := toString $r.memoryLimit }}
  {{-   if not (regexMatch "^[1-9][0-9]*(Mi|Gi)$" $lim) }}
  {{-     fail (printf "crossplane-agentcore: provider.resources.memoryLimit %q must be a whole number of Mi or Gi (or set goMemLimit explicitly)" $lim) }}
  {{-   end }}
  {{-   $mib := atoi (trimSuffix "Mi" (trimSuffix "Gi" $lim)) }}
  {{-   if hasSuffix "Gi" $lim }}{{ $mib = mul $mib 1024 }}{{ end }}
  {{-   if lt $mib 288 }}
  {{-     fail (printf "crossplane-agentcore: provider.resources.memoryLimit %q is below 288Mi, the smallest limit measured to survive startup (see values.yaml)" $lim) }}
  {{-   end }}
  {{-   $_ := set $r "goMemLimit" (printf "%dMiB" (div (mul $mib 9) 10)) }}
  {{- end }}
  {{- if or $r.goMemLimit $r.goGC }}
  env:
    {{- if $r.goMemLimit }}
    - name: GOMEMLIMIT
      value: {{ $r.goMemLimit | quote }}
    {{- end }}
    {{- if $r.goGC }}
    - name: GOGC
      value: {{ $r.goGC | quote }}
    {{- end }}
  {{- end }}
  resources:
    requests:
      cpu: {{ $r.cpuRequest }}
      memory: {{ $r.memoryRequest }}
    limits:
      memory: {{ $r.memoryLimit }}
{{- end -}}

{{/*
  The cross-Region guardrail profile ID for this cluster, or "" for a CLASSIC tier guardrail.
  An explicit guardrails.crossRegion.profileId always wins. Otherwise the ID is looked up
  from global.awsRegion in guardrails.crossRegion.derivedFor. A Region with no entry fails
  the render, because the profile is chosen per source Region and a guess could route
  guardrail evaluation outside the geography the operator allows.
  agent-gateway has the same helper and the same derivedFor map, and a test pins both.
*/}}
{{- define "crossplane-agentcore.guardrailProfileId" -}}
{{- $g := .Values.guardrails -}}
{{- if eq (toString $g.tier) "STANDARD" -}}
{{-   if $g.crossRegion.profileId -}}
{{-     $g.crossRegion.profileId -}}
{{-   else -}}
{{-     $region := toString .Values.global.awsRegion -}}
{{-     $found := "" -}}
{{-     range $id, $regions := $g.crossRegion.derivedFor -}}
{{-       if has $region $regions -}}{{- $found = $id -}}{{- end -}}
{{-     end -}}
{{-     if not $found -}}
{{-       fail (printf "crossplane-agentcore: guardrails.tier is STANDARD and Region %q has no default cross-Region guardrail profile. Set guardrails.crossRegion.profileId from https://docs.aws.amazon.com/bedrock/latest/userguide/guardrails-cross-region-support.html, or set guardrails.tier to CLASSIC where cross-Region routing is not allowed" $region) -}}
{{-     end -}}
{{-     $found -}}
{{-   end -}}
{{- end -}}
{{- end -}}
{{/*
  The guardrail profile as an ARN, or "" for a CLASSIC tier guardrail. The Crossplane
  provider (provider-aws-bedrock) takes an ARN for guardrailProfileIdentifier, although the
  Bedrock API also accepts the plain ID. A profileId override that already starts with
  arn: is used unchanged. Otherwise the ARN is built from guardrails.arnPartition,
  global.awsRegion and guardrails.awsAccountId, the same parts the UseGuardrailProfile
  IAM statement uses.
*/}}
{{- define "crossplane-agentcore.guardrailProfileArn" -}}
{{- $id := include "crossplane-agentcore.guardrailProfileId" . -}}
{{- if hasPrefix "arn:" $id -}}
{{-   $id -}}
{{- else if $id -}}
{{-   printf "arn:%s:bedrock:%s:%s:guardrail-profile/%s" .Values.guardrails.arnPartition .Values.global.awsRegion (toString .Values.guardrails.awsAccountId) $id -}}
{{- end -}}
{{- end -}}
