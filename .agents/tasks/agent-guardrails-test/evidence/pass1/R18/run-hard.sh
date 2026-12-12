#!/bin/zsh
unset AWS_PROFILE
export KUBECONFIG=~/.kube/oap-dev-guardrails.kc
K(){ kubectl --context oap-dev "$@"; }
cd "$(dirname "$0")"
POD=$(K get pod -n gr-test -o name | grep gr-std)
date -u +%FT%TZ > started.txt
K get pods -n agentgateway-system -o wide | grep proxy > proxy-before.txt
K exec -i -n gr-test $POD -- python - 60 8,14 < client-fast.py > client-output.txt 2>&1 &
CP=$!
sleep 12
echo "$(date -u +%FT%TZ) deleting proxy pod" > delete-time.txt
K delete pod --grace-period=1 -n agentgateway-system -l app.kubernetes.io/name=agentgateway-proxy --wait=false >> delete-time.txt 2>&1
for i in 1 2 3 4 5 6; do sleep 5; echo "$(date -u +%T) $(K get pods -n agentgateway-system --no-headers | grep proxy | tr '\n' ';')"; done > proxy-restart.txt
wait $CP
date -u +%FT%TZ > ended.txt
