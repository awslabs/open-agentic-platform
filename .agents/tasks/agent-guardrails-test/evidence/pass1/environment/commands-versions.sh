H="kubectl --kubeconfig $HOME/.kube/hub-guardrails.kc"
S="kubectl --kubeconfig $HOME/.kube/oap-dev-guardrails.kc"
F='{range .items[*]}{.metadata.name}{" "}{.spec.template.spec.containers[0].image}{"\n"}{end}'
echo "== hub"; $H get deploy -n agentgateway-system -o jsonpath="$F"
echo "== oap-dev"; $S get deploy -n agentgateway-system -o jsonpath="$F"
echo "== providers hub"; $H get providers.pkg.crossplane.io 2>&1
echo "== providers oap-dev"; $S get providers.pkg.crossplane.io 2>&1
