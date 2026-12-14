. /tmp/gr3/env.sh
pol(){ $1 -n agentgateway-system get agentgatewaypolicy -o json | python3 -c "
import json,sys
for p in json.load(sys.stdin)['items']:
  if p['metadata']['name'].endswith('-guard'):
    r=p['spec']['backend']['ai']['promptGuard']['request'][0]; g=r['bedrockGuardrails']
    print(p['metadata']['name'], 'id=...'+g['identifier'][-6:], 'ver='+str(g['version']), g.get('failureMode'), 'scope=',r.get('scope') or g.get('scope'))
" | sed -E 's/[0-9]{8}([0-9]{4})/****\1/g'; }
echo "## R26 $(date -u +%FT%TZ)"
for c in kh ks; do echo "-- $c"; pol $c; done
echo "-- Argo apps (hub) not Synced/Healthy"
kh -n argocd get applications.argoproj.io --no-headers | awk '$2!="Synced"||$3!="Healthy"{print $1,$2,$3}'
kh -n argocd get applications.argoproj.io --no-headers | wc -l
echo "## R29 Guardrails"
for c in kh ks; do echo "-- $c"; $c get guardrail.bedrock.aws.upbound.io,guardrailversion.bedrock.aws.upbound.io --no-headers | awk '{print $1,$2,$3}'; done
echo "## R26 guard app health"
kh -n argocd get applications.argoproj.io --no-headers | grep -E 'agent-gateway|crossplane-agentcore|otel-collector|bifrost' | awk '{print $1,$2,$3}'
