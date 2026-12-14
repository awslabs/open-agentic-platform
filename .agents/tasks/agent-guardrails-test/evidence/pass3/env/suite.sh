. /tmp/gr3/hosts
# usage: suite.sh <cluster hub|oap-dev> <marker> [extra pytest args]
cl=$1; mk=$2; shift 2
cd ${E%/.agents/*}/tests/live
kc=$HOME/.kube/$cl-guardrails.kc
[ $cl = hub ] && kc=$HOME/.kube/hub-guardrails.kc
unset AWS_PROFILE
export KEYCLOAK_HOST=$KH SPOKE_KUBECONFIG=$kc HUB_KUBECONFIG=$HOME/.kube/hub-guardrails.kc
echo "## $cl -m $mk $(date -u +%FT%TZ)"
uv run pytest -m $mk -q -rA "$@" 2>&1
echo "## end $(date -u +%FT%TZ)"
