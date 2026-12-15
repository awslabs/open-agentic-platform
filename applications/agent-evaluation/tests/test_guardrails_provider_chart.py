"""crossplane-agentcore renders provider-aws-bedrock only when guardrails are enabled."""
from __future__ import annotations
import json
from tests._guardrails_helm import needs_helm, of_kind, render, render_text, run
pytestmark = needs_helm
BASE = ["--set", "global.eksClusterName=c1"]
ON = BASE + ["--set-string", "guardrails.enabled=true", "--set-string", "guardrails.awsAccountId=111122223333"]
def _bedrock(docs):
    return [d for d in docs if "bedrock-provider" in d["metadata"]["name"] or d["metadata"]["name"] == "provider-aws-bedrock"]
def test_flag_off_renders_no_bedrock_provider():
    docs = render("crossplane-agentcore", *BASE)
    assert _bedrock(docs) == []
    assert "kind: GuardrailVersion" not in render_text("crossplane-agentcore", *BASE)
def test_flag_on_renders_provider_objects():
    docs = render("crossplane-agentcore", *ON)
    names = {(d["kind"], d["metadata"]["name"]) for d in _bedrock(docs)}
    assert names == {
        ("ServiceAccount", "provider-aws-bedrock"),
        ("DeploymentRuntimeConfig", "bedrock-provider-runtime"),
        ("Provider", "provider-aws-bedrock"),
        ("Role", "c1-bedrock-provider-role"),
        ("PodIdentityAssociation", "c1-bedrock-provider"),
    }
def test_runtime_config_and_association_name_the_same_service_account():
    docs = render("crossplane-agentcore", *ON)
    drc = next(d for d in of_kind(docs, "DeploymentRuntimeConfig") if d["metadata"]["name"] == "bedrock-provider-runtime")
    assoc = next(d for d in of_kind(docs, "PodIdentityAssociation") if d["metadata"]["name"] == "c1-bedrock-provider")
    sa = drc["spec"]["deploymentTemplate"]["spec"]["template"]["spec"]["serviceAccountName"]
    assert sa == assoc["spec"]["forProvider"]["serviceAccount"] == "provider-aws-bedrock"
    container = drc["spec"]["deploymentTemplate"]["spec"]["template"]["spec"]["containers"][0]
    assert container["name"] == "package-runtime"
    assert {e["name"] for e in container["env"]} == {"GOMEMLIMIT", "GOGC"}
def test_bedrock_role_is_separate_from_the_agentcore_role():
    docs = render("crossplane-agentcore", *ON)
    roles = {d["metadata"]["name"]: d for d in of_kind(docs, "Role")}
    assert "c1-agentcore-provider-role" in roles and "c1-bedrock-provider-role" in roles
    bedrock = roles["c1-bedrock-provider-role"]
    assert bedrock["metadata"]["labels"]["platform.gitops.io/role"] == "bedrock-provider"
    assoc = next(d for d in of_kind(docs, "PodIdentityAssociation") if d["metadata"]["name"] == "c1-bedrock-provider")
    selector = assoc["spec"]["forProvider"]["roleArnSelector"]["matchLabels"]
    assert selector["platform.gitops.io/role"] == "bedrock-provider"
def _policy():
    docs = render("crossplane-agentcore", *ON)
    role = next(d for d in of_kind(docs, "Role") if d["metadata"]["name"] == "c1-bedrock-provider-role")
    return json.loads(role["spec"]["forProvider"]["inlinePolicy"][0]["policy"])["Statement"]


def _sid(statements, sid):
    return next(st for st in statements if st["Sid"] == sid)


def test_provider_policy_is_scoped():
    seen = set()
    for st in _policy():
        for action in st["Action"]:
            assert action != "bedrock:*" and not action.endswith(":*")
            seen.add(action)
        if st["Sid"] == "CreateClusterGuardrail":
            assert st["Resource"] == "*"
            continue
        assert all(r.startswith("arn:aws:bedrock:us-west-2:111122223333:guardrail") for r in st["Resource"])
    assert seen == {
        "bedrock:CreateGuardrail", "bedrock:CreateGuardrailVersion", "bedrock:GetGuardrail",
        "bedrock:UpdateGuardrail", "bedrock:DeleteGuardrail", "bedrock:ListGuardrails",
        "bedrock:ListTagsForResource", "bedrock:TagResource", "bedrock:UntagResource",
    }


def test_provider_policy_conditions_on_the_cluster_tag():
    st = _sid(_policy(), "ManageClusterGuardrails")
    assert st["Effect"] == "Allow"
    assert set(st["Action"]) == {
        "bedrock:UpdateGuardrail", "bedrock:DeleteGuardrail",
        "bedrock:CreateGuardrailVersion", "bedrock:TagResource", "bedrock:UntagResource",
    }
    assert st["Resource"] == ["arn:aws:bedrock:us-west-2:111122223333:guardrail/*"]
    assert st["Condition"] == {"StringEquals": {"aws:ResourceTag/platform.gitops.io/cluster": "c1"}}
def test_reads_are_not_tag_conditioned_and_scoped_to_guardrails():
    # A nonexistent guardrail has no tag, so a tag condition on a read gives AccessDenied.
    st = _sid(_policy(), "ReadGuardrailsWithoutTagCondition")
    assert st["Effect"] == "Allow"
    assert set(st["Action"]) == {"bedrock:GetGuardrail", "bedrock:ListGuardrails", "bedrock:ListTagsForResource"}
    assert st["Resource"] == ["arn:aws:bedrock:us-west-2:111122223333:guardrail/*"]
    assert "Condition" not in st
    assert not [x for x in _policy() if x["Sid"] == "ListGuardrails"]
def test_only_the_three_reads_are_unconditioned_on_guardrails():
    reads = {"bedrock:GetGuardrail", "bedrock:ListGuardrails", "bedrock:ListTagsForResource"}
    for st in _policy():
        if st["Effect"] != "Allow" or "Condition" in st:
            continue
        if st["Sid"] == "UseGuardrailProfile":
            continue  # profile ARN has no ResourceTag key
        assert set(st["Action"]) <= reads, st["Sid"]


def test_every_tag_action_on_a_guardrail_is_conditioned():
    for st in _policy():
        if st["Effect"] != "Allow" or "bedrock:TagResource" not in st["Action"]:
            continue
        assert st["Condition"], "an unconditioned TagResource would let the role tag a guardrail into scope"


def test_create_guardrail_is_on_star_with_request_tag():
    st = _sid(_policy(), "CreateClusterGuardrail")
    assert st["Action"] == ["bedrock:CreateGuardrail"] and st["Resource"] == "*"
    assert st["Condition"] == {"StringEquals": {"aws:RequestTag/platform.gitops.io/cluster": "c1"}}


def test_untag_of_the_cluster_key_is_denied():
    st = _sid(_policy(), "DenyUntagClusterTag")
    assert st["Effect"] == "Deny" and st["Action"] == ["bedrock:UntagResource"]
    assert st["Resource"] == ["arn:aws:bedrock:us-west-2:111122223333:guardrail/*"]
    assert st["Condition"] == {"ForAnyValue:StringEquals": {"aws:TagKeys": ["platform.gitops.io/cluster"]}}


def test_retagging_a_guardrail_to_another_cluster_is_denied():
    # Only when the request sets the cluster tag: StringNotEquals on an absent key would
    # match and deny every TagResource call that sets other tags.
    st = _sid(_policy(), "DenyRetagToAnotherCluster")
    assert st["Effect"] == "Deny" and st["Action"] == ["bedrock:TagResource"]
    assert st["Resource"] == ["arn:aws:bedrock:us-west-2:111122223333:guardrail/*"]
    assert st["Condition"] == {
        "StringNotEquals": {"aws:RequestTag/platform.gitops.io/cluster": "c1"},
        "Null": {"aws:RequestTag/platform.gitops.io/cluster": "false"},
    }


def test_guardrail_profile_statement_has_no_tag_condition():
    st = _sid(_policy(), "UseGuardrailProfile")
    assert set(st["Action"]) == {"bedrock:CreateGuardrail", "bedrock:UpdateGuardrail"}
    assert st["Resource"] == ["arn:aws:bedrock:us-west-2:111122223333:guardrail-profile/us.guardrail.v1:0"]
    assert "Condition" not in st


def test_guardrails_are_created_with_the_cluster_tag():
    guardrails, _ = _guardrails()
    for g in guardrails.values():
        assert g["spec"]["forProvider"]["tags"]["platform.gitops.io/cluster"] == "c1"


def test_provider_package_uses_the_values_version_and_skips_dependency_resolution():
    docs = render("crossplane-agentcore", *ON, "--set", "guardrails.provider.version=v2.9.0")
    provider = next(d for d in of_kind(docs, "Provider") if d["metadata"]["name"] == "provider-aws-bedrock")
    assert provider["spec"]["package"] == "xpkg.upbound.io/upbound/provider-aws-bedrock:v2.9.0"
    assert provider["spec"]["skipDependencyResolution"] is True
    assert provider["spec"]["runtimeConfigRef"]["name"] == "bedrock-provider-runtime"
def test_default_provider_is_v2_9_0_and_skips_dependency_resolution():
    docs = render("crossplane-agentcore", *ON)
    provider = next(d for d in of_kind(docs, "Provider") if d["metadata"]["name"] == "provider-aws-bedrock")
    assert provider["spec"]["package"] == "xpkg.upbound.io/upbound/provider-aws-bedrock:v2.9.0"
    assert provider["spec"]["skipDependencyResolution"] is True


def test_provider_below_v2_9_0_is_rejected():
    out = run("crossplane-agentcore", *ON, "--set", "guardrails.provider.version=v2.8.0")
    assert out.returncode != 0 and "v2.9.0" in out.stderr
def test_account_id_is_required_when_enabled():
    out = run("crossplane-agentcore", *BASE, "--set-string", "guardrails.enabled=true")
    assert out.returncode != 0 and "awsAccountId" in out.stderr
# Guardrail and GuardrailVersion objects (05-guardrails.yaml).
def _guardrails(*extra):
    docs = render("crossplane-agentcore", *ON, *extra)
    return (
        {d["metadata"]["name"]: d for d in of_kind(docs, "Guardrail")},
        {d["metadata"]["name"]: d for d in of_kind(docs, "GuardrailVersion")},
    )
def test_flag_off_renders_no_guardrails():
    docs = render("crossplane-agentcore", *BASE)
    assert of_kind(docs, "Guardrail") == [] and of_kind(docs, "GuardrailVersion") == []
def test_flag_on_renders_one_guardrail_and_version_per_profile():
    guardrails, versions = _guardrails()
    assert set(guardrails) == set(versions) == {"c1-observe", "c1-standard", "c1-strict"}
    for name, g in guardrails.items():
        fp = g["spec"]["forProvider"]
        assert fp["region"] == "us-west-2"
        assert fp["blockedInputMessaging"] and fp["blockedOutputsMessaging"]
        assert fp["tags"]["platform.gitops.io/cluster"] == "c1"
        assert fp["crossRegionConfig"]["guardrailProfileIdentifier"] == "arn:aws:bedrock:us-west-2:111122223333:guardrail-profile/us.guardrail.v1:0"
        assert fp["contentPolicyConfig"]["tierConfig"]["tierName"] == "STANDARD"
        v = versions[name]["spec"]["forProvider"]
        assert v["guardrailArnRef"]["name"] == name
        assert v["region"] == "us-west-2"
def _filters(g):
    return {f["type"]: f for f in g["spec"]["forProvider"]["contentPolicyConfig"]["filtersConfig"]}
def test_observe_has_only_low_strength_filters():
    g = _guardrails()[0]["c1-observe"]
    assert {f["inputStrength"] for f in _filters(g).values()} == {"LOW"}
    assert "PROMPT_ATTACK" not in _filters(g)
    assert "sensitiveInformationPolicyConfig" not in g["spec"]["forProvider"]
def test_standard_has_prompt_attack_and_anonymizes_pii():
    fp = _guardrails()[0]["c1-standard"]["spec"]["forProvider"]
    filters = _filters(_guardrails()[0]["c1-standard"])
    assert {f["inputStrength"] for f in filters.values()} == {"MEDIUM"}
    attack = filters["PROMPT_ATTACK"]
    assert attack["inputStrength"] == "MEDIUM" and attack["outputStrength"] == "NONE"
    pii = fp["sensitiveInformationPolicyConfig"]["piiEntitiesConfig"]
    assert pii and {p["action"] for p in pii} == {"ANONYMIZE"}
    assert {p["type"] for p in pii}.isdisjoint({"NAME", "ADDRESS"})
    assert {p["type"] for p in pii} == {"EMAIL", "PHONE", "CREDIT_DEBIT_CARD_NUMBER", "AWS_ACCESS_KEY", "AWS_SECRET_KEY", "PASSWORD"}
    assert "topicPolicyConfig" not in fp


def test_strict_has_a_denied_topic_and_high_strength():
    g = _guardrails()[0]["c1-strict"]
    topics = g["spec"]["forProvider"]["topicPolicyConfig"]["topicsConfig"]
    assert topics and all(t["type"] == "DENY" for t in topics)
    assert len(topics) == 1
    assert g["spec"]["forProvider"]["topicPolicyConfig"]["tierConfig"]["tierName"] == "STANDARD"
    assert {f["inputStrength"] for f in _filters(g).values()} == {"HIGH"}


def test_strict_blocks_credentials_and_card_numbers_and_anonymizes_the_rest():
    pii = _guardrails()[0]["c1-strict"]["spec"]["forProvider"]["sensitiveInformationPolicyConfig"]["piiEntitiesConfig"]
    actions = {p["type"]: p["action"] for p in pii}
    for t in ("AWS_ACCESS_KEY", "AWS_SECRET_KEY", "PASSWORD", "CREDIT_DEBIT_CARD_NUMBER"):
        assert actions[t] == "BLOCK"
    for t in ("EMAIL", "PHONE", "NAME", "ADDRESS"):
        assert actions[t] == "ANONYMIZE"


def test_default_catalog_revision_is_2():
    versions = _guardrails()[1]
    assert all("revision 2" in v["spec"]["forProvider"]["description"] for v in versions.values())


def test_catalog_revision_is_in_the_version_description():
    versions = _guardrails("--set-string", "guardrails.catalogRevision=7")[1]
    assert "revision 7" in versions["c1-standard"]["spec"]["forProvider"]["description"]
def test_provider_role_can_use_the_cross_region_profile():
    resources = [r for st in _policy() for r in (st["Resource"] if isinstance(st["Resource"], list) else [st["Resource"]])]
    assert "arn:aws:bedrock:us-west-2:111122223333:guardrail-profile/us.guardrail.v1:0" in resources
def test_classic_tier_omits_the_cross_region_config():
    g = _guardrails("--set", "guardrails.tier=CLASSIC", "--set", "guardrails.crossRegion.profileId=")[0]["c1-standard"]
    fp = g["spec"]["forProvider"]
    assert "crossRegionConfig" not in fp and "tierConfig" not in fp["contentPolicyConfig"]
EU = ["--set-string", "global.awsRegion=eu-central-1"]


def _profile_id(*extra):
    return next(iter(_guardrails(*extra)[0].values()))["spec"]["forProvider"]["crossRegionConfig"]["guardrailProfileIdentifier"]


def test_us_region_derives_the_us_profile():
    assert _profile_id() == "arn:aws:bedrock:us-west-2:111122223333:guardrail-profile/us.guardrail.v1:0"
    assert _profile_id("--set-string", "global.awsRegion=us-east-1") == "arn:aws:bedrock:us-east-1:111122223333:guardrail-profile/us.guardrail.v1:0"


def test_eu_region_without_a_profile_fails_and_names_the_region():
    out = run("crossplane-agentcore", *ON, *EU)
    assert out.returncode != 0
    assert "eu-central-1" in out.stderr and "guardrails.crossRegion.profileId" in out.stderr
    assert "CLASSIC" in out.stderr


def test_eu_region_with_an_explicit_profile_renders():
    assert _profile_id(*EU, "--set", "guardrails.crossRegion.profileId=eu.guardrail.v1:0") == "arn:aws:bedrock:eu-central-1:111122223333:guardrail-profile/eu.guardrail.v1:0"
    docs = render("crossplane-agentcore", *ON, *EU, "--set", "guardrails.crossRegion.profileId=eu.guardrail.v1:0")
    role = next(d for d in of_kind(docs, "Role") if d["metadata"]["name"] == "c1-bedrock-provider-role")
    policy = json.loads(role["spec"]["forProvider"]["inlinePolicy"][0]["policy"])["Statement"]
    assert _sid(policy, "UseGuardrailProfile")["Resource"] == ["arn:aws:bedrock:eu-central-1:111122223333:guardrail-profile/eu.guardrail.v1:0"]


def test_profile_override_that_is_an_arn_is_used_unchanged():
    arn = "arn:aws:bedrock:eu-central-1:111122223333:guardrail-profile/eu.guardrail.v1:0"
    assert _profile_id(*EU, "--set", f"guardrails.crossRegion.profileId={arn}") == arn
    docs = render("crossplane-agentcore", *ON, *EU, "--set", f"guardrails.crossRegion.profileId={arn}")
    role = next(d for d in of_kind(docs, "Role") if d["metadata"]["name"] == "c1-bedrock-provider-role")
    policy = json.loads(role["spec"]["forProvider"]["inlinePolicy"][0]["policy"])["Statement"]
    assert _sid(policy, "UseGuardrailProfile")["Resource"] == [arn]
def test_classic_tier_in_an_eu_region_renders_without_a_profile():
    docs = render("crossplane-agentcore", *ON, *EU, "--set", "guardrails.tier=CLASSIC")
    for g in of_kind(docs, "Guardrail"):
        assert "crossRegionConfig" not in g["spec"]["forProvider"]
    role = next(d for d in of_kind(docs, "Role") if d["metadata"]["name"] == "c1-bedrock-provider-role")
    policy = json.loads(role["spec"]["forProvider"]["inlinePolicy"][0]["policy"])["Statement"]
    assert "UseGuardrailProfile" not in {st["Sid"] for st in policy}


def test_unknown_profile_name_fails():
    out = run("crossplane-agentcore", *ON, "--set", "guardrails.profiles.extra.contentFilters.HATE=LOW")
    assert out.returncode != 0 and "guardrails.profiles.extra is not listed in guardrails.order" in out.stderr
def test_order_entry_without_a_profile_fails():
    out = run("crossplane-agentcore", *ON, "--set", "guardrails.order={observe,standard,strict,paranoid}")
    assert out.returncode != 0 and "paranoid" in out.stderr
def test_unknown_detector_key_fails():
    out = run("crossplane-agentcore", *ON, "--set", "guardrails.profiles.observe.badKey=1")
    assert out.returncode != 0 and "unknown key" in out.stderr
def test_unknown_filter_type_and_strength_fail():
    out = run("crossplane-agentcore", *ON, "--set", "guardrails.profiles.observe.contentFilters.BORING=LOW")
    assert out.returncode != 0 and "BORING" in out.stderr
    out = run("crossplane-agentcore", *ON, "--set", "guardrails.profiles.observe.contentFilters.HATE=EXTREME")
    assert out.returncode != 0 and "EXTREME" in out.stderr
def test_rendered_output_parses_as_yaml():
    render("crossplane-agentcore", *ON)
