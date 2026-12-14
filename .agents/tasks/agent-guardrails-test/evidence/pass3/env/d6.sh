. /tmp/gr3/env.sh
snap(){ ks -n agentgateway-system get agentgatewaypolicy llm-standard-guard -o json | python3 -c "
import json,sys
p=json.load(sys.stdin);r=p['spec']['backend']['ai']['promptGuard']['request'][0];g=r['bedrockGuardrails']
print('id=...'+g['identifier'][-6:],'ver='+str(g['version']),g.get('failureMode'),r.get('action'),r.get('scope') or g.get('scope'),'rv='+p['metadata']['resourceVersion'])"; }
echo "## D-6 sanity, no Git change, agent-gateway-oap-dev $(date -u +%FT%TZ)"
echo before; snap
kh -n argocd get application agent-gateway-oap-dev -o jsonpath='{.status.sync.status} {.status.operationState.finishedAt}{"\n"}'
kh -n argocd patch application agent-gateway-oap-dev --type merge -p '{"operation":{"initiatedBy":{"username":"pass3-d6"},"sync":{"syncOptions":["ServerSideApply=true","RespectIgnoreDifferences=true"]}}}' >/dev/null && echo "sync requested $(date -u +%T)"
for i in $(seq 1 24); do
  s=$(kh -n argocd get application agent-gateway-oap-dev -o jsonpath='{.status.operationState.phase} {.status.operationState.finishedAt} {.status.sync.status} {.status.health.status}')
  echo "$(date -u +%T) $s"
  case "$s" in Succeeded*Synced\ Healthy) break;; esac
  sleep 10
done
sleep 20
echo after; snap
ks -n agentgateway-system get jobs --no-headers | tail -3 | awk '{print $1,$2}'
ks -n agentgateway-system logs job/$(ks -n agentgateway-system get jobs --no-headers | awk '/binder/{n=$1} END{print n}') 2>&1 | tail -4 | sed -E 's/[0-9]{8}([0-9]{4})/****\1/g'
echo "guarded call after sync:"
