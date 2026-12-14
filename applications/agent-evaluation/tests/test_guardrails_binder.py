"""Prompt guard policies and the Job that binds guardrail IDs into them."""
from __future__ import annotations
import importlib.util
import json
import re
from pathlib import Path
import pytest
import yaml
from tests._guardrails_helm import CHARTS, ROOT, needs_helm, of_kind, render, render_text
SCRIPT = CHARTS / "agent-gateway/files/bind-guardrails.py"
spec = importlib.util.spec_from_file_location("bind_guardrails", SCRIPT)
b = importlib.util.module_from_spec(spec)
spec.loader.exec_module(b)
CHART = "agent-gateway"
OFF = ["--set", "global.clusterName=c1", "--set", "global.awsRegion=us-west-2",
       "--set-string", "global.awsAccountId=111122223333"]
ON = OFF + ["--set-string", "guardrails.enabled=true"]
def _guards(docs):
    return {d["metadata"]["name"]: d for d in of_kind(docs, "AgentgatewayPolicy")
            if d["metadata"]["name"].endswith("-guard")}
@needs_helm
def test_flag_off_renders_no_guard_or_binder():
    text = render_text(CHART, *OFF)
    assert "guardrail-binder" not in text and "promptGuard" not in text
@needs_helm
def test_every_guard_is_request_only_bedrock_fail_closed_with_explicit_scope():
    guards = _guards(render(CHART, *ON))
    assert set(guards) == {"llm-observe-guard", "llm-standard-guard", "llm-strict-guard"}
    for name, d in guards.items():
        pg = d["spec"]["backend"]["ai"]["promptGuard"]
        assert set(pg) == {"request"}  # no response side, no streaming switch
        assert len(pg["request"]) == 1
        entry = pg["request"][0]
        assert "webhook" not in entry
        assert set(entry) == {"bedrockGuardrails", "scope", "response"}
        bg = entry["bedrockGuardrails"]
        assert bg["failureMode"] == "FailClosed"
        assert entry["scope"] == ["Messages", "ToolOutput"]
        assert bg["region"] == "us-west-2"
        assert bg["policies"] == {"auth": {"aws": {}}}
        assert bg["identifier"] == "pending" and bg["version"] == "pending"
        assert d["metadata"]["namespace"] == "agentgateway-system"
        assert d["spec"]["targetRefs"][0]["name"] == name[: -len("-guard")]
@needs_helm
def test_only_observe_audits():
    guards = _guards(render(CHART, *ON))
    actions = {n: g["spec"]["backend"]["ai"]["promptGuard"]["request"][0]["bedrockGuardrails"]["action"]
               for n, g in guards.items()}
    assert actions == {"llm-observe-guard": "Audit", "llm-standard-guard": "Reject", "llm-strict-guard": "Reject"}
@needs_helm
def test_missing_explicit_fields_fail_the_render():
    from tests._guardrails_helm import run
    out = run(CHART, *ON, "--set", "guardrails.profiles.standard.failureMode=")
    assert out.returncode != 0 and "failureMode" in out.stderr
@needs_helm
def test_binder_renders_least_privilege_rbac_and_hook():
    docs = render(CHART, *ON)
    cr = of_kind(docs, "ClusterRole")[0]["rules"]
    assert cr == [{"apiGroups": ["bedrock.aws.upbound.io"], "resources": ["guardrails", "guardrailversions"],
                   "resourceNames": ["c1-observe", "c1-standard", "c1-strict"], "verbs": ["get"]}]
    role = of_kind(docs, "Role")[0]
    assert role["metadata"]["namespace"] == "agentgateway-system"
    assert role["rules"][0]["verbs"] == ["get", "patch"]
    assert role["rules"][0]["resourceNames"] == ["llm-observe-guard", "llm-standard-guard", "llm-strict-guard"]
    job = of_kind(docs, "Job")[0]
    assert job["metadata"]["annotations"]["argocd.argoproj.io/hook"] == "PostSync"
    assert len(of_kind(docs, "CronJob")) == 1
    cm = of_kind(docs, "ConfigMap")[0]
    assert cm["data"]["bind-guardrails.py"].startswith('"""Binds the Bedrock guardrail')
def _cm_profiles(docs):
    cm = next(d for d in of_kind(docs, "ConfigMap") if d["metadata"]["name"] == "guardrail-binder")
    return json.loads(cm["data"]["profiles.json"])
@needs_helm
def test_binder_reads_its_profiles_from_the_configmap_in_the_hook_and_the_cronjob():
    docs = render(CHART, *ON)
    for kind in ("Job", "CronJob"):
        d = next(x for x in of_kind(docs, kind) if x["metadata"]["name"] == "guardrail-binder")
        pod = d["spec"]["template"]["spec"] if kind == "Job" else d["spec"]["jobTemplate"]["spec"]["template"]["spec"]
        env = {e["name"]: e.get("value") for e in pod["containers"][0]["env"]}
        assert env["GUARDRAIL_PROFILES_FILE"] == "/scripts/profiles.json" and "GUARDRAIL_PROFILES" not in env, kind
        assert pod["volumes"] == [{"name": "script", "configMap": {"name": "guardrail-binder"}}], kind
@needs_helm
def test_configmap_holds_the_desired_guard_item_of_every_profile():
    docs = render(CHART, *ON)
    profiles = {p["profile"]: p for p in _cm_profiles(docs)}
    guards = _guards(docs)
    assert set(profiles) == {"observe", "standard", "strict"}
    for name, p in profiles.items():
        assert p["policy"] == f"llm-{name}-guard" and p["guardrail"] == f"c1-{name}"
        guard = p["guard"]
        assert "identifier" not in guard["bedrockGuardrails"] and "version" not in guard["bedrockGuardrails"]
        # The item the binder writes equals what the policy renders, minus the placeholders.
        rendered = json.loads(json.dumps(guards[p["policy"]]["spec"]["backend"]["ai"]["promptGuard"]["request"][0]))
        assert rendered["bedrockGuardrails"].pop("identifier") == "pending"
        assert rendered["bedrockGuardrails"].pop("version") == "pending"
        assert guard == rendered, name
    assert profiles["observe"]["guard"]["bedrockGuardrails"]["action"] == "Audit"
    assert profiles["strict"]["guard"]["bedrockGuardrails"]["failureMode"] == "FailClosed"
@needs_helm
def test_a_values_change_reaches_the_configmap():
    docs = render(CHART, *ON, "--set", "guardrails.profiles.standard.scope={SystemPrompt,Messages,ToolOutput}",
                  "--set", "guardrails.profiles.standard.failureMode=FailOpen")
    std = next(p for p in _cm_profiles(docs) if p["profile"] == "standard")["guard"]
    assert std["scope"] == ["SystemPrompt", "Messages", "ToolOutput"]
    assert std["bedrockGuardrails"]["failureMode"] == "FailOpen"
@needs_helm
def test_only_the_guard_policies_carry_a_prompt_guard_list():
    # The registry ignores /spec/backend/ai/promptGuard/request on every AgentgatewayPolicy of
    # the app; only the guard policies may have it.
    for d in of_kind(render(CHART, *ON), "AgentgatewayPolicy"):
        has = "promptGuard" in json.dumps(d.get("spec", {}))
        assert has == d["metadata"]["name"].endswith("-guard"), d["metadata"]["name"]
@needs_helm
def test_binder_names_match_the_guardrails_crossplane_creates():
    gw = render(CHART, *ON)
    profiles = _cm_profiles(gw)
    xp = render("crossplane-agentcore", "--set", "global.eksClusterName=c1",
                "--set-string", "guardrails.enabled=true", "--set-string", "guardrails.awsAccountId=1")
    created = {d["metadata"]["name"] for d in of_kind(xp, "Guardrail")}
    assert {p["guardrail"] for p in profiles} == created
    policies = {d["metadata"]["name"] for d in _guards(gw).values()}
    assert {p["policy"] for p in profiles} == policies
def test_registry_ignores_the_whole_prompt_guard_list_and_keeps_the_default_sync_policy():
    entry = yaml.safe_load((ROOT / "gitops/addons/registry/gateway.yaml").read_text())["agent-gateway"]
    defaults = yaml.safe_load((ROOT / "gitops/addons/registry/_defaults.yaml").read_text())["syncPolicy"]
    ignored = [r for r in entry["ignoreDifferences"] if r["kind"] == "AgentgatewayPolicy"]
    # One JSON pointer on the whole atomic list; the binder owns it.
    assert ignored == [{"group": "agentgateway.dev", "kind": "AgentgatewayPolicy",
                        "jsonPointers": ["/spec/backend/ai/promptGuard/request"]}]
    sync = entry["syncPolicy"]
    assert "RespectIgnoreDifferences=true" in sync["syncOptions"]
    stripped = dict(sync, syncOptions=[o for o in sync["syncOptions"] if o != "RespectIgnoreDifferences=true"])
    assert stripped == defaults
# The binder script, with a fake Kubernetes API.
GUARD = {"bedrockGuardrails": {"region": "us-west-2", "failureMode": "FailClosed", "action": "Reject",
                               "policies": {"auth": {"aws": {}}}},
         "scope": ["Messages", "ToolOutput"],
         "response": {"message": "blocked", "statusCode": 403}}
PROFILE = {"profile": "standard", "guardrail": "c1-standard", "policy": "llm-standard-guard", "guard": GUARD}
def _item(identifier="pending", version="pending", **over):
    item = json.loads(json.dumps(GUARD))
    item["bedrockGuardrails"].update(identifier=identifier, version=version)
    for k, v in over.items():
        if k in ("failureMode", "action"):
            item["bedrockGuardrails"][k] = v
        else:
            item[k] = v
    return item
def _obj(ready=True, synced=True, **at):
    conds = [{"type": "Ready", "status": "True" if ready else "False"},
             {"type": "Synced", "status": "True" if synced else "False"}]
    return {"status": {"conditions": conds, "atProvider": at}}
def _policy(identifier="pending", version="pending", **over):
    return {"spec": {"backend": {"ai": {"promptGuard": {"request": [_item(identifier, version, **over)]}}}}}
class FakeKube:
    def __init__(self, guardrail=None, version=None, policy=None):
        self.g, self.v, self.p = guardrail, version, policy
        self.patches = []
    def guardrail(self, name):
        return self.g
    def guardrail_version(self, name):
        return self.v
    def policy(self, name):
        return self.p
    def patch_policy(self, name, ops):
        self.patches.append((name, ops))
        self.p["spec"]["backend"]["ai"]["promptGuard"]["request"][0] = ops[-1]["value"]
def _ready_kube(policy=None):
    version = _obj(version="3", description="standard catalog revision 1")
    version["spec"] = {"forProvider": {"description": "standard catalog revision 1"}}
    return FakeKube(_obj(guardrailId="abc123"), version, policy or _policy())
def test_bind_writes_the_whole_item_with_the_id_and_version_testing_the_old_item():
    kube = _ready_kube()
    old = _item()
    ok, _ = b.bind(kube, PROFILE)
    assert ok
    name, ops = kube.patches[0]
    assert name == "llm-standard-guard"
    path = "/spec/backend/ai/promptGuard/request/0"
    assert ops == [{"op": "test", "path": path, "value": old},
                   {"op": "replace", "path": path, "value": _item("abc123", "3")}]
def test_bind_leaves_an_up_to_date_policy_alone():
    kube = _ready_kube(_policy("abc123", "3"))
    assert b.bind(kube, PROFILE) == (True, "")
    assert kube.patches == []
def test_defaults_the_api_adds_are_not_a_difference():
    policy = _policy("abc123", "3")
    policy["spec"]["backend"]["ai"]["promptGuard"]["request"][0]["bedrockGuardrails"]["extra"] = "default"
    kube = _ready_kube(policy)
    assert b.bind(kube, PROFILE) == (True, "") and kube.patches == []
@pytest.mark.parametrize("live", [
    _policy("abc123", "3", scope=["SystemPrompt", "Messages", "ToolOutput"]),  # Git dropped SystemPrompt
    _policy("abc123", "3", failureMode="FailOpen"),                           # Git went back to FailClosed
    _policy("abc123", "3", action="Audit"),
])
def test_a_changed_scope_failure_mode_or_action_in_git_is_written_with_the_id_kept(live):
    kube = _ready_kube(live)
    old = json.loads(json.dumps(live["spec"]["backend"]["ai"]["promptGuard"]["request"][0]))
    assert b.bind(kube, PROFILE) == (True, "")
    _, ops = kube.patches[0]
    assert ops[0] == {"op": "test", "path": "/spec/backend/ai/promptGuard/request/0", "value": old}
    assert ops[1]["value"] == _item("abc123", "3")
    # The second run finds nothing to do.
    assert b.bind(kube, PROFILE) == (True, "") and len(kube.patches) == 1
def test_a_new_scope_in_the_configmap_is_written():
    kube = _ready_kube(_policy("abc123", "3"))
    profile = json.loads(json.dumps(PROFILE))
    profile["guard"]["scope"] = ["SystemPrompt", "Messages", "ToolOutput"]
    profile["guard"]["bedrockGuardrails"]["failureMode"] = "FailOpen"
    assert b.bind(kube, profile) == (True, "")
    written = kube.patches[0][1][1]["value"]
    assert written["scope"] == ["SystemPrompt", "Messages", "ToolOutput"]
    assert written["bedrockGuardrails"]["failureMode"] == "FailOpen"
    assert (written["bedrockGuardrails"]["identifier"], written["bedrockGuardrails"]["version"]) == ("abc123", "3")
def test_the_placeholder_is_never_written():
    with pytest.raises(b.BindError):
        b.desired_item(PROFILE, "pending", "3")
    with pytest.raises(b.BindError):
        b.desired_item(PROFILE, "abc123", "pending")
def test_a_profile_without_a_desired_item_is_not_written():
    kube = _ready_kube()
    with pytest.raises(b.BindError):
        b.bind(kube, {k: v for k, v in PROFILE.items() if k != "guard"})
    assert kube.patches == []
def test_a_failed_write_names_the_policy_and_fails_the_job(capsys):
    class Denied(FakeKube):
        def patch_policy(self, name, ops):
            raise b.BindError(f"PATCH .../{name} returned HTTP 403", 403)
    ready = _ready_kube()
    kube = Denied(ready.g, ready.v, _policy())
    clock = Clock()
    assert b.run(kube, [PROFILE], 30, 10, sleep=clock.sleep, clock=clock, policy_namespace="agentgateway-system") == 1
    out = capsys.readouterr().out
    assert "cannot write policy agentgateway-system/llm-standard-guard (profile standard): PATCH" in out
    assert "profile standard not bound" in out
@pytest.mark.parametrize("make", [
    lambda: FakeKube(None, None, _policy()),
    lambda: FakeKube(_obj(ready=False, guardrailId="x"), None, _policy()),
    lambda: FakeKube(_obj(guardrailId=""), None, _policy()),
    lambda: FakeKube(_obj(guardrailId="x"), None, _policy()),
    lambda: FakeKube(_obj(guardrailId="x"), _obj(synced=False, version="1"), _policy()),
    lambda: FakeKube(_obj(guardrailId="x"), _obj(version=""), _policy()),
])
def test_nothing_is_bound_until_both_objects_are_ready(make):
    kube = make()
    ok, reason = b.bind(kube, PROFILE)
    assert not ok and reason
    assert kube.patches == []
def test_a_version_from_an_older_revision_is_not_bound():
    kube = _ready_kube()
    kube.v["spec"] = {"forProvider": {"description": "standard catalog revision 2"}}
    ok, reason = b.bind(kube, PROFILE)
    assert not ok and "current catalog revision" in reason and kube.patches == []
def test_missing_policy_is_retried_not_created():
    kube = _ready_kube()
    kube.p = None
    ok, reason = b.bind(kube, PROFILE)
    assert not ok and "not found" in reason and kube.patches == []
class Clock:
    def __init__(self):
        self.now = 0.0
    def __call__(self):
        return self.now
    def sleep(self, seconds):
        self.now += seconds
def test_run_retries_while_not_ready_then_binds():
    kube = FakeKube(None, None, _policy())
    clock = Clock()
    ready = _ready_kube()
    def sleeping(seconds):
        clock.sleep(seconds)
        if clock.now >= 30:
            kube.g, kube.v = ready.g, ready.v
    assert b.run(kube, [PROFILE], 600, 10, sleep=sleeping, clock=clock) == 0
    assert len(kube.patches) == 1 and clock.now >= 30
def test_run_exits_non_zero_after_the_deadline(capsys):
    kube = FakeKube(None, None, _policy())
    clock = Clock()
    assert b.run(kube, [PROFILE], 60, 10, sleep=clock.sleep, clock=clock) == 1
    out = capsys.readouterr().out
    assert "profile standard not bound: Guardrail c1-standard not found" in out
    assert kube.patches == []
def test_run_treats_an_api_error_as_not_ready():
    class Broken(FakeKube):
        def guardrail(self, name):
            raise b.BindError("GET /x returned HTTP 500", 500)
    clock = Clock()
    assert b.run(Broken(None, None, _policy()), [PROFILE], 30, 10, sleep=clock.sleep, clock=clock) == 1
def test_log_lines_carry_no_guardrail_id(capsys):
    kube = _ready_kube()
    b.bind(kube, PROFILE)
    b.run(_ready_kube(), [PROFILE], 10, 1)
    out = capsys.readouterr().out
    assert "abc123" not in out and "bound profile standard to guardrail version 3" in out


@needs_helm
def test_binder_image_is_pinned_by_digest_in_the_hook_and_the_cronjob():
    docs = render(CHART, *ON)
    for kind in ("Job", "CronJob"):
        d = next(x for x in of_kind(docs, kind) if x["metadata"]["name"] == "guardrail-binder")
        pod = d["spec"]["template"]["spec"] if kind == "Job" else d["spec"]["jobTemplate"]["spec"]["template"]["spec"]
        assert re.search(r"@sha256:[0-9a-f]{64}$", pod["containers"][0]["image"]), kind


@needs_helm
def test_binder_image_without_a_digest_fails_the_render():
    from tests._guardrails_helm import run
    for image in ("python:3.12-alpine", "python:3.12-alpine@sha256:abc"):
        out = run(CHART, *ON, "--set", f"guardrails.binder.image={image}")
        assert out.returncode != 0 and "pinned by digest" in out.stderr, image


@needs_helm
def test_binder_image_is_not_checked_when_the_flag_is_off():
    from tests._guardrails_helm import run
    out = run(CHART, *OFF, "--set", "guardrails.binder.image=python:3.12-alpine")
    assert out.returncode == 0 and "guardrail-binder" not in out.stdout
