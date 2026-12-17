"""One platform value is the guardrail reject message in the gateway and in guarded agents.

A guarded agent tags a refused trace when the 403 body contains the gateway's reject
message. If the agent were told a different text, the tag would be dropped. So the
registry passes one value (the cluster-secret annotation agent_guardrails_reject_message,
with the chart default when absent) to agent-gateway guardrails.rejectMessage and to
oam-agent-components global.guardrails.rejectMessage. These tests render both charts from
that value, including text with quotes, backslashes and a newline, which reaches CUE through
Helm text substitution.
"""
from __future__ import annotations

import shutil
import subprocess
from pathlib import Path

import pytest
import yaml

from tests._guardrails_helm import CHARTS, needs_helm, render
from tests.test_agent_harness_rollout import _renderer
from tests.test_guardrails_admission import _app, _env

ROOT = Path(__file__).resolve().parents[3]
REGISTRY = ROOT / "gitops/addons/registry"
DEFAULT = "The request was blocked by the platform guardrail."
# Quotes, a backslash, a CUE interpolation, a Helm action, a newline and non-ASCII text.
HARD = 'Blocked: "no" \\ \\(1+1) {{ x }} \'q\'\nline two \u00e9'

needs_vela = pytest.mark.skipif(shutil.which("vela") is None, reason="vela is not installed")
GATEWAY_ON = ["--set", "global.clusterName=c1", "--set", "global.awsRegion=us-west-2",
              "--set-string", "global.awsAccountId=111122223333",
              "--set-string", "guardrails.enabled=true"]


def _values_file(tmp: Path, message: str | None) -> list[str]:
    path = tmp / "reject.yaml"
    if message is None:
        path.write_text("{}\n", encoding="utf-8")
    else:
        path.write_text(yaml.safe_dump({
            "guardrails": {"rejectMessage": message},
            "global": {"guardrails": {"rejectMessage": message}},
        }), encoding="utf-8")
    return ["-f", str(path)]


def _gateway_messages(tmp: Path, message: str | None) -> set[str]:
    docs = render("agent-gateway", *GATEWAY_ON, *_values_file(tmp, message))
    found = set()
    for d in docs:
        if d["kind"] != "AgentgatewayPolicy":
            continue
        for g in ((d["spec"].get("backend") or {}).get("ai") or {}).get("promptGuard", {}).get("request", []):
            found.add(g["response"]["message"])
    return found


ON_BLOCK = {"enabled": True}


def _agent_env(tmp: Path, message: str | None, guardrails=ON_BLOCK) -> dict:
    render_app = _renderer(tmp / "r", "--set-string", "global.guardrails.enabled=true",
                           *_values_file(tmp, message))
    return _env(render_app(_app(guardrails)))


def test_chart_defaults_are_the_same_text():
    gw = yaml.safe_load((CHARTS / "agent-gateway/values.yaml").read_text())["guardrails"]
    oam = yaml.safe_load((CHARTS / "oam-agent-components/values.yaml").read_text())["global"]["guardrails"]
    assert gw["rejectMessage"] == oam["rejectMessage"] == DEFAULT


def _expression(file: str, key: str, *path: str) -> str:
    node = yaml.safe_load((REGISTRY / file).read_text(encoding="utf-8"))[key]["valuesObject"]
    for p in path:
        node = node[p]
    return node


def _expressions() -> dict:
    return {
        "agent-gateway": _expression("gateway.yaml", "agent-gateway", "guardrails", "rejectMessage"),
        "oam-agent-components": _expression("agentcore.yaml", "oam-agent-components", "global",
                                            "guardrails", "rejectMessage"),
    }


def test_both_registry_entries_use_one_expression_and_the_chart_default():
    exprs = _expressions()
    assert len(set(exprs.values())) == 1
    expr = next(iter(exprs.values()))
    assert "agent_guardrails_reject_message" in expr and DEFAULT in expr


def _evaluate(expression: str, annotations: dict, tmp: Path) -> str:
    """Evaluate a registry template with .metadata.annotations set, as ArgoCD does.

    ArgoCD types annotations as map[string]string, so an absent key is "" (a helm values
    map would give nil); an absent annotation is passed as "". The result is read back
    through toJson, so a message with quotes or a newline survives the round trip.
    """
    inner = expression.removeprefix("{{").removesuffix("}}").strip()
    chart = tmp / "expr"
    (chart / "templates").mkdir(parents=True, exist_ok=True)
    (chart / "Chart.yaml").write_text("apiVersion: v2\nname: expr\nversion: 0.0.0\n", encoding="utf-8")
    (chart / "templates/out.yaml").write_text(
        "{{- with .Values.cluster }}value: {{ toJson (" + inner + ") }}{{ end }}\n", encoding="utf-8")
    values = tmp / "annotations.yaml"
    values.write_text(yaml.safe_dump({"cluster": {"metadata": {"annotations": annotations}}}), encoding="utf-8")
    out = subprocess.run(["helm", "template", "e", str(chart), "-f", str(values)],
                         check=True, capture_output=True, text=True).stdout
    return next(d for d in yaml.safe_load_all(out) if d)["value"]


@needs_helm
@pytest.mark.parametrize("annotations, expected", [
    ({}, DEFAULT),
    ({"agent_guardrails_reject_message": ""}, DEFAULT),
    ({"agent_guardrails_reject_message": "Blocked by policy X."}, "Blocked by policy X."),
    ({"agent_guardrails_reject_message": HARD}, HARD),
])
def test_the_two_registry_entries_cannot_disagree(tmp_path, annotations, expected):
    values = {name: _evaluate(expr, {"agent_guardrails_reject_message": ""} | annotations, tmp_path / name)
              for name, expr in _expressions().items()}
    assert set(values.values()) == {expected}, values


@needs_helm
def test_the_gateway_default_is_unchanged(tmp_path):
    assert _gateway_messages(tmp_path, None) == {DEFAULT}


@needs_helm
@needs_vela
def test_default_message_is_the_same_in_the_gateway_and_the_agent(tmp_path):
    assert _gateway_messages(tmp_path, None) == {DEFAULT}
    assert _agent_env(tmp_path, None)["GUARDRAIL_REJECT_MESSAGE"] == DEFAULT


@needs_helm
@needs_vela
def test_a_custom_message_set_once_reaches_the_gateway_and_the_agent(tmp_path):
    custom = "Blocked by policy X."
    assert _gateway_messages(tmp_path, custom) == {custom}
    assert _agent_env(tmp_path, custom)["GUARDRAIL_REJECT_MESSAGE"] == custom


@needs_helm
@needs_vela
def test_quotes_backslashes_and_newlines_render_exactly_in_both(tmp_path):
    assert _gateway_messages(tmp_path, HARD) == {HARD}
    env = _agent_env(tmp_path, HARD)
    assert env["GUARDRAIL_REJECT_MESSAGE"] == HARD
    # Nothing was injected: the other platform env is unchanged.
    assert env["WORKLOAD_TOKEN_PATH"] == "/var/run/secrets/agentgateway/token"


@needs_helm
@needs_vela
def test_a_required_namespace_with_an_absent_block_gets_the_message(tmp_path):
    render_app = _renderer(tmp_path / "r", "--set-string", "global.guardrails.enabled=true",
                           "--set-string", r"global.guardrails.requiredNamespaces=team-payments=strict",
                           *_values_file(tmp_path, "Blocked by policy X."))
    env = _env(render_app(_app(None, namespace="team-payments")))
    assert env["GUARDRAIL_REJECT_MESSAGE"] == "Blocked by policy X."


@needs_helm
@needs_vela
@pytest.mark.parametrize("gr", [None, {"enabled": False}])
def test_guardrails_off_renders_no_reject_message_env(tmp_path, gr):
    assert "GUARDRAIL_REJECT_MESSAGE" not in _agent_env(tmp_path, "Blocked by policy X.", gr)


# A developer env entry GUARDRAIL_REJECT_MESSAGE is rejected with guardrails on, and kept
# with them off: RESERVED_ENV in test_guardrails_admission.py.
