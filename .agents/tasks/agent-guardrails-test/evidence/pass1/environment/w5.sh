S="kubectl --kubeconfig $HOME/.kube/oap-dev-guardrails.kc"
H="kubectl --kubeconfig $HOME/.kube/hub-guardrails.kc"
$S get gateways.gateway.networking.k8s.io -n agentgateway-system -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{range .status.conditions[*]}  {.type}={.status} {.reason}: {.message}{"\n"}{end}{end}' 2>&1 | cut -c1-400
echo "== deploy/rs/pods"; $S get deploy,rs,pods -n agentgateway-system 2>&1
echo "== events"; $S get events -n agentgateway-system --sort-by=.lastTimestamp 2>&1 | tail -8 | cut -c1-300
echo "== svc events"; $S describe svc agentgateway-proxy -n agentgateway-system 2>&1 | tail -6 | cut -c1-300
echo "== controller logs"; $S logs -n agentgateway-system deploy/agentgateway --tail=200 2>&1 | grep -i "error\|fail" | tail -5 | cut -c1-400
echo "== httproute diff"; $H get application agent-gateway-oap-dev -n argocd -o json | python3 -c "
import json,sys
d=json.load(sys.stdin)
print(d['status'].get('sync',{}).get('status'), d['status'].get('health'))"
