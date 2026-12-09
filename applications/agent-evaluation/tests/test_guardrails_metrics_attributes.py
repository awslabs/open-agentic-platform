"""The Gateway policy that puts the calling agent on agentgateway_requests_total."""
from __future__ import annotations

from tests._guardrails_helm import needs_helm, of_kind, render, render_text

CHART = "agent-gateway"
OFF = ["--set", "global.clusterName=c1", "--set", "global.awsRegion=us-west-2",
       "--set-string", "global.awsAccountId=111122223333"]
ON = OFF + ["--set-string", "guardrails.enabled=true"]
NAME = "guardrail-metrics-attributes"


def _policy(*args):
    docs = render(CHART, *args)
    return [d for d in of_kind(docs, "AgentgatewayPolicy") if d["metadata"]["name"] == NAME]


@needs_helm
def test_flag_off_renders_no_metrics_policy():
    assert NAME not in render_text(CHART, *OFF)


@needs_helm
def test_policy_targets_the_gateway_and_adds_one_attribute():
    (d,) = _policy(*ON)
    assert d["metadata"]["namespace"] == "agentgateway-system"
    (ref,) = d["spec"]["targetRefs"]
    assert (ref["kind"], ref["name"]) == ("Gateway", "agentgateway-proxy")
    add = d["spec"]["frontend"]["metrics"]["attributes"]["add"]
    assert len(add) == 1 and add[0]["name"] == "agent"


@needs_helm
def test_expression_is_guarded_and_uses_the_values_prefix():
    (d,) = _policy(*ON)
    expr = d["spec"]["frontend"]["metrics"]["attributes"]["add"][0]["expression"]
    assert expr == 'has(jwt.sub) && jwt.sub.startsWith("system:serviceaccount:") ? jwt.sub : "other"'
    (d2,) = _policy(*ON, "--set-string", "workloadIdentity.allowedSubjectPrefix=sa:")
    expr2 = d2["spec"]["frontend"]["metrics"]["attributes"]["add"][0]["expression"]
    assert 'startsWith("sa:")' in expr2 and "system:serviceaccount" not in expr2


@needs_helm
def test_label_name_and_target_come_from_values():
    (d,) = _policy(*ON, "--set-string", "guardrails.metrics.agentLabel=caller",
                   "--set-string", "guardrails.proxy.gatewayName=gw2",
                   "--set-string", "guardrails.proxy.namespace=gwns")
    assert d["metadata"]["namespace"] == "gwns"
    assert d["spec"]["targetRefs"][0]["name"] == "gw2"
    assert d["spec"]["frontend"]["metrics"]["attributes"]["add"][0]["name"] == "caller"
