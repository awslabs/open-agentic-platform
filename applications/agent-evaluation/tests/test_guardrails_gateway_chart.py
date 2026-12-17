"""agent-gateway guardrail objects: render only with the flag on, scoped and namespaced."""
from __future__ import annotations
import json
import re
from tests._guardrails_helm import CHARTS, needs_helm, of_kind, render
pytestmark = needs_helm
CHART = "agent-gateway"
OFF = ["--set", "global.clusterName=c1", "--set", "global.awsRegion=us-west-2",
       "--set-string", "global.awsAccountId=111122223333"]
ON = OFF + ["--set-string", "guardrails.enabled=true"]
def _iam_roles(docs):
    return [d for d in of_kind(docs, "Role") if d["apiVersion"].partition("/")[0] == "iam.aws.upbound.io"]
def test_flag_off_renders_no_guardrail_role():
    docs = render(CHART, *OFF)
    assert _iam_roles(docs) == [] and of_kind(docs, "PodIdentityAssociation") == []
def _policy(docs):
    role = _iam_roles(docs)[0]
    return json.loads(role["spec"]["forProvider"]["inlinePolicy"][0]["policy"])
def test_flag_on_renders_role_and_association_for_the_proxy():
    docs = render(CHART, *ON)
    assert len(_iam_roles(docs)) == 1
    assoc = of_kind(docs, "PodIdentityAssociation")[0]["spec"]["forProvider"]
    assert assoc["namespace"] == "agentgateway-system"
    assert assoc["serviceAccount"] == "agentgateway-proxy"
    assert assoc["clusterName"] == "c1" and assoc["region"] == "us-west-2"
def test_policy_allows_only_apply_guardrail():
    policy = _policy(render(CHART, *ON))
    actions = [a for st in policy["Statement"] for a in st["Action"]]
    assert set(actions) == {"bedrock:ApplyGuardrail"}
    first = policy["Statement"][0]
    assert first["Resource"] == ["arn:aws:bedrock:us-west-2:111122223333:guardrail/*"]
    assert first["Condition"] == {"StringEquals": {"aws:ResourceTag/platform.gitops.io/cluster": "c1"}}
    assert "*" not in [r for st in policy["Statement"] for r in st["Resource"]]
def test_policy_allows_the_cross_region_profile_and_drops_it_for_classic():
    policy = _policy(render(CHART, *ON))
    profile = policy["Statement"][1]["Resource"]
    assert profile == ["arn:aws:bedrock:*:111122223333:guardrail-profile/us.guardrail.v1:0"]
    classic = _policy(render(CHART, *ON, "--set", "guardrails.tier=CLASSIC"))
    assert len(classic["Statement"]) == 1
def test_missing_account_fails_when_enabled():
    from tests._guardrails_helm import run
    out = run(CHART, "--set", "global.clusterName=c1", "--set", "global.awsRegion=us-west-2",
              "--set-string", "guardrails.enabled=true")
    assert out.returncode != 0 and "awsAccountId" in out.stderr
def test_template_has_no_literal_account_or_region():
    text = (CHARTS / "agent-gateway/templates/guardrail-iam.yaml").read_text(encoding="utf-8")
    assert not re.search(r"\b\d{12}\b", text)
    assert not re.search(r"\b(us|eu|ap|sa|ca|me|af)-[a-z]+-\d\b", text)
EU = ["--set-string", "global.awsRegion=eu-central-1"]


def _profile_statement(*extra):
    st = _policy(render(CHART, *ON, *extra))["Statement"]
    return [s for s in st if s["Sid"] == "ApplyGuardrailProfile"]


def test_us_region_derives_the_us_profile():
    assert _profile_statement()[0]["Resource"] == ["arn:aws:bedrock:*:111122223333:guardrail-profile/us.guardrail.v1:0"]


def test_eu_region_without_a_profile_fails_and_names_the_region():
    from tests._guardrails_helm import run
    out = run(CHART, *ON, *EU)
    assert out.returncode != 0
    assert "eu-central-1" in out.stderr and "guardrails.crossRegion.profileId" in out.stderr
    assert "CLASSIC" in out.stderr


def test_eu_region_with_an_explicit_profile_renders():
    st = _profile_statement(*EU, "--set", "guardrails.crossRegion.profileId=eu.guardrail.v1:0")
    assert st[0]["Resource"] == ["arn:aws:bedrock:*:111122223333:guardrail-profile/eu.guardrail.v1:0"]


def test_classic_tier_in_an_eu_region_renders_without_a_profile():
    assert _profile_statement(*EU, "--set", "guardrails.tier=CLASSIC") == []


def test_both_charts_agree_on_tier_and_cross_region_profile():
    import yaml
    gw = yaml.safe_load((CHARTS / "agent-gateway/values.yaml").read_text())["guardrails"]
    xp = yaml.safe_load((CHARTS / "crossplane-agentcore/values.yaml").read_text())["guardrails"]
    assert gw["tier"] == xp["tier"]
    assert gw["crossRegion"] == xp["crossRegion"]


def test_both_charts_resolve_the_same_profile_for_the_same_region():
    from tests._guardrails_helm import render as render_chart
    for region in ("us-west-2", "us-east-1"):
        xp = render_chart("crossplane-agentcore", "--set", "global.eksClusterName=c1",
                          "--set-string", f"global.awsRegion={region}",
                          "--set-string", "guardrails.enabled=true", "--set-string", "guardrails.awsAccountId=111122223333")
        want = of_kind(xp, "Guardrail")[0]["spec"]["forProvider"]["crossRegionConfig"]["guardrailProfileIdentifier"]
        gw = render_chart(CHART, *ON, "--set-string", f"global.awsRegion={region}")
        st = [s for s in _policy(gw)["Statement"] if s["Sid"] == "ApplyGuardrailProfile"][0]
        assert want.endswith("/" + st["Resource"][0].split("/")[-1])
    ex = "guardrails.crossRegion.profileId=eu.guardrail.v1:0"
    xp = render_chart("crossplane-agentcore", "--set", "global.eksClusterName=c1", "--set-string", "global.awsRegion=eu-west-1",
                      "--set-string", "guardrails.enabled=true", "--set-string", "guardrails.awsAccountId=111122223333", "--set", ex)
    assert of_kind(xp, "Guardrail")[0]["spec"]["forProvider"]["crossRegionConfig"]["guardrailProfileIdentifier"].endswith("/eu.guardrail.v1:0")
    st = [s for s in _policy(render_chart(CHART, *ON, "--set-string", "global.awsRegion=eu-west-1", "--set", ex))["Statement"] if s["Sid"] == "ApplyGuardrailProfile"][0]
    assert st["Resource"][0].endswith("/eu.guardrail.v1:0")


# AI backend and per-profile routes (llm-backend.yaml, guardrail-routes.yaml).
import yaml  # noqa: E402
from tests._guardrails_helm import run  # noqa: E402
GATEWAY_HOST = "agentgateway-proxy.agentgateway-system.svc.cluster.local"
def _by_name(docs, kind):
    return {d["metadata"]["name"]: d for d in of_kind(docs, kind)}
def _llm(docs):
    out = []
    for d in docs:
        n = d["metadata"]["name"]
        if n.startswith("llm") and d["kind"] in ("HTTPRoute", "AgentgatewayPolicy", "AgentgatewayBackend"):
            out.append(d)
    return out
def test_flag_off_renders_no_llm_objects():
    assert _llm(render(CHART, *OFF)) == []
def test_flag_on_renders_one_backend_three_routes_three_access_policies():
    docs = render(CHART, *ON)
    llm = _llm(docs)
    assert [b["metadata"]["name"] for b in of_kind(llm, "AgentgatewayBackend")] == ["llm"]
    assert set(_by_name(llm, "HTTPRoute")) == {"llm-observe", "llm-standard", "llm-strict"}
    policies = _by_name(llm, "AgentgatewayPolicy")
    assert {n for n in policies if n.endswith("-access")} == {"llm-observe-access", "llm-standard-access", "llm-strict-access"}
    for d in llm:
        assert d["metadata"]["namespace"] == "agentgateway-system"
def test_backend_is_a_custom_provider_aimed_at_bifrost():
    backend = _by_name(render(CHART, *ON), "AgentgatewayBackend")["llm"]
    provider = backend["spec"]["ai"]["provider"]
    assert "openai" not in provider
    assert provider["host"] == "bifrost.bifrost.svc.cluster.local" and provider["port"] == 8080
    assert provider["custom"]["formats"] == [{"type": "Completions", "path": "/v1/chat/completions"}]
def test_routes_attach_to_the_gateway_and_rewrite_the_prefix():
    routes = _by_name(render(CHART, *ON), "HTTPRoute")
    for profile in ("observe", "standard", "strict"):
        r = routes[f"llm-{profile}"]["spec"]
        assert r["parentRefs"][0]["name"] == "agentgateway-proxy"
        assert r["parentRefs"][0]["namespace"] == "agentgateway-system"
        rule = r["rules"][0]
        assert rule["matches"][0]["path"] == {"type": "PathPrefix", "value": f"/llm/{profile}"}
        assert rule["filters"][0]["urlRewrite"]["path"] == {"type": "ReplacePrefixMatch", "replacePrefixMatch": "/"}
        assert rule["backendRefs"][0]["kind"] == "AgentgatewayBackend"
def test_every_route_matches_only_the_in_cluster_host():
    docs = render(CHART, "--set", "ingress.host=idp.example.test", *ON)
    ingress_hosts = {
        rule["host"]
        for ing in of_kind(docs, "Ingress")
        for rule in ing["spec"]["rules"]
    }
    assert ingress_hosts
    for route in _by_name(docs, "HTTPRoute").values():
        hosts = route["spec"].get("hostnames")
        if route["metadata"]["name"].startswith("llm-"):
            assert hosts == [GATEWAY_HOST]
            assert not (set(hosts) & ingress_hosts)
def _expr(docs, profile):
    p = _by_name(docs, "AgentgatewayPolicy")[f"llm-{profile}-access"]
    auth = p["spec"]["traffic"]["authorization"]
    assert auth["action"] == "Require"
    assert len(auth["policy"]["matchExpressions"]) == 1
    return auth["policy"]["matchExpressions"][0]
def test_profiles_at_or_above_the_default_admit_every_service_account():
    docs = render(CHART, *ON)
    for profile in ("standard", "strict"):
        assert _expr(docs, profile) == 'has(jwt.sub) && jwt.sub.startsWith("system:serviceaccount:")'
def test_weaker_profile_admits_nobody_without_a_grant():
    assert _expr(render(CHART, *ON), "observe") == "jwt.sub in []"
def test_weaker_profile_admits_only_granted_agents():
    docs = render(CHART, *ON, "--set", "guardrailAccess.observe.agents={team-a/agent-1,team-b/agent-2}")
    assert _expr(docs, "observe") == (
        'jwt.sub in ["system:serviceaccount:team-a:agent-1", "system:serviceaccount:team-b:agent-2"]'
    )
    assert _expr(docs, "standard").startswith("has(jwt.sub)")
def test_default_profile_moves_the_open_boundary():
    docs = render(CHART, *ON, "--set", "guardrails.defaultProfile=observe")
    assert _expr(docs, "observe").startswith("has(jwt.sub)")
    docs = render(CHART, *ON, "--set", "guardrails.defaultProfile=strict")
    assert _expr(docs, "standard") == "jwt.sub in []"
def test_bare_agent_name_in_guardrail_access_fails():
    out = run(CHART, *ON, "--set", "guardrailAccess.observe.agents={agent-1}")
    assert out.returncode != 0 and "<namespace>/<agent>" in out.stderr
def test_grant_for_an_open_profile_fails():
    out = run(CHART, *ON, "--set", "guardrailAccess.strict.agents={a/b}")
    assert out.returncode != 0 and "already admits every agent" in out.stderr
def test_grant_for_an_unknown_profile_fails():
    out = run(CHART, *ON, "--set", "guardrailAccess.nope.agents={a/b}")
    assert out.returncode != 0 and "not in guardrails.order" in out.stderr
def test_profile_must_be_in_the_order_and_set_failure_mode_and_scope():
    out = run(CHART, *ON, "--set", "guardrails.profiles.extra.action=Reject")
    assert out.returncode != 0 and "not listed in guardrails.order" in out.stderr
    out = run(CHART, *ON, "--set", "guardrails.profiles.strict.failureMode=")
    assert out.returncode != 0 and "failureMode" in out.stderr
    out = run(CHART, *ON, "--set", "guardrails.profiles.strict.scope=null")
    assert out.returncode != 0 and "scope" in out.stderr
def test_both_charts_name_the_same_profiles_in_the_same_order():
    gw = yaml.safe_load((CHARTS / "agent-gateway/values.yaml").read_text())["guardrails"]
    xp = yaml.safe_load((CHARTS / "crossplane-agentcore/values.yaml").read_text())["guardrails"]
    assert gw["order"] == xp["order"]
    assert set(gw["profiles"]) == set(xp["profiles"]) == set(gw["order"])
def test_flag_off_with_a_bad_catalog_still_renders_nothing():
    docs = render(CHART, *OFF, "--set", "guardrails.profiles.extra.action=Reject")
    assert _llm(docs) == []
# Metrics Service (proxy-metrics-service.yaml).
def _metrics_service(docs):
    return [d for d in of_kind(docs, "Service") if d["metadata"]["name"] == "agentgateway-proxy-metrics"]
def test_flag_off_renders_no_metrics_service():
    assert _metrics_service(render(CHART, *OFF)) == []
def test_flag_on_renders_a_cluster_ip_metrics_service():
    [svc] = _metrics_service(render(CHART, *ON))
    assert svc["metadata"]["namespace"] == "agentgateway-system"
    assert svc["spec"]["type"] == "ClusterIP"
    # D-5: the proxy pods carry the scrape annotations, so the Service must not, or the
    # same proxy is scraped twice.
    ann = svc["metadata"].get("annotations") or {}
    assert not [k for k in ann if k.partition("/")[0] == "prometheus.io"]
    assert svc["spec"]["selector"] == {
        "app.kubernetes.io/name": "agentgateway-proxy",
        "app.kubernetes.io/instance": "agentgateway-proxy",
    }
    assert [p["port"] for p in svc["spec"]["ports"]] == [15020]
    assert "nodePort" not in svc["spec"]["ports"][0]
# /llm stays off the public ingress (ingress.yaml).
HOST = ["--set", "ingress.host=idp.example.test"]
def _agents_ingress(docs):
    [ing] = [d for d in of_kind(docs, "Ingress") if d["metadata"]["name"] == "agentgateway-agents"]
    return ing
def test_flag_off_leaves_the_agents_ingress_without_an_llm_rule():
    ing = _agents_ingress(render(CHART, *OFF, *HOST))
    paths = [p["path"] for r in ing["spec"]["rules"] for p in r["http"]["paths"]]
    assert paths == ["/"]
    assert not any("block-llm" in k for k in ing["metadata"]["annotations"])
def test_flag_on_answers_llm_with_a_404_before_the_catch_all():
    ing = _agents_ingress(render(CHART, *ON, *HOST))
    paths = ing["spec"]["rules"][0]["http"]["paths"]
    assert [p["path"] for p in paths] == ["/llm", "/"]
    block = paths[0]["backend"]["service"]
    assert block == {"name": "block-llm", "port": {"name": "use-annotation"}}
    action = json.loads(ing["metadata"]["annotations"]["alb.ingress.kubernetes.io/actions.block-llm"])
    assert action["type"] == "fixed-response"
    assert action["fixedResponseConfig"]["statusCode"] == "404"
def test_the_primary_ingress_never_forwards_llm():
    docs = render(CHART, *ON, *HOST)
    primary = [d for d in of_kind(docs, "Ingress") if d["metadata"]["name"] == "agentgateway"][0]
    paths = [p["path"] for r in primary["spec"]["rules"] for p in r["http"]["paths"]]
    assert paths and not any(p == "/" or p.startswith("/llm") for p in paths)
def test_gateway_profile_override_that_is_an_arn_is_used_unchanged():
    arn = "arn:aws:bedrock:eu-west-1:111122223333:guardrail-profile/eu.guardrail.v1:0"
    docs = render(CHART, *ON, "--set-string", "global.awsRegion=eu-west-1", "--set", f"guardrails.crossRegion.profileId={arn}")
    st = [s for s in _policy(docs)["Statement"] if s["Sid"] == "ApplyGuardrailProfile"][0]
    assert st["Resource"] == [arn]
