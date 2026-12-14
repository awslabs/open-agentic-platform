{{/*
  Checks the guardrail catalog shared by the /llm templates: every profile is in the order
  and every name in the order has a profile; each profile sets action, failureMode and
  scope explicitly; the default profile exists; guardrailAccess names only profiles weaker
  than the default, with full <namespace>/<agent> entries. Fails the render otherwise.
  Call it once at the top of each template that renders per-profile objects.
*/}}
{{- define "agent-gateway.guardrailsValidate" -}}
{{- $g := .Values.guardrails -}}
{{- range $name, $_ := $g.profiles -}}
{{-   if not (has $name $g.order) -}}
{{-     fail (printf "agent-gateway: guardrails.profiles.%s is not listed in guardrails.order" $name) -}}
{{-   end -}}
{{- end -}}
{{- range $name := $g.order -}}
{{-   $p := get $g.profiles $name -}}
{{-   if not $p -}}
{{-     fail (printf "agent-gateway: guardrails.order lists %q but guardrails.profiles has no such profile" $name) -}}
{{-   end -}}
{{-   if not (has $p.action (list "Reject" "Audit")) -}}
{{-     fail (printf "agent-gateway: guardrails.profiles.%s.action must be Reject or Audit, got %q" $name (toString $p.action)) -}}
{{-   end -}}
{{-   if not (has $p.failureMode (list "FailClosed" "FailOpen")) -}}
{{-     fail (printf "agent-gateway: guardrails.profiles.%s.failureMode must be set explicitly to FailClosed or FailOpen, got %q" $name (toString $p.failureMode)) -}}
{{-   end -}}
{{-   if not $p.scope -}}
{{-     fail (printf "agent-gateway: guardrails.profiles.%s.scope must be set explicitly (a list of Messages, SystemPrompt, ToolInput, ToolOutput)" $name) -}}
{{-   end -}}
{{-   range $p.scope -}}
{{-     if not (has . (list "Messages" "SystemPrompt" "ToolInput" "ToolOutput")) -}}
{{-       fail (printf "agent-gateway: guardrails.profiles.%s.scope has unknown value %q" $name .) -}}
{{-     end -}}
{{-   end -}}
{{- end -}}
{{- if not (has $g.defaultProfile $g.order) -}}
{{-   fail (printf "agent-gateway: guardrails.defaultProfile %q is not in guardrails.order" $g.defaultProfile) -}}
{{- end -}}
{{- $defaultIdx := index (include "agent-gateway.guardrailIndexes" . | fromJson) $g.defaultProfile -}}
{{- $indexes := include "agent-gateway.guardrailIndexes" . | fromJson -}}
{{- range $name, $grant := .Values.guardrailAccess -}}
{{-   if not (hasKey $indexes $name) -}}
{{-     fail (printf "agent-gateway: guardrailAccess.%s names a profile that is not in guardrails.order" $name) -}}
{{-   end -}}
{{-   if ge (int (index $indexes $name)) (int $defaultIdx) -}}
{{-     fail (printf "agent-gateway: guardrailAccess.%s is set, but %s is at or above the default profile %s and already admits every agent" $name $name $g.defaultProfile) -}}
{{-   end -}}
{{-   range ($grant.agents | default list) -}}
{{-     if not (contains "/" .) -}}
{{-       fail (printf "agent-gateway: guardrailAccess.%s.agents entry %q must be <namespace>/<agent>" $name .) -}}
{{-     end -}}
{{-   end -}}
{{- end -}}
{{- end -}}
{{/* Profile name -> position in guardrails.order, as JSON. */}}
{{- define "agent-gateway.guardrailIndexes" -}}
{{- $out := dict -}}
{{- range $i, $name := .Values.guardrails.order -}}
{{- $_ := set $out $name $i -}}
{{- end -}}
{{- toJson $out -}}
{{- end -}}
{{/* In-cluster hostnames the /llm routes match, as a JSON list. */}}
{{- define "agent-gateway.guardrailHostnames" -}}
{{- $p := .Values.guardrails.proxy -}}
{{- list (printf "%s.%s.svc.%s" $p.gatewayName $p.namespace $p.clusterDomain) | toJson -}}
{{- end -}}
{{/* Pod spec shared by the binder Job and CronJob (guardrail-binder.yaml). */}}
{{- define "agent-gateway.binderPod" }}
serviceAccountName: guardrail-binder
restartPolicy: OnFailure
containers:
  - name: binder
    image: {{ .image | quote }}
    command: ["python", "/scripts/bind-guardrails.py"]
    env:
      # Profiles and their desired guard items, rendered from chart values into the
      # guardrail-binder ConfigMap (profiles.json), so Git stays the source of truth.
      - name: GUARDRAIL_PROFILES_FILE
        value: /scripts/profiles.json
      - name: POLICY_NAMESPACE
        value: {{ .policyNamespace | quote }}
      - name: DEADLINE_SECONDS
        value: {{ .deadline | quote }}
      - name: POLL_SECONDS
        value: {{ .poll | quote }}
    volumeMounts:
      - {name: script, mountPath: /scripts, readOnly: true}
    securityContext:
      allowPrivilegeEscalation: false
      readOnlyRootFilesystem: true
      runAsNonRoot: true
      runAsUser: 65532
      capabilities: {drop: ["ALL"]}
      seccompProfile: {type: RuntimeDefault}
    resources:
      requests: {cpu: 10m, memory: 32Mi}
      limits: {memory: 128Mi}
volumes:
  - name: script
    configMap: {name: guardrail-binder}
{{- end }}

{{/*
  The cross-Region guardrail profile ID for this cluster, or "" for a CLASSIC tier guardrail.
  An explicit guardrails.crossRegion.profileId always wins. Otherwise the ID is looked up
  from global.awsRegion in guardrails.crossRegion.derivedFor. A Region with no entry fails
  the render, because the profile is chosen per source Region and a guess could route
  guardrail evaluation outside the geography the operator allows.
  agent-gateway has the same helper and the same derivedFor map, and a test pins both.
*/}}
{{- define "agent-gateway.guardrailProfileId" -}}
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
{{-       fail (printf "agent-gateway: guardrails.tier is STANDARD and Region %q has no default cross-Region guardrail profile. Set guardrails.crossRegion.profileId from https://docs.aws.amazon.com/bedrock/latest/userguide/guardrails-cross-region-support.html, or set guardrails.tier to CLASSIC where cross-Region routing is not allowed" $region) -}}
{{-     end -}}
{{-     $found -}}
{{-   end -}}
{{- end -}}
{{- end -}}

{{/*
  The guardrail rule groups as a YAML list: the recording rules (files/guardrail-rules.yaml),
  oap_agent_guardrail_info and the alerts. One source for both rule objects: the PrometheusRule
  (prometheus-operator clusters) and the AMP RuleGroupNamespace (templates/guardrail-amp-rules.yaml).
  Call with the root context. Fails the render when deliberateFailOpen names an unknown profile.
*/}}
{{- define "agent-gateway.guardrailRuleGroups" -}}
{{- $g := .Values.guardrails }}
{{- $info := $g.observability.info }}
{{- $deliberate := $g.alerts.deliberateFailOpen | default list }}
{{- range $name := $deliberate }}
{{-   if not (has $name $g.order) }}
{{-     fail (printf "agent-gateway: guardrails.alerts.deliberateFailOpen names %q, which is not in guardrails.order" $name) }}
{{-   end }}
{{- end }}
{{- (.Files.Get "files/guardrail-rules.yaml" | fromYaml).groups | toYaml | nindent 0 }}
- name: oap-agent-guardrail-info
  interval: 30s
  rules:
    # Always 1, one series per profile that has taken a model request. The per-profile
    # constants come from chart values, so a profile switched to FailOpen or a new catalog
    # revision shows up here. A profile with no traffic has no series. The Bedrock guardrail
    # version is not a label: the proxy does not export it.
    - record: oap_agent_guardrail_info
      expr: |
        group by (cluster, hop, profile) (
          label_replace(label_replace(
            agentgateway_requests_total{route=~"(.*/)?llm-.+"},
            "profile", "$1", "route", "(?:.*/)?llm-(.+)"),
            "hop", "model", "", "")
        )
        * on (profile) group_left (profile_version, failure_mode, backend, streaming)
        (
        {{- range $i, $name := $g.order }}
        {{- $p := get $g.profiles $name }}
          {{ if $i }}or {{ end }}label_replace(label_replace(label_replace(label_replace(label_replace(vector(1),
            "profile", {{ $name | quote }}, "", ""),
            "profile_version", {{ $info.catalogRevision | toString | quote }}, "", ""),
            "failure_mode", {{ $p.failureMode | quote }}, "", ""),
            "backend", {{ $info.backend | quote }}, "", ""),
            "streaming", {{ $info.streaming | toString | quote }}, "", "")
        {{- end }}
        )
- name: oap-agent-guardrail-alerts
  rules:
    - alert: GuardrailFailClosedRefusals
      # error_blocked is a request refused because the guard could not decide (Bedrock
      # throttled or unreachable, or the guardrail is not bound yet). It is not a
      # violation: the agent did nothing wrong. At v1.7.0 it is derived from a 503 with
      # reason Internal on an /llm route, so a different internal fault there also counts.
      expr: >-
        sum by (cluster, namespace, agent, profile)
        (rate(oap_agent_guardrail_requests_total{outcome="error_blocked"}[5m]))
        > {{ $g.alerts.failClosedRatePerSecond }}
      for: 5m
      labels:
        severity: warning
        component: agent-guardrails
      annotations:
        summary: >-
          Guardrail refusals caused by a guard failure for
          {{ `{{ $labels.namespace }}/{{ $labels.agent }}` }} on profile
          {{ `{{ $labels.profile }}` }}, cluster {{ `{{ $labels.cluster }}` }}.
        description: >-
          Requests are being refused with 503 because the guard could not decide,
          and every profile fails closed. Check Bedrock ApplyGuardrail throttling and
          errors for the gateway role, that the guardrail binder has written a real
          identifier and version into the llm-<profile>-guard policy (identifier
          "pending" fails closed), and the gateway logs for "failed to call prompt guard".
          Not a signal about the agent's behaviour.
{{- /*
agentgateway_guardrail_checks_total has no profile label, so the alert cannot say which profile
failed open. Severity is info only when every profile set to FailOpen is listed in
guardrails.alerts.deliberateFailOpen and the list is not empty. Otherwise it is warning.
*/ -}}
{{- $severity := "warning" }}
{{- if $deliberate }}
{{-   $severity = "info" }}
{{-   range $name := $g.order }}
{{-     if and (eq (get $g.profiles $name).failureMode "FailOpen") (not (has $name $deliberate)) }}
{{-       $severity = "warning" }}
{{-     end }}
{{-   end }}
{{- end }}
    - alert: GuardrailFailOpenFired
      # A guard error let a request through unchecked. A deliberate FailOpen is the case the
      # design wants seen (D4), so every cluster alerts; profiles listed in
      # guardrails.alerts.deliberateFailOpen only lower the severity to info.
      # The second branch catches a series new in the window: its first sample is the
      # first event, so increase() over the window has nothing to subtract.
      expr: >-
        sum by (cluster)
        (increase(agentgateway_guardrail_checks_total{action="FailOpen"}[10m]) > 0)
        or sum by (cluster)
        (agentgateway_guardrail_checks_total{action="FailOpen"}
          unless agentgateway_guardrail_checks_total{action="FailOpen"} offset 10m)
      labels:
        severity: {{ $severity }}
        component: agent-guardrails
      annotations:
        summary: >-
          A guardrail failed open on cluster {{ `{{ $labels.cluster }}` }}.
        description: >-
          A request was sent to the model without being checked, because a profile's
          failureMode is FailOpen and the guard errored. The gateway's guard counter has
          no profile or agent label, so this alert is per cluster. If the profile should
          fail closed, set failureMode to FailClosed in guardrails.profiles. If it is
          deliberate, list it in guardrails.alerts.deliberateFailOpen to lower the
          severity to info.
    - alert: GuardrailDataStale
      # Requests reach the /llm routes but none has succeeded for a while, so the guard or
      # the model path is not producing good requests. Per cluster.
      # Blind spot: it needs an earlier last_success series, so it cannot fire if no request
      # has ever succeeded here. GuardrailFailClosedRefusals covers that case.
      expr: >-
        (
          time() - max by (cluster) (max_over_time(oap_agent_guardrail_last_success_timestamp_seconds[6h]))
          > {{ $g.alerts.dataAgeSeconds }}
        )
        and on (cluster)
        (
          sum by (cluster) (rate(agentgateway_requests_total{route=~"(.*/)?llm-.+"}[10m])) > 0
        )
      for: 10m
      labels:
        severity: warning
        component: agent-guardrails
      annotations:
        summary: >-
          Guardrail data on cluster {{ `{{ $labels.cluster }}` }} has not refreshed for over
          {{ div $g.alerts.dataAgeSeconds 60 }} minutes while requests arrive.
        description: >-
          The gateway handles /llm requests, but none has returned 200. Usual causes: the
          guard fails on every request (see GuardrailFailClosedRefusals), the model path is
          down, or the proxy metrics are not scraped (the prometheus.io annotations on the proxy pods).
{{- end }}

{{/*
  The desired prompt guard item of one profile as JSON, without identifier and version: the
  part of promptGuard.request[0] that comes from chart values. guardrail-policy.yaml renders
  the same fields (plus the "pending" placeholders) when the policy is first created, and
  guardrail-binder.yaml puts this item into the binder's ConfigMap. Argo CD ignores the whole
  promptGuard.request list (registry/gateway.yaml), so the binder writes this item, with the
  real identifier and version, on every run. A test pins that both renders match.
  Call with a dict holding the root context as "root" and the profile name as "name".
*/}}
{{- define "agent-gateway.guardrailItem" -}}
{{- $g := .root.Values.guardrails -}}
{{- $p := get $g.profiles .name -}}
{{- $region := required "global.awsRegion is required when guardrails are enabled" .root.Values.global.awsRegion -}}
{{- dict "bedrockGuardrails" (dict "region" $region "failureMode" $p.failureMode "action" $p.action "policies" (dict "auth" (dict "aws" (dict)))) "scope" $p.scope "response" (dict "message" $g.rejectMessage "statusCode" 403) | toJson -}}
{{- end }}
