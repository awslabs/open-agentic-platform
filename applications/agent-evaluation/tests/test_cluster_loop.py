"""The per-cluster loop: grouping, idempotence, and scoped deletion."""

from __future__ import annotations

import dataclasses

import pytest

from app import events
from app.cluster_loop import (
    AGENT_TURN_FILTER,
    CATALOG_CONFIGMAP,
    HARNESS_SESSION_EXCLUSION,
    HARNESS_TAG_EXCLUSION,
    ClusterLoop,
    RuleGroup,
    body_bytes,
    split_tags,
)
from app.declarations import AgentDeclaration, RequestedEvaluator
from app.events import (
    REASON_EVALUATOR_NOT_PUBLISHED,
    REASON_UNKNOWN_EVALUATOR,
    REASON_UNKNOWN_JUDGE,
)
from app.naming import JUDGE_PROVIDER, rule_name
from app.project_loop import evaluator_payload
from tests.conftest import FakeEvents, FakeLangfuse, FakeReader


def declaration(
    agent="support",
    namespace="team-a",
    evaluators=("goal-completion",),
    strictness="medium",
    coverage="medium",
    sampling=None,
    judge=None,
    model="claude-sonnet",
):
    return AgentDeclaration(
        agent=agent,
        namespace=namespace,
        configmap=f"{agent}-evaluation",
        model=model,
        strictness=strictness,
        coverage=coverage,
        evaluators=tuple(
            e if isinstance(e, RequestedEvaluator) else RequestedEvaluator(e)
            for e in evaluators
        ),
        sampling=sampling,
        judge=judge,
    )


def build(settings, catalog, metrics, declarations, published=None, rules=None):
    langfuse = FakeLangfuse(allow_project_writes=settings.is_hub)
    # Evaluators carry the platform judge provider, which is how the loop tells
    # ours from one a human made in the UI, and a stable id, which is what a v4
    # rule is built from.
    langfuse.evaluators = [
        {
            "name": n,
            "id": f"ev-{i}",
            "version": 1,
            "modelConfig": {"provider": JUDGE_PROVIDER, "model": "m"},
        }
        for i, n in enumerate(published or ["goal-completion"])
    ]
    langfuse.rules = list(rules or [])
    recorder = FakeEvents()
    loop = ClusterLoop(
        settings,
        catalog,
        langfuse,
        metrics,
        FakeReader(declarations),
        recorder,
    )
    return loop, langfuse, recorder


def test_two_agents_with_the_same_settings_share_one_rule(
    settings, catalog, metrics
):
    decls = [
        declaration(agent="a", namespace="team-a"),
        declaration(agent="b", namespace="team-b"),
    ]
    loop, langfuse, _ = build(settings, catalog, metrics, decls)
    assert loop.run_once()

    assert len(langfuse.rules) == 1
    rule = langfuse.rules[0]
    tags = next(f for f in rule["filter"] if f["column"] == "tags")["value"]
    assert sorted(tags) == [
        "agent:dev/team-a/a",
        "agent:dev/team-b/b",
    ]


def test_differing_strictness_still_shares_one_rule(settings, catalog, metrics):
    """strictness is not part of the group: it is applied when reports run."""
    decls = [
        declaration(agent="a", strictness="low"),
        declaration(agent="b", namespace="team-b", strictness="high"),
    ]
    loop, langfuse, _ = build(settings, catalog, metrics, decls)
    assert loop.run_once()
    assert len(langfuse.rules) == 1

    # ...but the two agents get different thresholds for the report.
    thresholds = {(t.agent, t.evaluator): t.threshold for t in loop.last_plan.thresholds}
    assert thresholds[("a", "goal-completion")] == 0.5
    assert thresholds[("b", "goal-completion")] == 0.85


def test_differing_sampling_produces_two_rules(settings, catalog, metrics):
    decls = [
        declaration(agent="a", coverage="low"),
        declaration(agent="b", namespace="team-b", coverage="high"),
    ]
    loop, langfuse, _ = build(settings, catalog, metrics, decls)
    assert loop.run_once()
    assert len(langfuse.rules) == 2
    assert sorted(r["sampling"] for r in langfuse.rules) == [0.01, 0.5]


def test_second_pass_is_a_no_op(settings, catalog, metrics):
    decls = [declaration()]
    loop, langfuse, _ = build(settings, catalog, metrics, decls)
    assert loop.run_once()
    created = [c for c in langfuse.calls if c.startswith("create_rule")]
    langfuse.calls.clear()

    assert loop.run_once()
    assert len(created) == 1
    assert not [c for c in langfuse.calls if c.startswith(("create_rule", "update_rule"))]


def test_removing_an_agent_updates_the_rule_then_deletes_it(
    settings, catalog, metrics
):
    two = [declaration(agent="a"), declaration(agent="b", namespace="team-b")]
    loop, langfuse, recorder = build(settings, catalog, metrics, two)
    assert loop.run_once()

    # One agent's Application is deleted: the rule survives, minus its tag.
    loop._reader = FakeReader([declaration(agent="a")])
    assert loop.run_once()
    assert len(langfuse.rules) == 1
    tags = next(f for f in langfuse.rules[0]["filter"] if f["column"] == "tags")["value"]
    assert tags == ["agent:dev/team-a/a"]

    # The last agent goes: so does the rule.
    loop._reader = FakeReader([])
    assert loop.run_once()
    assert langfuse.rules == []


def test_another_clusters_rules_are_never_deleted(settings, catalog, metrics):
    """The ownership guarantee, with the ambiguous-prefix case included."""
    foreign = [
        {"id": "r1", "name": rule_name("prod", "safety", "judge-default", 0.1)},
        # A cluster whose name has `dev` as a prefix — the case that would break
        # a prefix-matched delete.
        {"id": "r2", "name": rule_name("dev-2", "safety", "judge-default", 0.1)},
        {"id": "r3", "name": "someone-elses-rule"},
    ]
    loop, langfuse, _ = build(
        settings, catalog, metrics, [], rules=list(foreign)
    )
    assert loop.run_once()

    assert {r["id"] for r in langfuse.rules} == {"r1", "r2", "r3"}
    assert not [c for c in langfuse.calls if c.startswith("delete_rule")]


def test_an_empty_evaluator_catalog_never_deletes_rules(
    settings, catalog, metrics
):
    """A successful-but-empty list_evaluators() must not tear down rules.

    An error aborts the pass, but an empty `{"data": []}` used to look exactly
    like "the project has no catalog": every evaluator resolved to
    not-published, `desired` came out empty, and the reconcile deleted every
    rule this cluster owns, recreating them next pass. Because a Langfuse rule
    only judges observations arriving AFTER it exists, the traffic in that
    window is permanently unscored.
    """
    decls = [declaration(agent="a")]
    loop, langfuse, _ = build(settings, catalog, metrics, decls)
    assert loop.run_once()
    assert len(langfuse.rules) == 1
    before = [dict(r) for r in langfuse.rules]

    # Same declarations, same rules — only the catalog read comes back empty.
    langfuse.evaluators = []
    langfuse.calls.clear()

    # The pass fails, so readiness reports it rather than going fake-green...
    assert not loop.run_once()
    # ...and the rules are left exactly as they were.
    assert langfuse.rules == before
    assert not [c for c in langfuse.calls if c.startswith("delete_rule")]


def test_the_real_teardown_path_still_deletes(settings, catalog, metrics):
    """The guard above must not block a legitimate full teardown.

    Every agent dropping its `evaluation` block also yields an empty `desired`,
    but there the catalog is readable — so that deletion must still happen.
    """
    loop, langfuse, _ = build(settings, catalog, metrics, [declaration(agent="a")])
    assert loop.run_once()
    assert len(langfuse.rules) == 1

    loop._reader = FakeReader([])
    assert loop.run_once()
    assert langfuse.rules == []


def test_unknown_evaluator_is_evented_and_skipped(settings, catalog, metrics):
    decls = [declaration(evaluators=("goal-completion", "does-not-exist"))]
    loop, langfuse, recorder = build(settings, catalog, metrics, decls)
    assert loop.run_once()

    assert REASON_UNKNOWN_EVALUATOR in recorder.reasons()
    # The valid evaluator still gets its rule: one bad name does not take the
    # agent's whole declaration down.
    assert len(langfuse.rules) == 1


def test_evaluator_in_catalog_but_not_published_waits_for_the_hub(
    settings, catalog, metrics
):
    """A cluster upgraded ahead of the hub: Event and skip, never a write."""
    decls = [declaration(evaluators=("safety",))]
    loop, langfuse, recorder = build(
        settings, catalog, metrics, decls, published=["goal-completion"]
    )
    assert loop.run_once()

    assert REASON_EVALUATOR_NOT_PUBLISHED in recorder.reasons()
    assert langfuse.rules == []
    # The critical half: a spoke never tried to create the evaluator itself.
    assert not [c for c in langfuse.calls if c.startswith("create_evaluator")]

    # The hub lands it; the next pass creates the rule with no action here.
    langfuse.evaluators.append(
        {
            "name": "safety",
            "id": "ev-safety",
            "version": 1,
            "modelConfig": {"provider": JUDGE_PROVIDER, "model": "m"},
        }
    )
    assert loop.run_once()
    assert len(langfuse.rules) == 1


def test_unknown_judge_is_evented_and_skipped(settings, catalog, metrics):
    decls = [declaration(judge="judge-not-on-the-list")]
    loop, langfuse, recorder = build(settings, catalog, metrics, decls)
    assert loop.run_once()
    assert REASON_UNKNOWN_JUDGE in recorder.reasons()
    assert langfuse.rules == []


def test_non_default_judge_uses_the_judge_specific_evaluator(
    settings, catalog, metrics
):
    decls = [declaration(judge="judge-strong")]
    loop, langfuse, _ = build(
        settings,
        catalog,
        metrics,
        decls,
        published=["goal-completion", "goal-completion--judge-strong"],
    )
    assert loop.run_once()
    # Attached by stable id, not by name: v4 names are not identifiers. The
    # judge-specific evaluator object is the one whose id is assigned.
    strong_id = next(
        e["id"] for e in langfuse.evaluators
        if e["name"] == "goal-completion--judge-strong"
    )
    assert [a["evaluatorId"] for a in langfuse.rules[0]["evaluatorAssignments"]] == [
        strong_id
    ]


def test_explicit_sampling_overrides_coverage(settings, catalog, metrics):
    decls = [declaration(coverage="low", sampling=0.42)]
    loop, langfuse, _ = build(settings, catalog, metrics, decls)
    assert loop.run_once()
    assert langfuse.rules[0]["sampling"] == 0.42
    assert loop.last_plan.info[0].coverage == "explicit"


def test_rule_cap_is_reported_rather_than_left_to_a_409(settings, catalog, metrics):
    tight = dataclasses.replace(settings, max_active_rules=1)
    decls = [
        declaration(agent="a", coverage="low"),
        declaration(agent="b", namespace="team-b", coverage="high"),
    ]
    loop, langfuse, _ = build(tight, catalog, metrics, decls)
    assert not loop.run_once()
    assert len(langfuse.rules) == 1


def test_rule_payload_matches_the_api_contract(settings, catalog, metrics):
    """Shape verified against a live Langfuse at the pin.

    `mapping` is required and every evaluator variable must appear exactly once,
    so a missing one is a 400 missing_variable_mapping at runtime.
    """
    loop, langfuse, _ = build(settings, catalog, metrics, [declaration()])
    assert loop.run_once()
    rule = langfuse.rules[0]

    for required in ("name", "enabled", "evaluatorAssignments"):
        assert required in rule, required
    # Exactly one evaluator per rule here, attached by id.
    assert len(rule["evaluatorAssignments"]) == 1
    assert rule["evaluatorAssignments"][0]["evaluatorId"]
    # variableMapping is null so the rule inherits the evaluator's default,
    # keeping one definition of how each prompt variable is populated.
    assert rule["evaluatorAssignments"][0]["variableMapping"] is None
    # No `target` in v4, and `mapping` moved onto the evaluator.
    for gone in ("target", "mapping", "evaluator"):
        assert gone not in rule


def test_tool_use_maps_its_third_variable(settings, catalog, metrics):
    """An evaluator whose prompt scores tool calls needs tool_calls mapped."""
    import dataclasses as _dc

    tool_use = _dc.replace(
        catalog.evaluators["safety"],
        name="tool-use",
        mapping={"input": "input", "output": "output", "tool_calls": "tool_calls"},
    )
    extended = _dc.replace(
        catalog, evaluators={**catalog.evaluators, "tool-use": tool_use}
    )
    loop, langfuse, _ = build(
        settings,
        extended,
        metrics,
        [declaration(evaluators=("tool-use",))],
        published=["tool-use"],
    )
    assert loop.run_once()
    # The third variable is mapped on the EVALUATOR in v4, which the rule
    # inherits, so the rule itself carries no mapping.
    assert langfuse.rules[0]["evaluatorAssignments"][0]["variableMapping"] is None
    payload = evaluator_payload(
        tool_use, "judge-default", "judge-default", "us.amazon.nova-pro-v1:0"
    )
    assert sorted(m["variable"] for m in payload["variableMapping"]) == [
        "input",
        "output",
        "tool_calls",
    ]


def test_a_catalog_mapping_source_the_api_rejects_is_evented(
    settings, catalog, metrics
):
    """Caught before the call, so one bad catalog entry does not 400 mid-pass."""
    import dataclasses as _dc

    broken = _dc.replace(
        catalog.evaluators["goal-completion"],
        mapping={"input": "input", "output": "toolCalls"},
    )
    bad_catalog = _dc.replace(
        catalog, evaluators={**catalog.evaluators, "goal-completion": broken}
    )
    loop, langfuse, recorder = build(settings, bad_catalog, metrics, [declaration()])
    assert loop.run_once()
    assert langfuse.rules == []
    assert any("toolCalls" in w[3] for w in recorder.warnings)


def test_rule_targets_the_root_observation(settings, catalog, metrics):
    loop, langfuse, _ = build(settings, catalog, metrics, [declaration()])
    assert loop.run_once()
    rule = langfuse.rules[0]
    # v4 rules have no `target` field; an observation rule is the default and
    # experiments are selected with a datasetId filter instead.
    assert "target" not in rule
    # Observation TYPE, not the trace root: the root is the a2a transport span
    # and carries no input or output, so judging it scores nothing meaningful.
    assert any(
        f["column"] == "type"
        and f["operator"] == "any of"
        and f["value"] == ["AGENT"]
        for f in rule["filter"]
    )
    assert not any(
        f["column"] in ("parentObservationId", "isRootObservation")
        for f in rule["filter"]
    )


def test_a_filter_change_is_detected_and_patched(settings, catalog, metrics):
    """The reconciler must converge on a filter change, not just on tags.

    Comparing only the agent tags left every rule already in Langfuse stuck with
    an old, non-matching root-span clause: the tags were identical, so the rule
    looked up to date forever, and a rule whose filter cannot be corrected
    silently scores nothing.
    """
    loop, langfuse, _ = build(settings, catalog, metrics, [declaration()])
    assert loop.run_once()
    rule = langfuse.rules[0]

    # A rule as an older reconciler wrote it: same tags, stale root clause.
    rule["filter"] = [
        {
            "type": "null",
            "column": "parentObservationId",
            "operator": "is null",
            "value": "",
        },
        next(f for f in rule["filter"] if f["column"] == "tags"),
    ]
    langfuse.calls.clear()

    assert loop.run_once()
    assert [
        c for c in langfuse.calls if c.startswith("update_rule")
    ], "a stale filter must be patched"
    assert any(
        f["column"] == "type" for f in langfuse.rules[0]["filter"]
    )


def test_rule_excludes_harness_traffic(settings, catalog, metrics):
    """Offline harness traffic is never sampled into online evaluation.

    Two clauses: the source:harness tag (new images) and the session id marker
    (every image sets session.id to the A2A contextId).
    """
    loop, langfuse, _ = build(settings, catalog, metrics, [declaration()])
    assert loop.run_once()
    filters = langfuse.rules[0]["filter"]
    assert AGENT_TURN_FILTER in filters
    assert {
        "column": "tags",
        "operator": "none of",
        "type": "arrayOptions",
        "value": ["source:harness"],
    } in filters
    assert {
        "column": "sessionId",
        "operator": "does not contain",
        "type": "string",
        "value": "oap-harness-",
    } in filters


def test_the_agent_tags_clause_is_the_first_tags_clause(
    settings, catalog, metrics
):
    loop, langfuse, _ = build(settings, catalog, metrics, [declaration()])
    assert loop.run_once()
    first = next(f for f in langfuse.rules[0]["filter"] if f["column"] == "tags")
    assert first["operator"] == "any of"
    assert first["value"]
    assert all(t.startswith("agent:") for t in first["value"])


def test_a_rule_without_the_harness_exclusions_is_patched_once(
    settings, catalog, metrics
):
    """A rule written by the previous reconciler converges in one PATCH."""
    loop, langfuse, _ = build(settings, catalog, metrics, [declaration()])
    assert loop.run_once()
    rule = langfuse.rules[0]
    rule["filter"] = [
        f
        for f in rule["filter"]
        if f not in (HARNESS_TAG_EXCLUSION, HARNESS_SESSION_EXCLUSION)
    ]
    assert len(rule["filter"]) == 2
    langfuse.calls.clear()

    assert loop.run_once()
    assert len([c for c in langfuse.calls if c.startswith("update_rule")]) == 1
    assert HARNESS_TAG_EXCLUSION in langfuse.rules[0]["filter"]
    assert HARNESS_SESSION_EXCLUSION in langfuse.rules[0]["filter"]

    langfuse.calls.clear()
    assert loop.run_once()
    assert not [c for c in langfuse.calls if c.startswith("update_rule")]


# ── rule body budget: splitting a large group across sibling rules (#136) ─────


def many(n, prefix="agent"):
    """n agents with long, DNS-label-sized names, so a small budget splits."""
    return [
        declaration(agent=f"{prefix}-{i:04d}-" + "x" * 50, namespace=f"team-{i % 7}")
        for i in range(n)
    ]


def tags_of(rule):
    """The agent list: the `any of` tags clause, not the harness `none of` one."""
    return next(
        f
        for f in rule["filter"]
        if f["column"] == "tags" and f["operator"] == "any of"
    )["value"]


def base_name(settings):
    return rule_name(settings.cluster, "goal-completion", "judge-default", 0.1)


def test_a_group_under_the_budget_is_exactly_one_unsuffixed_rule(
    settings, catalog, metrics
):
    """The default budget must leave every existing rule exactly as it was."""
    decls = many(40)
    loop, langfuse, recorder = build(settings, catalog, metrics, decls)
    assert loop.run_once()

    assert [r["name"] for r in langfuse.rules] == [base_name(settings)]
    assert len(tags_of(langfuse.rules[0])) == 40
    assert events.REASON_RULE_SPLIT not in recorder.reasons()


def test_a_group_over_the_budget_splits_without_dropping_an_agent(
    settings, catalog, metrics
):
    small = dataclasses.replace(settings, rule_body_budget_bytes=3000)
    decls = many(120)
    loop, langfuse, _ = build(small, catalog, metrics, decls)
    assert loop.run_once()

    rules = sorted(langfuse.rules, key=lambda r: r["name"])
    assert len(rules) > 1
    base = base_name(small)
    assert {r["name"] for r in rules} == {base} | {
        f"{base}-{i}" for i in range(2, len(rules) + 1)
    }

    # Every agent lands in exactly one rule: none dropped, none duplicated.
    every = [t for r in rules for t in tags_of(r)]
    expected = sorted(d.trace_tag(small.cluster) for d in decls)
    assert sorted(every) == expected
    assert len(every) == len(set(every))

    # Every request body fits the budget, measured as it travels on the wire.
    for rule in rules:
        payload = {k: v for k, v in rule.items() if k != "id"}
        assert body_bytes(payload) <= small.rule_body_budget_bytes

    # Siblings share everything but the agent list, so each judges the same
    # way and each still excludes harness traffic.
    def without_agents(rule):
        return [f for f in rule["filter"] if f.get("operator") != "any of" or f["column"] != "tags"]

    for rule in rules:
        assert rule["evaluatorAssignments"] == rules[0]["evaluatorAssignments"]
        assert rule.get("sampling") == rules[0].get("sampling")
        assert without_agents(rule) == without_agents(rules[0])
        assert HARNESS_TAG_EXCLUSION in rule["filter"]
        assert HARNESS_SESSION_EXCLUSION in rule["filter"]


def test_chunks_are_contiguous_runs_of_the_sorted_tags(settings, catalog, metrics):
    """Deterministic: the same agents always produce the same rules."""
    small = dataclasses.replace(settings, rule_body_budget_bytes=3000)
    decls = many(120)
    loop, _, _ = build(small, catalog, metrics, decls)
    published = loop._published_evaluator_ids()

    first = loop.plan(decls, published)
    again = loop.plan(list(reversed(decls)), published)
    payloads = lambda plan: {
        g.name(small.cluster): g.payload(small.cluster) for g in plan.groups.values()
    }
    assert payloads(first) == payloads(again)

    ordered = sorted(first.groups.values(), key=lambda g: g.part)
    joined = [t for g in ordered for t in g.tags]
    assert joined == sorted(joined)


def test_a_split_group_reaches_a_steady_state(settings, catalog, metrics):
    small = dataclasses.replace(settings, rule_body_budget_bytes=3000)
    loop, langfuse, _ = build(small, catalog, metrics, many(120))
    assert loop.run_once()
    langfuse.calls.clear()

    assert loop.run_once()
    assert not [
        c for c in langfuse.calls if c.startswith(("create_rule", "update_rule", "delete_rule"))
    ]


def test_a_group_that_shrinks_deletes_the_siblings_it_no_longer_needs(
    settings, catalog, metrics
):
    small = dataclasses.replace(settings, rule_body_budget_bytes=3000)
    loop, langfuse, _ = build(small, catalog, metrics, many(120))
    assert loop.run_once()
    assert len(langfuse.rules) > 1

    loop._reader = FakeReader(many(3))
    assert loop.run_once()

    # Back to one rule, and it is the ORIGINAL one: updated in place, never
    # deleted and recreated, so no trace in between goes unscored.
    assert [r["name"] for r in langfuse.rules] == [base_name(small)]
    assert len(tags_of(langfuse.rules[0])) == 3
    assert f"delete_rule:{base_name(small)}" not in langfuse.calls


def test_a_split_is_reported_on_the_catalog_configmap(settings, catalog, metrics):
    small = dataclasses.replace(settings, rule_body_budget_bytes=3000)
    loop, langfuse, recorder = build(small, catalog, metrics, many(120))
    assert loop.run_once()

    split = [w for w in recorder.warnings if w[2] == events.REASON_RULE_SPLIT]
    assert len(split) == 1
    namespace, configmap, _, message = split[0]
    assert (namespace, configmap) == (small.namespace, CATALOG_CONFIGMAP)
    assert f"uses {len(langfuse.rules)} rules" in message
    assert "120 agents" in message


def test_split_siblings_count_against_the_rule_cap(settings, catalog, metrics):
    """A split cannot sneak past max_active_rules: it is reported, not 409'd.

    And it is all or nothing per group: room for 2 of the group's rules creates
    none of them, rather than 2 rules covering an unexplained subset of agents.
    """
    tight = dataclasses.replace(
        settings, rule_body_budget_bytes=3000, max_active_rules=2
    )
    loop, langfuse, recorder = build(tight, catalog, metrics, many(120))
    assert not loop.run_once()
    assert langfuse.rules == []
    assert events.REASON_RULE_LIMIT in recorder.reasons()

    roomy = dataclasses.replace(tight, max_active_rules=50)
    loop._settings = roomy
    assert loop.run_once()
    assert len(covered(langfuse)) == 120


def test_rule_budget_ratio_is_published_per_rule(settings, catalog, metrics):
    small = dataclasses.replace(settings, rule_body_budget_bytes=3000)
    loop, langfuse, _ = build(small, catalog, metrics, many(120))
    assert loop.run_once()

    for rule in langfuse.rules:
        ratio = metrics.registry.get_sample_value(
            "oap_agent_eval_rule_budget_ratio",
            {"cluster": small.cluster, "rule": rule["name"]},
        )
        assert ratio is not None and 0 < ratio <= 1

    # A rule that is gone leaves no series behind.
    loop._reader = FakeReader([])
    assert loop.run_once()
    assert not [
        s
        for m in metrics.registry.collect()
        if m.name == "oap_agent_eval_rule_budget_ratio"
        for s in m.samples
    ]


def test_split_tags_measures_the_body_exactly(settings):
    """The incremental size estimate must agree with real serialization."""
    group = RuleGroup(
        evaluator="helpfulness",
        judge="judge-default",
        sampling=0.1,
        evaluator_object="helpfulness",
        evaluator_id="ev-1",
        tags=tuple(sorted(f"agent:dev/ns-{i}/name-é-{i:05d}" for i in range(500))),
    )
    for budget in (1500, 4000, 20000):
        chunks = split_tags(group, settings.cluster, budget)
        assert [t for c in chunks for t in c] == list(group.tags)
        for part, chunk in enumerate(chunks, start=1):
            sized = dataclasses.replace(group, tags=chunk, part=part)
            assert body_bytes(sized.payload(settings.cluster)) <= budget
        # Greedy: each chunk but the last would overflow with one more tag.
        for part, (chunk, nxt) in enumerate(zip(chunks, chunks[1:]), start=1):
            grown = dataclasses.replace(group, tags=chunk + nxt[:1], part=99)
            assert body_bytes(grown.payload(settings.cluster)) > budget


def test_an_oversized_single_tag_still_gets_a_rule(settings):
    """Fail loudly at Langfuse rather than drop the agent."""
    group = RuleGroup(
        evaluator="helpfulness",
        judge="judge-default",
        sampling=0.1,
        evaluator_object="helpfulness",
        evaluator_id="ev-1",
        tags=("agent:dev/ns/" + "y" * 5000, "agent:dev/ns/z"),
    )
    chunks = split_tags(group, settings.cluster, 2000)
    assert [t for c in chunks for t in c] == list(group.tags)


# ── a split must never drop agents that are already being scored (#184 review) ─


def covered(langfuse):
    return {t for r in langfuse.rules for t in tags_of(r)}


def test_a_split_refused_by_the_cap_keeps_the_existing_rule_whole(
    settings, catalog, metrics
):
    """The review's reproduction: 120 agents in one rule, cap 1, budget lowered.

    The group now needs several rules but the project has room for none of the
    new siblings. Shrinking the existing rule to its first chunk would stop
    scoring every agent in the refused siblings, so the rule must stay as it is.
    """
    decls = many(120)
    loop, langfuse, recorder = build(settings, catalog, metrics, decls)
    assert loop.run_once()
    assert len(covered(langfuse)) == 120
    before = [dict(r) for r in langfuse.rules]

    loop._settings = dataclasses.replace(
        settings, rule_body_budget_bytes=3000, max_active_rules=1
    )
    langfuse.calls.clear()
    assert not loop.run_once()

    assert len(covered(langfuse)) == 120
    assert langfuse.rules == before
    assert not [c for c in langfuse.calls if c.startswith(("create_rule", "update_rule", "delete_rule"))]
    assert events.REASON_RULE_LIMIT in recorder.reasons()


def test_a_split_is_applied_once_the_cap_has_room(settings, catalog, metrics):
    decls = many(120)
    loop, langfuse, _ = build(settings, catalog, metrics, decls)
    assert loop.run_once()
    original_id = langfuse.rules[0]["id"]

    loop._settings = dataclasses.replace(
        settings, rule_body_budget_bytes=3000, max_active_rules=1
    )
    assert not loop.run_once()

    # Room appears (another cluster's rules went away, or the cap was raised).
    loop._settings = dataclasses.replace(
        settings, rule_body_budget_bytes=3000, max_active_rules=50
    )
    assert loop.run_once()
    assert len(langfuse.rules) > 1
    assert len(covered(langfuse)) == 120
    # The original rule was updated in place, never recreated.
    assert original_id in {r["id"] for r in langfuse.rules}


def test_a_new_group_that_does_not_fit_the_cap_creates_no_rule(
    settings, catalog, metrics
):
    """All of a group's rules or none: never a partial, unexplained subset."""
    tight = dataclasses.replace(settings, rule_body_budget_bytes=3000, max_active_rules=2)
    loop, langfuse, recorder = build(tight, catalog, metrics, many(120))
    assert not loop.run_once()
    assert langfuse.rules == []
    assert events.REASON_RULE_LIMIT in recorder.reasons()


def test_siblings_are_created_before_the_existing_rule_is_shrunk(
    settings, catalog, metrics
):
    """If creating a sibling fails mid-pass, the existing rule is not touched."""
    from app.langfuse_client import LangfuseError

    decls = many(120)
    loop, langfuse, _ = build(settings, catalog, metrics, decls)
    assert loop.run_once()
    before = [dict(r) for r in langfuse.rules]

    loop._settings = dataclasses.replace(settings, rule_body_budget_bytes=3000)
    real_create = langfuse.create_evaluation_rule

    def failing_create(payload):
        raise LangfuseError("boom", status=500)

    langfuse.create_evaluation_rule = failing_create
    assert not loop.run_once()
    assert langfuse.rules == before

    langfuse.create_evaluation_rule = real_create
    assert loop.run_once()
    assert len(langfuse.rules) > 1
    assert len(covered(langfuse)) == 120


def test_a_split_group_that_grows_past_the_cap_keeps_every_sibling(
    settings, catalog, metrics
):
    """Already split, then needs one rule more than the cap allows."""
    small = dataclasses.replace(settings, rule_body_budget_bytes=3000)
    loop, langfuse, recorder = build(small, catalog, metrics, many(120))
    assert loop.run_once()
    before = sorted((r["name"], r["id"]) for r in langfuse.rules)
    covered_before = covered(langfuse)

    # Cap exactly at today's count; 60 more agents need at least one more rule.
    loop._settings = dataclasses.replace(small, max_active_rules=len(before))
    loop._reader = FakeReader(many(120) + many(60, prefix="late"))
    langfuse.calls.clear()
    assert not loop.run_once()

    assert sorted((r["name"], r["id"]) for r in langfuse.rules) == before
    assert covered(langfuse) == covered_before
    assert not [c for c in langfuse.calls if c.startswith(("create_rule", "update_rule", "delete_rule"))]
    assert events.REASON_RULE_LIMIT in recorder.reasons()
    # rules_active reports what exists, not what the plan wanted.
    assert metrics.registry.get_sample_value(
        "oap_agent_eval_rules_active", {"cluster": small.cluster}
    ) == len(before)
