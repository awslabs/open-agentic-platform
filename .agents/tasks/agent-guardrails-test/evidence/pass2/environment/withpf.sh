#!/bin/zsh
# usage: withpf.sh <kubeconfig> <context> <ns> <svc> <localport:remoteport> -- cmd...
# Opens a kubectl tunnel for the duration of cmd, then closes it.
kc=$1 ctx=$2 ns=$3 svc=$4 ports=$5; shift 6
kubectl --kubeconfig $kc --context $ctx -n $ns port-forward svc/$svc $ports >/tmp/pf-$ctx-${ports%%:*}.log 2>&1 </dev/null &
pf=$!
for i in {1..30}; do nc -z 127.0.0.1 ${ports%%:*} 2>/dev/null && break; sleep 0.5; done
"$@"; rc=$?
kill $pf 2>/dev/null; wait $pf 2>/dev/null
exit $rc
