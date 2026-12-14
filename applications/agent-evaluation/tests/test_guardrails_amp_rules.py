"""Guardrail rules evaluated in AMP (design D-2): the RuleGroupNamespace in
templates/guardrail-amp-rules.yaml, modeled on appmod-blueprints observability-aws."""
from __future__ import annotations
import re
import shutil
import subprocess
from pathlib import Path
import pytest
import yaml
from tests._guardrails_helm import CHARTS, needs_helm, of_kind, render, run
pytestmark = needs_helm
CHART = "agent-gateway"
XP = ["--api-versions", "amp.aws.upbound.io/v1beta1/RuleGroupNamespace"]
PROM = ["--api-versions", "monitoring.coreos.com/v1/PrometheusRule"]
BASE = ["--set", "global.clusterName=c1", "--set", "global.awsRegion=us-west-2",
        "--set-string", "global.awsAccountId=111122223333"]
ON = BASE + ["--set-string", "guardrails.enabled=true"]
AMP = ON + ["--set", "guardrails.amp.rules.enabled=true", "--set", "guardrails.amp.resourcePrefix=pfx",
            "--set", "guardrails.amp.workspaceRefName=pfx-amp"]
needs_promtool = pytest.mark.skipif(shutil.which("promtool") is None, reason="promtool is not installed")


def _ns(docs):
    return of_kind(docs, "RuleGroupNamespace")


def _groups(ns):
    return yaml.safe_load(ns["spec"]["forProvider"]["data"])["groups"]


def test_rules_off_by_default_even_with_the_api():
    assert _ns(render(CHART, *ON, *XP)) == []


def test_flag_off_renders_nothing():
    assert _ns(render(CHART, *BASE, *AMP[len(ON):], *XP)) == []


@pytest.mark.parametrize("value", ["false", "False", ""])
def test_the_string_false_from_the_registry_renders_nothing(value):
    # The registry template renders the flag as a string; "false" is truthy in Helm.
    args = [*ON, "--set-string", f"guardrails.amp.rules.enabled={value}",
            "--set", "guardrails.amp.resourcePrefix=pfx", "--set", "guardrails.amp.workspaceRefName=pfx-amp"]
    assert _ns(render(CHART, *args, *XP)) == []


def test_the_string_true_from_the_registry_renders_one_namespace():
    args = [*ON, "--set-string", "guardrails.amp.rules.enabled=true",
            "--set", "guardrails.amp.resourcePrefix=pfx", "--set", "guardrails.amp.workspaceRefName=pfx-amp"]
    assert len(_ns(render(CHART, *args, *XP))) == 1


def test_without_the_crossplane_api_nothing_renders_and_the_chart_still_renders():
    docs = render(CHART, *AMP)
    assert _ns(docs) == []
    assert of_kind(docs, "HTTPRoute")


def test_one_namespace_references_the_workspace_like_appmod():
    (ns,) = _ns(render(CHART, *AMP, *XP))
    assert ns["apiVersion"] == "amp.aws.upbound.io/v1beta1"
    assert ns["metadata"]["name"] == "pfx-oap-agent-guardrails"
    assert ns["metadata"]["annotations"]["crossplane.io/external-name"] == "pfx-oap-agent-guardrails"
    assert ns["metadata"]["annotations"]["argocd.argoproj.io/sync-options"] == "SkipDryRunOnMissingResource=true"
    assert ns["metadata"]["annotations"]["argocd.argoproj.io/sync-wave"] == "2"
    assert ns["spec"]["providerConfigRef"] == {"name": "default"}
    fp = ns["spec"]["forProvider"]
    assert fp["workspaceIdRef"] == {"name": "pfx-amp"}
    assert fp["region"] == "us-west-2"


def test_template_hardcodes_no_account_region_or_arn():
    text = (CHARTS / "agent-gateway/templates/guardrail-amp-rules.yaml").read_text()
    assert not re.search(r"\b\d{12}\b|arn:aws|\b[a-z]{2}-[a-z]+-\d\b", text)


def test_the_groups_equal_the_prometheusrule_groups():
    docs = render(CHART, *AMP, *XP, *PROM)
    (ns,) = _ns(docs)
    (rule,) = of_kind(docs, "PrometheusRule")
    assert _groups(ns) == rule["spec"]["groups"]


def test_the_groups_hold_the_recording_rules_info_and_the_three_alerts():
    (ns,) = _ns(render(CHART, *AMP, *XP))
    groups = _groups(ns)
    assert [g["name"] for g in groups] == [
        "oap-agent-guardrail", "oap-agent-guardrail-info", "oap-agent-guardrail-alerts"]
    rules = [r for g in groups for r in g["rules"]]
    assert "oap_agent_guardrail_requests_total" in {r.get("record") for r in rules}
    assert {r["alert"] for r in rules if "alert" in r} >= {
        "GuardrailFailClosedRefusals", "GuardrailFailOpenFired", "GuardrailDataStale"}
    # Prometheus label templates survive helm untouched.
    assert any("{{ $labels." in r.get("annotations", {}).get("summary", "") for r in rules if "alert" in r)


@pytest.mark.parametrize("key", ["workspaceRefName", "resourcePrefix"])
def test_an_empty_workspace_or_prefix_fails_and_names_the_key(key):
    args = [*ON, "--set", "guardrails.amp.rules.enabled=true"]
    other = {"workspaceRefName": "resourcePrefix=pfx", "resourcePrefix": "workspaceRefName=pfx-amp"}[key]
    out = run(CHART, *args, "--set", f"guardrails.amp.{other}", *XP)
    assert out.returncode != 0 and key in out.stderr


def test_an_unknown_deliberate_fail_open_profile_fails_the_amp_render():
    out = run(CHART, *AMP, *XP, "--set", "guardrails.alerts.deliberateFailOpen={nope}")
    assert out.returncode != 0 and "nope" in out.stderr


def test_the_prometheusrule_path_is_kept_for_prometheus_operator_clusters():
    docs = render(CHART, *ON, *PROM)
    assert len(of_kind(docs, "PrometheusRule")) == 1 and _ns(docs) == []


def test_the_registry_turns_the_rules_on_for_the_control_plane_only():
    reg = (Path(__file__).resolve().parents[3] / "gitops/addons/registry/gateway.yaml").read_text()
    amp = yaml.safe_load(reg)["agent-gateway"]["valuesObject"]["guardrails"]["amp"]
    assert 'eq (index .metadata.labels "environment") "control-plane"' in amp["rules"]["enabled"]
    assert "resource_prefix" in amp["resourcePrefix"] and amp["workspaceRefName"].count("-amp") == 1


@needs_promtool
def test_promtool_accepts_the_namespace_data(tmp_path):
    (ns,) = _ns(render(CHART, *AMP, *XP))
    path = tmp_path / "rules.yaml"
    path.write_text(ns["spec"]["forProvider"]["data"], encoding="utf-8")
    out = subprocess.run(["promtool", "check", "rules", str(path)], capture_output=True, text=True)
    assert out.returncode == 0, out.stdout + out.stderr
