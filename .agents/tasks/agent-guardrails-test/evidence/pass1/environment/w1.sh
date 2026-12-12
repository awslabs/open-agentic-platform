H="kubectl --kubeconfig $HOME/.kube/hub-guardrails.kc"
for a in agent-gateway-hub agent-gateway-oap-dev bifrost-oap-dev crossplane-agentcore-hub crossplane-agentcore-oap-dev argo-workflows-hub; do
echo "=========== $a"
$H get application $a -n argocd -o json | python3 -c "
import json,sys
d=json.load(sys.stdin); s=d['status']; o=s.get('operationState',{})
print('phase:',o.get('phase'),'| retry:',(o.get('retryCount')))
print('msg:',(o.get('message') or '')[:600])
for c in s.get('conditions',[]): print('cond',c.get('type'),(c.get('message') or '')[:600])
for r in o.get('syncResult',{}).get('resources',[]):
  if r.get('status')!='Synced' or r.get('hookPhase') in ('Failed','Error'): print('res',r.get('kind'),r.get('name'),r.get('status'),r.get('hookPhase'),(r.get('message') or '')[:500])
print('src:',[ (x.get('repoURL','')[-30:],x.get('targetRevision'),x.get('path')) for x in (d['spec'].get('sources') or [d['spec'].get('source')]) ])
"
done
