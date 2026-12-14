unset AWS_PROFILE
export AWS_DEFAULT_REGION=us-west-2
kh(){ kubectl --kubeconfig $HOME/.kube/hub-guardrails.kc --context hub "$@"; }
ks(){ kubectl --kubeconfig $HOME/.kube/oap-dev-guardrails.kc --context oap-dev "$@"; }
mask(){ sed -E 's/[0-9]{8}([0-9]{4})/****\1/g; s#https://[A-Za-z0-9.-]*people\.aws\.dev#https://<idp host>#g; s/[A-Za-z0-9.-]*people\.aws\.dev/<domain>/g'; }
