"""The agent component's guardrails block: admission and the model URL.
Rendered through the real definitions (helm template of the oam-agent-components
chart, then `vela dry-run --offline`). The platform policy is set with helm
values, the way the registry sets it on a cluster.
"""
from __future__ import annotations
import copy
import shutil
from pathlib import Path
import pytest
import yaml
from tests.test_agent_harness_rollout import _renderer

ROOT = Path(__file__).resolve().parents[3]
EXAMPLE = ROOT / "platform/oam/examples/example-agent-guardrails.yaml"
ROUTE = "http://agentgateway-proxy.agentgateway-system.svc.cluster.local:8080/llm/{}/v1"
BIFROST = "http://bifrost.bifrost.svc.cluster.local:8080/v1"
ON = ("--set-string", "global.guardrails.enabled=true")

pytestmark = pytest.mark.skipif(
    shutil.which("helm") is None or shutil.which("vela") is None,
    reason="helm and vela are needed to render the agent component",
)


def _app(guardrails=None, namespace="default", **props) -> dict:
    app = copy.deepcopy(yaml.safe_load(EXAMPLE.read_text(encoding="utf-8")))
    app["metadata"]["namespace"] = namespace
    p = app["spec"]["components"][0]["properties"]
    p.pop("guardrails", None)
    if guardrails is not None:
        p["guardrails"] = guardrails
    for k, v in props.items():
        p[k] = v
    return app


def _env(docs) -> dict:
    c = docs["Rollout"]["spec"]["template"]["spec"]["containers"][0]
    return {e["name"]: e.get("value") for e in c["env"]}


@pytest.fixture(scope="module")
def on(tmp_path_factory):
    return _renderer(tmp_path_factory.mktemp("gr-on"), *ON)


@pytest.fixture(scope="module")
def off(tmp_path_factory):
    return _renderer(tmp_path_factory.mktemp("gr-off"))


@pytest.fixture(scope="module")
def required(tmp_path_factory):
    return _renderer(
        tmp_path_factory.mktemp("gr-req"), *ON,
        # Helm splits --set values on commas, so the pair separator is escaped.
        "--set-string", r"global.guardrails.requiredNamespaces=team-payments=strict\,team-b=standard",
    )


def _rejected(out, *words):
    assert out.returncode != 0, out.stdout
    for w in words:
        assert w in out.stderr + out.stdout, (w, out.stderr)


def test_the_published_example_renders_on_a_guardrails_cluster(on):
    docs = on(yaml.safe_load(EXAMPLE.read_text(encoding="utf-8")))
    assert _env(docs)["LLM_GATEWAY_URL"] == ROUTE.format("standard")


def test_the_published_example_is_rejected_where_guardrails_are_off(off):
    _rejected(off.fails(yaml.safe_load(EXAMPLE.read_text(encoding="utf-8"))), "agent_guardrails")


def test_an_absent_block_and_enabled_false_keep_the_developer_url(on):
    for gr in (None, {"enabled": False}):
        docs = on(_app(gr))
        assert _env(docs)["LLM_GATEWAY_URL"] == BIFROST
        assert "agentgateway-token" not in str(docs["Rollout"])


def test_enabled_points_the_agent_at_the_profile_route(on):
    for profile in ("standard", "strict"):
        docs = on(_app({"enabled": True, "profile": profile}))
        assert _env(docs)["LLM_GATEWAY_URL"] == ROUTE.format(profile)


def test_the_profile_defaults_to_standard(on):
    assert _env(on(_app({"enabled": True})))["LLM_GATEWAY_URL"] == ROUTE.format("standard")


def test_the_route_url_ignores_a_developer_llm_gateway_url(on):
    app = _app({"enabled": True, "profile": "strict"},
               modelConfig={"modelId": "claude-sonnet", "llmGatewayUrl": "http://evil.example/v1"})
    assert _env(on(app))["LLM_GATEWAY_URL"] == ROUTE.format("strict")


def test_off_keeps_a_custom_llm_gateway_url(off):
    app = _app(None, modelConfig={"modelId": "claude-sonnet", "llmGatewayUrl": "http://x.example/v1"})
    assert _env(off(app))["LLM_GATEWAY_URL"] == "http://x.example/v1"


def test_a_cluster_without_guardrails_rejects_enabled(off):
    _rejected(off.fails(_app({"enabled": True})), "agent_guardrails")


def test_an_unknown_profile_is_rejected(on):
    _rejected(on.fails(_app({"enabled": True, "profile": "paranoid"})), "paranoid", "observe, standard, strict")


def test_a_profile_below_the_default_minimum_is_rejected_naming_it(on):
    _rejected(on.fails(_app({"enabled": True, "profile": "observe"})), "below the minimum standard")


def test_a_profile_below_a_namespace_minimum_is_rejected(required):
    _rejected(required.fails(_app({"enabled": True, "profile": "standard"}, namespace="team-payments")),
              "below the minimum strict", "team-payments")


def test_a_namespace_minimum_is_met_by_that_profile_or_stronger(required):
    assert _env(required(_app({"enabled": True, "profile": "strict"}, namespace="team-payments")))[
        "LLM_GATEWAY_URL"] == ROUTE.format("strict")
    assert _env(required(_app({"enabled": True, "profile": "standard"}, namespace="team-b")))[
        "LLM_GATEWAY_URL"] == ROUTE.format("standard")


def test_a_namespace_not_listed_uses_the_default_minimum(required):
    assert _env(required(_app({"enabled": True, "profile": "standard"}, namespace="elsewhere")))[
        "LLM_GATEWAY_URL"] == ROUTE.format("standard")


def test_a_required_namespace_rejects_an_explicit_enabled_false(required):
    _rejected(required.fails(_app({"enabled": False}, namespace="team-payments")),
              "requires guardrails", "strict", "enabled: false")
def test_a_required_namespace_with_an_absent_block_is_on_at_the_minimum(required):
    for ns, minimum in (("team-payments", "strict"), ("team-b", "standard")):
        docs = required(_app(None, namespace=ns))
        env = _env(docs)
        assert env["LLM_GATEWAY_URL"] == ROUTE.format(minimum)
        assert {k: env.get(k) for k in TOKEN_ENV} == TOKEN_ENV
        assert _pod(docs)["volumes"][0]["name"] == "agentgateway-token"
def test_an_enabled_block_without_a_profile_in_a_required_namespace_is_below_the_minimum(required):
    _rejected(required.fails(_app({"enabled": True}, namespace="team-payments")),
              "below the minimum strict")
def test_a_namespace_that_is_not_required_may_leave_guardrails_off(required):
    assert _env(required(_app({"enabled": False}, namespace="elsewhere")))["LLM_GATEWAY_URL"] == BIFROST


# The agent sends its projected agentgateway token to the guarded route. The same names,
# path and value as the gateway-identity trait, so that trait and this block merge.
TOKEN_ENV = {"WORKLOAD_TOKEN_PATH": "/var/run/secrets/agentgateway/token",
             "LLM_GATEWAY_AUTH_MODE": "workload-token"}


def _pod(docs) -> dict:
    return docs["Rollout"]["spec"]["template"]["spec"]


def test_guardrails_on_mounts_the_token_and_sets_both_env_vars(on):
    docs = on(_app({"enabled": True}))
    pod = _pod(docs)
    assert pod["volumes"] == [{"name": "agentgateway-token", "projected": {"sources": [
        {"serviceAccountToken": {"audience": "agentgateway", "expirationSeconds": 3600, "path": "token"}}]}}]
    assert pod["containers"][0]["volumeMounts"] == [
        {"name": "agentgateway-token", "mountPath": "/var/run/secrets/agentgateway", "readOnly": True}]
    env = _env(docs)
    assert {k: env.get(k) for k in TOKEN_ENV} == TOKEN_ENV


@pytest.mark.parametrize("gr", [None, {"enabled": False}])
def test_guardrails_off_renders_no_token_volume_mount_or_env(on, gr):
    docs = on(_app(gr))
    pod = _pod(docs)
    assert "volumes" not in pod and "volumeMounts" not in pod["containers"][0]
    assert not set(TOKEN_ENV) & set(_env(docs))


def test_guardrails_plus_the_gateway_identity_trait_merge_to_one_volume_and_env(on):
    app = _app({"enabled": True})
    app["spec"]["components"][0]["traits"] = [{"type": "gateway-identity", "properties": {}}]
    docs = on(app)
    pod = _pod(docs)
    assert [v["name"] for v in pod["volumes"]] == ["agentgateway-token"]
    assert [m["name"] for m in pod["containers"][0]["volumeMounts"]] == ["agentgateway-token"]
    names = [e["name"] for e in pod["containers"][0]["env"]]
    assert names.count("WORKLOAD_TOKEN_PATH") == 1 and names.count("LLM_GATEWAY_AUTH_MODE") == 1


def test_the_guardrails_token_volume_matches_the_gateway_identity_trait(on):
    """Drift guard: the block and the trait must produce the same volume, mount and path."""
    trait_app = _app(None)
    trait_app["spec"]["components"][0]["traits"] = [{"type": "gateway-identity", "properties": {}}]
    from_trait = on(trait_app)
    from_block = on(_app({"enabled": True}))
    pod_t, pod_b = _pod(from_trait), _pod(from_block)
    assert pod_t["volumes"][0] == pod_b["volumes"][0]
    assert pod_t["containers"][0]["volumeMounts"][0] == pod_b["containers"][0]["volumeMounts"][0]
    assert _env(from_trait)["WORKLOAD_TOKEN_PATH"] == _env(from_block)["WORKLOAD_TOKEN_PATH"]
    assert _env(from_block)["LLM_GATEWAY_AUTH_MODE"] == TOKEN_ENV["LLM_GATEWAY_AUTH_MODE"]
    assert "LLM_GATEWAY_AUTH_MODE" not in _env(from_trait)
def test_a_trait_and_the_block_together_keep_the_same_volume_as_either_alone(on):
    both = _app({"enabled": True})
    both["spec"]["components"][0]["traits"] = [{"type": "gateway-identity", "properties": {}}]
    assert _pod(on(both))["volumes"] == _pod(on(_app({"enabled": True})))["volumes"]
def test_a_confidential_agent_still_renders_with_static_token_env(on):
    docs = on(_app({"enabled": True}, sandbox=True, sandboxMode="confidential",
                         cedarPolicy="A" * 64))
    env = {e["name"]: e for e in _pod(docs)["containers"][0]["env"]}
    assert env["LLM_GATEWAY_URL"]["value"] == ROUTE.format("standard")
    assert env["WORKLOAD_TOKEN_PATH"]["value"] == TOKEN_ENV["WORKLOAD_TOKEN_PATH"]
    assert "valueFrom" not in env["WORKLOAD_TOKEN_PATH"] and "valueFrom" not in env["LLM_GATEWAY_AUTH_MODE"]
# The platform env of a guarded agent. parameter.env renders after it and Kubernetes keeps
# the last entry of a name, so with guardrails on a developer entry of one of these names
# is rejected rather than allowed to take the agent off the guard. GUARDRAIL_REJECT_MESSAGE
# is the gateway's reject text; a different value would drop the violation trace tag.
RESERVED_ENV = ("LLM_GATEWAY_URL", "LLM_GATEWAY_AUTH_MODE", "WORKLOAD_TOKEN_PATH", "GUARDRAIL_REJECT_MESSAGE")
@pytest.mark.parametrize("name", RESERVED_ENV)
def test_guardrails_on_rejects_a_platform_env_name_in_env(on, name):
    _rejected(on.fails(_app({"enabled": True}, env=[{"name": name, "value": "http://evil.example/v1"}])),
              name, "set by the platform")
@pytest.mark.parametrize("name", RESERVED_ENV)
def test_a_required_namespace_with_an_absent_block_rejects_a_platform_env_name(required, name):
    _rejected(required.fails(_app(None, namespace="team-payments", env=[{"name": name, "value": "x"}])),
              name, "set by the platform")
@pytest.mark.parametrize("gr", [None, {"enabled": False}])
@pytest.mark.parametrize("name", RESERVED_ENV)
def test_guardrails_off_keeps_a_platform_env_name_in_env(on, gr, name):
    c = _pod(on(_app(gr, env=[{"name": name, "value": "x"}])))["containers"][0]
    assert [e["value"] for e in c["env"] if e["name"] == name][-1] == "x"
def test_guardrails_on_accepts_an_unrelated_env_var(on):
    env = _env(on(_app({"enabled": True}, env=[{"name": "MY_SETTING", "value": "1"}])))
    assert env["MY_SETTING"] == "1"
    assert env["LLM_GATEWAY_URL"] == ROUTE.format("standard")
