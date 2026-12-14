. /tmp/gr3/hosts
cl=$1; shift
cd ${E%/.agents/*}/tests/live
unset AWS_PROFILE
export KEYCLOAK_HOST=$KH SPOKE_KUBECONFIG=$HOME/.kube/$cl-guardrails.kc HUB_KUBECONFIG=$HOME/.kube/hub-guardrails.kc
export GUARDRAILS_AGENT=gr-test/gr-std GUARDRAILS_UNGRANTED=default/default GUARDRAILS_OBSERVE_AGENT=gr-test/gr-granted GUARDRAILS_TEST_NS=gr-test
export GUARDRAILS_PUBLIC_HOST=$AH
if [ $cl = oap-dev ]; then export GUARDRAILS_REQUIRED_NS=gr-required GUARDRAILS_REQUIRED_MIN=strict; fi
echo "## $cl guardrails $(date -u +%FT%TZ) $*"
uv run pytest -m guardrails -q -rA "$@" 2>&1
echo "## end $(date -u +%FT%TZ)"
