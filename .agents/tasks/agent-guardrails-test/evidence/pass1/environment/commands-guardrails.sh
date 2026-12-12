H="kubectl --kubeconfig $HOME/.kube/hub-guardrails.kc"
S="kubectl --kubeconfig $HOME/.kube/oap-dev-guardrails.kc"
echo "== guardrails hub"; $H get guardrails.bedrock.aws.upbound.io,guardrailversions.bedrock.aws.upbound.io 2>&1
echo "== guardrails oap-dev"; $S get guardrails.bedrock.aws.upbound.io,guardrailversions.bedrock.aws.upbound.io 2>&1 | head -5
echo "== agentgateway ns hub"; $H get pods,gateway,agentgatewaypolicies -n agentgateway-system 2>&1 | head -30
echo "== agentgateway ns oap-dev"; $S get pods,gateway,agentgatewaypolicies -n agentgateway-system 2>&1 | head -30
echo "== oap-dev apps on hub"; $H get applications -n argocd | grep -i "oap-dev" | head -40
