"""agent-gateway static /mcp route: rendered only when mcpBackend.targets is set (issue #129)."""
from __future__ import annotations
import yaml
from tests._guardrails_helm import CHARTS, ROOT, needs_helm, of_kind, render
pytestmark = needs_helm
CHART = "agent-gateway"
BASE = ["--set", "global.clusterName=c1", "--set", "global.awsRegion=us-west-2",
        "--set-string", "global.awsAccountId=111122223333"]
AUTH = ["--set", "mcpAuth.enabled=true"]
CONTROL_PLANE = ROOT / "gitops/overlays/environments/control-plane/agent-gateway/values.yaml"
STATIC = {"mcp-servers-route", "mcp-servers-backend", "mcp-server-authn"}
TARGETS = {"mcpBackend": {"targets": [
    {"name": "code", "host": "code.example.svc.cluster.local", "port": 8080, "protocol": "StreamableHTTP"},
    {"name": "browser", "host": "browser.example.svc.cluster.local", "port": 8080, "protocol": "StreamableHTTP"},
]}}


def _names(docs):
    return {d["metadata"]["name"] for d in docs}


def _targets_file(tmp_path):
    f = tmp_path / "targets.yaml"
    f.write_text(yaml.safe_dump(TARGETS))
    return str(f)


def test_chart_default_has_no_static_targets():
    values = yaml.safe_load((CHARTS / CHART / "values.yaml").read_text())
    assert values["mcpBackend"]["targets"] == []


def test_default_render_has_no_static_mcp_objects():
    assert not STATIC & _names(render(CHART, *BASE))
    assert not STATIC & _names(render(CHART, *BASE, *AUTH))


def test_control_plane_overlay_sets_no_targets_and_renders_no_route():
    overlay = yaml.safe_load(CONTROL_PLANE.read_text()) or {}
    assert not (overlay.get("mcpBackend") or {}).get("targets")
    assert not STATIC & _names(render(CHART, *BASE, "-f", str(CONTROL_PLANE)))
    assert not STATIC & _names(render(CHART, *BASE, "-f", str(CONTROL_PLANE), *AUTH))


def test_targets_set_renders_backend_and_route(tmp_path):
    docs = render(CHART, *BASE, "-f", _targets_file(tmp_path))
    backend = [d for d in of_kind(docs, "AgentgatewayBackend") if d["metadata"]["name"] == "mcp-servers-backend"]
    assert [t["name"] for t in backend[0]["spec"]["mcp"]["targets"]] == ["code", "browser"]
    route = [d for d in of_kind(docs, "HTTPRoute") if d["metadata"]["name"] == "mcp-servers-route"][0]
    paths = [m["path"]["value"] for m in route["spec"]["rules"][0]["matches"]]
    assert paths[:2] == ["/sse", "/mcp"] and route["spec"]["rules"][0]["backendRefs"][0]["name"] == "mcp-servers-backend"
    assert "mcp-server-authn" not in _names(docs)


def test_mcp_auth_policy_needs_targets_and_points_at_the_backend(tmp_path):
    docs = render(CHART, *BASE, "-f", _targets_file(tmp_path), *AUTH)
    policy = [d for d in of_kind(docs, "AgentgatewayPolicy") if d["metadata"]["name"] == "mcp-server-authn"][0]
    assert policy["spec"]["targetRefs"][0]["name"] == "mcp-servers-backend"
    assert "mcp-servers-backend" in _names(of_kind(docs, "AgentgatewayBackend"))


GOLDEN_VALUES = ROOT / "applications/agent-evaluation/tests/fixtures/agent-gateway-mcp-targets.yaml"
GOLDEN = GOLDEN_VALUES.with_name("agent-gateway-mcp-targets.golden.yaml")


def test_render_with_targets_is_byte_identical_to_the_pre_129_render():
    # The golden file is the chart render from before #129 (targets were always rendered)
    # with the same values. Setting targets must restore exactly that output.
    from tests._guardrails_helm import render_text
    assert render_text(CHART, "-f", str(GOLDEN_VALUES)) == GOLDEN.read_text()
