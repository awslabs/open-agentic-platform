H="kubectl --kubeconfig $HOME/.kube/hub-guardrails.kc"
S="kubectl --kubeconfig $HOME/.kube/oap-dev-guardrails.kc"
echo "== binder job pods hub"; $H get pods -n agent-core-infra 2>&1 | head
P=$($H get pods -n agent-core-infra -o name | grep binder | head -1); echo $P; $H logs -n agent-core-infra $P --tail=15 2>&1 | sed 's/****2816/****2816/g' | cut -c1-300
echo "== binder job on oap-dev"; $S get jobs,pods -n agent-core-infra 2>&1 | head
echo "== hook annotations"; $H get job guardrail-binder -n agent-core-infra -o jsonpath='{.metadata.annotations}' 2>&1 | cut -c1-400; echo
echo "== binder ns on oap-dev"; $S get ns | grep -i "agent" 
echo "== bifrost-oap-dev out of sync resources"; $H get application bifrost-oap-dev -n argocd -o json | python3 -c "
import json,sys
d=json.load(sys.stdin)
for r in d['status']['resources']:
  if r.get('status')!='Synced': print(r['kind'],r['name'],r.get('namespace'),r.get('status'))
print(d['status'].get('sync',{}).get('comparedTo',{}).get('source',{}).get('targetRevision'))"
