"""The per-cluster loop: this cluster's evaluation rules, and nothing else (D4).

Run by every instance, hub included, because agents run on every cluster that
enables the agent platform. Each pass is a full diff:

1. list this cluster's declarations
2. resolve each (evaluator, judge) to a published evaluator name — read-only,
   because the hub owns evaluators
3. resolve coverage and strictness to a sampling rate and a threshold
4. group agents by (evaluator, judge, sampling), one rule per group, split
   across sibling rules when one rule's body would exceed the byte budget
5. delete rules whose group is now empty, only among rules this cluster owns

Two properties are load-bearing.

**Grouping, not one rule per agent.** Langfuse caps active rules per project and
the whole fleet shares one project, so the rule count has to scale with the
number of distinct (evaluator, judge, sampling) combinations rather than with the
number of agents. `strictness` is deliberately not part of the group: the
threshold is applied when the metrics loop computes pass ratios, so two agents in
one rule can still be held to different bars.

**Deletion is scoped by an exact owner token**, not by a cluster-name prefix. See
`naming` for why the prefix in the design is unsafe for cluster names that are
prefixes of each other.
"""

from __future__ import annotations

import dataclasses
import json
import logging
from collections import defaultdict
from dataclasses import dataclass

from . import events
from .config import DEFAULT_MAPPING, VALID_MAPPING_SOURCES, Catalog, Settings
from .declarations import AgentDeclaration, DeclarationReader, DeclarationError
from .langfuse_client import LangfuseClient, LangfuseError
from .metrics import InfoRow, ThresholdRow
from .naming import (
    JUDGE_PROVIDER,
    evaluator_name,
    is_platform_rule,
    owns,
    rule_name,
)

logger = logging.getLogger(__name__)

# Langfuse's observation-target filter that selects a trace's root observation:
# the span with no parent. This is why rules do not depend on the Strands span
# name (D4).
# Select the ONE observation per trace that represents the agent's turn, so a
# trace costs one judge call and the judge sees the user's request and the
# agent's final answer.
#
# This is observation TYPE, not the trace root. The design assumed the root
# observation carried the input and output; measured on the hub, it does not. A
# single agent turn produces 28 observations, and the root is the a2a transport
# span:
#
#   7bb3f4c3  SPAN        a2a...jsonrpc_handler.JSONRPC...   parent=None   in/out: NO
#   bf9b3926  AGENT       invoke_agent eval-smoketest                      in/out: YES
#   e5cb49e4  GENERATION  chat                                             in/out: YES
#   accd9427  GENERATION  llm.call                                         in/out: YES
#   ...plus Bifrost plugin spans, event-loop spans, HTTP spans
#
# Judging the root produced a score of 0 with the comment "No user request or
# agent response provided" — a meaningless number that would have dragged every
# pass ratio down. Filtering on the tag alone judged 3 observations per trace:
# triple the judge cost and three different numbers for one answer.
#
# AGENT is the Strands agent-invocation observation, so this stays independent of
# span NAMES (which the design rightly wanted to avoid depending on) while being
# precise about which observation is the agent's turn. Verified: exactly one
# score per trace, on the observation carrying input and output.
#
# This answers design question Q4, and answers it in the negative.
AGENT_TURN_FILTER = {
    "column": "type",
    "operator": "any of",
    "type": "stringOptions",
    "value": ["AGENT"],
}

# Agent-harness traffic is offline test traffic and must never be sampled into
# the online oap_agent_eval_* series. The harness sends A2A contextId
# `<job-name>-<caseId>` = `oap-harness-<12 hex>-<caseId>`. Must equal strands-agent-base
# app/config.py HARNESS_SESSION_PREFIX.
HARNESS_SESSION_MARKER = "oap-harness-"

# Excludes traces the agent base image tagged source:harness. Langfuse v4.72.0
# InMemoryFilterService.ts, arrayOptions branch: "none of" matches when the
# trace's tags share no element with the value. Needs an image that emits the
# tag; the session clause below covers older images.
HARNESS_TAG_EXCLUSION = {
    "column": "tags",
    "operator": "none of",
    "type": "arrayOptions",
    "value": ["source:harness"],
}

# Excludes harness traffic from images that predate the source:harness tag:
# every image already sets session.id to the contextId. Langfuse v4.72.0
# InMemoryFilterService.ts, string branch: "does not contain" is a substring
# test, and a null sessionId is NOT excluded (so chat without a session is
# still evaluated). scheduleObservationEvals.ts AND-s every clause of a rule
# filter, so both exclusions apply on top of the agent-turn and agent tags.
HARNESS_SESSION_EXCLUSION = {
    "column": "sessionId",
    "operator": "does not contain",
    "type": "string",
    "value": HARNESS_SESSION_MARKER,
}

# How large one rule may get, and why it is a byte budget rather than a tag count.
#
# A group's rule carries one `tags any of` entry per agent, so it grows with the
# fleet. Measured against Langfuse 4.72.0 (issue #136), the only limit is the
# request body: POST and PATCH /api/public/v2/evaluation-rules answer
# 413 "Body exceeded 1mb limit" above 1,048,576 bytes. With worst-case tags (63
# character namespace and name, 40 character cluster: 174 characters) a body of
# 1,048,530 bytes (5,922 tags) was accepted and 1,048,707 bytes (5,923) was not;
# with 44 character tags the edge is about 22,000 tags. A count cap cannot be
# chosen safely when the same limit is 5,922 or 22,000 depending on name length.
#
# Below the limit nothing degrades silently: every accepted rule read back with
# its full tag list, and with a 5,803-tag rule (98% of the limit) the worker
# scored traces tagged with the first, middle and last entries exactly once each,
# and did not score a trace whose tag was absent.
#
# The default budget, DEFAULT_RULE_BODY_BUDGET_BYTES in config, is half the
# limit: the same margin the metrics loop keeps under its request-line limit
# (DEFAULT_TAG_QUERY_BUDGET_BYTES). About 3,000 worst-case agents per rule.

# The largest sibling suffix the size estimate allows for ("-99"). A group would
# need about 300,000 worst-case agents to reach it, far past the project's rule cap.
_SUFFIX_RESERVE_PART = 99

# The chart's catalog ConfigMap (templates/20-catalog-configmap.yaml), in the
# reconciler's own namespace: where platform-level Events go.
CATALOG_CONFIGMAP = "agent-evaluation-catalog"


def _is_sibling_of(name: str, base: str) -> bool:
    """True for `<base>-2`, `<base>-3`, ... (RuleGroup.name for part >= 2)."""
    suffix = name[len(base) + 1 :] if name.startswith(f"{base}-") else ""
    return suffix.isdigit()


def body_bytes(payload: dict) -> int:
    """Size of a rule request body exactly as httpx sends it.

    httpx serializes JSON compactly and without ASCII escaping, then encodes it
    as UTF-8 (httpx._content.encode_json). Measuring any other serialization
    would misjudge the size against a limit that is byte-exact.
    """
    return len(
        json.dumps(payload, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
    )


def split_tags(
    group: "RuleGroup", cluster: str, budget: int
) -> list[tuple[str, ...]]:
    """Split a group's sorted tags into chunks whose rule body fits in `budget`.

    Greedy over the sorted list, so the same set of agents always produces the
    same chunks, and an unchanged group produces byte-identical payloads (which
    keeps the PATCH a no-op). A group that fits returns exactly one chunk, so
    every rule that exists today keeps its name and payload.

    The size is computed incrementally rather than by re-serializing each
    candidate: a compact JSON list of strings is "[" + ",".join(each) + "]", so
    each tag costs its own encoded length plus one comma. The fixed part is
    measured once, with the largest suffix reserved.

    A single tag larger than the budget still gets a rule of its own: one
    oversized request that fails loudly beats dropping an agent.
    """
    overhead = body_bytes(
        dataclasses.replace(group, tags=(), part=_SUFFIX_RESERVE_PART).payload(cluster)
    )
    chunks: list[tuple[str, ...]] = []
    current: list[str] = []
    size = overhead
    for tag in group.tags:
        cost = len(json.dumps(tag, ensure_ascii=False).encode("utf-8"))
        if current:
            cost += 1  # the comma before it
        if current and size + cost > budget:
            chunks.append(tuple(current))
            current, size = [], overhead
            cost -= 1
        current.append(tag)
        size += cost
    if current or not chunks:
        chunks.append(tuple(current))
    return chunks


@dataclass(frozen=True)
class RuleGroup:
    """One Langfuse evaluation rule: an evaluator, a judge and a sampling rate."""

    evaluator: str
    judge: str
    sampling: float
    # Name of the evaluator object in Langfuse, for logging and diagnostics.
    evaluator_object: str
    # Stable Langfuse id of that evaluator. This, not the name, is what the rule
    # is built from: v4 names are not identifiers.
    evaluator_id: str
    tags: tuple[str, ...]
    # 1 for the group's first rule, 2.. for the siblings a split adds. The first
    # keeps the unsuffixed name, so a group that never splits is unchanged and a
    # group that starts splitting keeps its existing rule (no delete/recreate,
    # which would leave traces arriving in between unscored).
    part: int = 1

    def base_name(self, cluster: str) -> str:
        """The group's name: part 1's rule name, and the prefix of its siblings."""
        return rule_name(cluster, self.evaluator, self.judge, self.sampling)

    def name(self, cluster: str) -> str:
        base = self.base_name(cluster)
        return base if self.part == 1 else f"{base}-{self.part}"

    def payload(self, cluster: str) -> dict:
        return {
            "name": self.name(cluster),
            "enabled": True,
            # Evaluators are attached by STABLE ID in v4, and a rule always uses
            # the assigned evaluator's latest version — which is what lets a hub
            # prompt change reach this rule with no action here.
            #
            # variableMapping is null on purpose: it inherits the evaluator's
            # own default mapping, so how a prompt variable is populated is
            # defined once on the evaluator rather than copied into every rule
            # where it could drift.
            "evaluatorAssignments": [
                {"evaluatorId": self.evaluator_id, "variableMapping": None}
            ],
            # Omitted when 1, because the API rejects a null sampling and
            # documents "omit to evaluate every match".
            **({"sampling": self.sampling} if self.sampling < 1 else {}),
            "filter": [
                AGENT_TURN_FILTER,
                {
                    "column": "tags",
                    "operator": "any of",
                    "type": "arrayOptions",
                    "value": list(self.tags),
                },
                # Always on, not behind harness.enabled, so toggling the
                # harness never churns rules. Kept after the `any of` clause.
                HARNESS_TAG_EXCLUSION,
                HARNESS_SESSION_EXCLUSION,
            ],
        }


@dataclass
class ClusterPlan:
    groups: dict[str, RuleGroup]
    thresholds: list[ThresholdRow]
    info: list[InfoRow]
    declared: int
    skipped: int


class ClusterLoop:
    def __init__(
        self,
        settings: Settings,
        catalog: Catalog,
        client: LangfuseClient,
        metrics,
        reader: DeclarationReader,
        recorder: events.EventRecorder,
    ):
        self._settings = settings
        self._catalog = catalog
        self._client = client
        self._metrics = metrics
        self._reader = reader
        self._events = recorder
        # Published by the last pass, so the metrics loop uses the same resolved
        # thresholds the rules were built from rather than resolving twice.
        self.last_plan: ClusterPlan | None = None

    # ── planning (pure, so it is unit-testable without a cluster) ─────────

    def plan(
        self,
        declarations: list[AgentDeclaration],
        published_evaluators: dict[str, str],
    ) -> ClusterPlan:
        """Build this cluster's desired rules.

        `published_evaluators` maps an evaluator object NAME to its stable
        Langfuse id. A name the hub has not published yet is simply absent,
        which is how a cluster running ahead of the hub is detected.
        """
        cluster = self._settings.cluster
        groups: dict[str, RuleGroup] = {}
        members: dict[str, list[str]] = defaultdict(list)
        thresholds: list[ThresholdRow] = []
        info: list[InfoRow] = []
        skipped: set[str] = set()

        for decl in declarations:
            judge = decl.judge or self._catalog.judge_default
            if judge not in self._catalog.judge_aliases:
                self._events.warn(
                    decl.namespace,
                    decl.configmap,
                    events.REASON_UNKNOWN_JUDGE,
                    f"judge {judge!r} is not in the platform's judge list "
                    f"{list(self._catalog.judge_aliases)}; no evaluation rule was "
                    "created for this agent. Ask a platform engineer to add the "
                    "alias, or remove evaluation.judge to use the default.",
                )
                skipped.add(decl.key)
                continue

            try:
                sampling = (
                    decl.sampling
                    if decl.sampling is not None
                    else self._catalog.sampling_for(decl.coverage)
                )
            except Exception as exc:  # ConfigError
                self._events.warn(
                    decl.namespace,
                    decl.configmap,
                    events.REASON_INVALID_DECLARATION,
                    str(exc),
                )
                skipped.add(decl.key)
                continue

            info.append(
                InfoRow(
                    cluster=cluster,
                    namespace=decl.namespace,
                    agent=decl.agent,
                    agent_model=decl.model,
                    judge_model=judge,
                    strictness=decl.strictness,
                    coverage=decl.coverage if decl.sampling is None else "explicit",
                )
            )

            for requested in decl.evaluators:
                entry = self._catalog.evaluators.get(requested.name)
                if entry is None:
                    self._events.warn(
                        decl.namespace,
                        decl.configmap,
                        events.REASON_UNKNOWN_EVALUATOR,
                        f"evaluator {requested.name!r} is not in the platform "
                        f"catalog {sorted(self._catalog.evaluators)}; it was skipped. "
                        "Check the name, or ask a platform engineer to add it.",
                    )
                    skipped.add(decl.key)
                    continue

                object_name = evaluator_name(
                    requested.name, judge, self._catalog.judge_default
                )
                evaluator_id = published_evaluators.get(object_name)
                if evaluator_id is None:
                    # The hub has not published this evaluator yet. This is what a
                    # cluster upgraded ahead of the hub looks like. Skip just this
                    # evaluator and say so: the rule appears on the pass after the
                    # hub lands it, with no action here.
                    self._events.warn(
                        decl.namespace,
                        decl.configmap,
                        events.REASON_EVALUATOR_NOT_PUBLISHED,
                        f"evaluator {object_name!r} is in this cluster's catalog but "
                        "not yet published to the shared Langfuse project, which the "
                        "hub owns. Waiting for the hub to publish it; no action is "
                        "needed here and the rule appears automatically.",
                    )
                    skipped.add(decl.key)
                    continue

                strictness = requested.strictness or decl.strictness
                try:
                    threshold = entry.threshold(strictness)
                except Exception as exc:  # ConfigError
                    self._events.warn(
                        decl.namespace,
                        decl.configmap,
                        events.REASON_INVALID_DECLARATION,
                        str(exc),
                    )
                    skipped.add(decl.key)
                    continue

                thresholds.append(
                    ThresholdRow(
                        cluster=cluster,
                        namespace=decl.namespace,
                        agent=decl.agent,
                        # Catalog name for the metric label, object name for the
                        # Langfuse score filter. See ThresholdRow.
                        evaluator=requested.name,
                        evaluator_object=object_name,
                        threshold=threshold,
                    )
                )

                invalid = [
                    source
                    for source in (entry.mapping or DEFAULT_MAPPING).values()
                    if source not in VALID_MAPPING_SOURCES
                ]
                if invalid:
                    self._events.warn(
                        decl.namespace,
                        decl.configmap,
                        events.REASON_INVALID_DECLARATION,
                        f"evaluator {requested.name!r} maps a variable to "
                        f"{invalid!r}, which an observation rule cannot supply; "
                        f"valid sources are {list(VALID_MAPPING_SOURCES)}. This is "
                        "a platform catalog error, not something this Application "
                        "can fix.",
                    )
                    skipped.add(decl.key)
                    continue

                key = f"{requested.name}\x00{judge}\x00{sampling:.6f}"
                if key not in members:
                    groups[key] = RuleGroup(
                        evaluator=requested.name,
                        judge=judge,
                        sampling=sampling,
                        evaluator_object=object_name,
                        evaluator_id=evaluator_id,
                        tags=(),
                    )
                members[key].append(decl.trace_tag(cluster))

        # Tags are sorted so an unchanged set of agents produces an identical
        # payload, which is what keeps the PATCH in step 4 a no-op. A group whose
        # rule would exceed the body budget becomes several sibling rules
        # (DEFAULT_RULE_BODY_BUDGET_BYTES); one that fits stays exactly as it was.
        budget = self._settings.rule_body_budget_bytes
        split: dict[str, RuleGroup] = {}
        for key, group in groups.items():
            full = dataclasses.replace(group, tags=tuple(sorted(set(members[key]))))
            chunks = split_tags(full, cluster, budget)
            for part, chunk in enumerate(chunks, start=1):
                split[f"{key}\x00{part}"] = dataclasses.replace(
                    full, tags=chunk, part=part
                )
            if len(chunks) > 1:
                self._report_split(full, len(chunks), budget)
        groups = split

        return ClusterPlan(
            groups=groups,
            thresholds=thresholds,
            info=info,
            declared=len(declarations),
            skipped=len(skipped),
        )

    def _report_split(self, group: RuleGroup, rules: int, budget: int) -> None:
        """Say that a group needed more than one rule, before the rule cap bites.

        Splitting is the designed behaviour, not a fault, but every sibling uses
        one of the project's `max_active_rules`, which the whole fleet shares.
        Reported on the catalog ConfigMap in the reconciler's own namespace,
        because the remedy (a larger budget, fewer distinct sampling rates or
        judges) is a platform decision, not something any one agent team can do.
        """
        message = (
            f"evaluator {group.evaluator_object!r} (judge {group.judge}, sampling "
            f"{group.sampling}) covers {len(group.tags)} agents on this cluster; "
            f"one rule would exceed the {budget}-byte rule budget, so it uses "
            f"{rules} rules. Every one counts against the project's cap of "
            f"{self._settings.max_active_rules} active rules, shared by all clusters."
        )
        logger.warning("%s", message)
        self._events.warn(
            self._settings.namespace,
            CATALOG_CONFIGMAP,
            events.REASON_RULE_SPLIT,
            message,
        )

    def _report_rule_cap(
        self,
        base: str,
        parts: list[RuleGroup],
        missing: list[RuleGroup],
        room: int,
        mine: dict,
        others: int,
    ) -> None:
        """Say that a group was left unchanged because its rules do not fit the cap.

        Reporting the cap is better than letting Langfuse 409 part-way through a
        pass, and leaving the group untouched is better than applying part of
        it: agents already in an existing rule keep being scored.
        """
        first = parts[0]
        message = (
            f"evaluator {first.evaluator_object!r} (judge {first.judge}, sampling "
            f"{first.sampling}) needs {len(parts)} rule(s) for "
            f"{sum(len(p.tags) for p in parts)} agents on this cluster, "
            f"{len(missing)} of them new, but the project's cap of "
            f"{self._settings.max_active_rules} active rules leaves room for "
            f"{max(room, 0)} (this cluster owns {len(mine)}, other clusters "
            f"{others}). Its existing rules were left unchanged, so agents already "
            "being scored still are; agents not yet in a rule are not scored "
            "until there is room."
        )
        logger.error("%s", message)
        self._metrics.errors.labels(self._settings.cluster, "rules").inc()
        self._events.warn(
            self._settings.namespace,
            CATALOG_CONFIGMAP,
            events.REASON_RULE_LIMIT,
            message,
        )

    # ── applying ──────────────────────────────────────────────────────────

    def run_once(self) -> bool:
        cluster = self._settings.cluster
        ok = True

        try:
            declarations, malformed = self._reader.list()
        except DeclarationError as exc:
            self._metrics.errors.labels(cluster, "rules").inc()
            logger.error("%s", exc)
            return False

        for cm, message in malformed:
            self._events.warn(
                cm.metadata.namespace,
                cm.metadata.name,
                events.REASON_INVALID_DECLARATION,
                message,
            )

        try:
            published = self._published_evaluator_ids()
        except LangfuseError as exc:
            self._metrics.errors.labels(cluster, "rules").inc()
            logger.error("could not list evaluators: %s", exc)
            return False

        plan = self.plan(declarations, published)
        plan.skipped += len(malformed)
        self.last_plan = plan

        # A SUCCESSFUL but empty evaluator list is not evidence that this
        # cluster's rules should go away.
        #
        # An error from list_evaluators() aborts the pass above, but an empty
        # `{"data": []}` used to fall through as if the project legitimately had
        # no catalog: every evaluator resolved to not-published, so `desired`
        # came out empty, and the reconcile loop below deleted every rule this
        # cluster owns — recreating them on the next pass. That is worse than it
        # sounds. A Langfuse rule only judges observations that arrive AFTER it
        # exists, so every request in that window is permanently unscored, and
        # the only trace of it is a pair of delete/create log lines.
        #
        # Deleting needs positive evidence, so it requires a catalog we could
        # actually read. Nothing is lost by returning early: with no published
        # evaluators every group is unresolvable, so there is nothing to create
        # or update either, and plan() has already raised the per-agent events
        # that say which evaluator is missing.
        #
        # The legitimate teardown path — every agent dropped its `evaluation`
        # block — is unaffected: the catalog is still readable there, so
        # `published` is non-empty and `desired` is empty for the real reason.
        if not published:
            self._metrics.errors.labels(cluster, "rules").inc()
            logger.error(
                "evaluator catalog came back empty: leaving this cluster's rules "
                "untouched (%d agent(s) had asked for evaluation). Either the hub "
                "has not published its catalog yet, or this is a transient empty "
                "read; neither is a reason to stop evaluating agents that asked "
                "for it.",
                plan.declared,
            )
            self._metrics.agents_declared.labels(cluster).set(plan.declared)
            self._metrics.agents_skipped.labels(cluster).set(plan.skipped)
            return False

        try:
            existing_rules = self._client.list_evaluation_rules()
        except LangfuseError as exc:
            self._metrics.errors.labels(cluster, "rules").inc()
            logger.error("could not list evaluation rules: %s", exc)
            return False

        mine = {
            r["name"]: r
            for r in existing_rules
            if r.get("name") and owns(r["name"], cluster)
        }
        others = sum(
            1
            for r in existing_rules
            if r.get("name")
            and is_platform_rule(r["name"])
            and not owns(r["name"], cluster)
        )

        desired = {g.name(cluster): g for g in plan.groups.values()}

        # A GROUP IS APPLIED WHOLE OR NOT AT ALL.
        #
        # Splitting changes an existing rule's agent list: part 1 shrinks to its
        # first chunk and the rest move to siblings. If part 1 were patched and a
        # sibling then refused (the project at max_active_rules, or a failed
        # create), every agent in that sibling would stop being scored, with
        # nothing but a log line to say so. So each group's missing rules are
        # counted against the cap up front, created before any of its existing
        # rules is touched, and the existing rules are patched only once every
        # sibling exists. A group that cannot be applied whole is left exactly
        # as it is in Langfuse: agents already scored keep being scored.
        by_group: dict[str, list[RuleGroup]] = defaultdict(list)
        for group in plan.groups.values():
            by_group[group.base_name(cluster)].append(group)

        room = self._settings.max_active_rules - others - len(mine)
        held: set[str] = set()  # group base names left untouched this pass
        for base, parts in sorted(by_group.items()):
            parts.sort(key=lambda g: g.part)
            missing = [g for g in parts if g.name(cluster) not in mine]

            if len(missing) > room:
                ok = False
                held.add(base)
                self._report_rule_cap(base, parts, missing, room, mine, others)
                continue

            failed = False
            for group in missing:
                name = group.name(cluster)
                payload = group.payload(cluster)
                try:
                    self._client.create_evaluation_rule(payload)
                except LangfuseError as exc:
                    ok = False
                    failed = True
                    self._metrics.errors.labels(cluster, "rules").inc()
                    logger.error("could not create rule %s: %s", name, exc)
                    continue
                mine[name] = payload
                room -= 1
                logger.info(
                    "created rule %s (evaluator=%s judge=%s sampling=%s agents=%d)",
                    name,
                    group.evaluator_object,
                    group.judge,
                    group.sampling,
                    len(group.tags),
                )
            if failed:
                # Some sibling does not exist, so shrinking an existing rule now
                # would drop its agents. Retried on the next pass; meanwhile the
                # siblings that were created overlap the unshrunk rule, which
                # scores a trace twice rather than not at all.
                held.add(base)
                logger.error(
                    "not updating the existing rules of %s until every sibling "
                    "exists; retrying next pass",
                    base,
                )
                continue

            created = {g.name(cluster) for g in missing}
            for group in parts:
                name = group.name(cluster)
                if name in created:
                    continue
                current = mine[name]
                payload = group.payload(cluster)
                if self._rule_matches(current, payload):
                    continue
                rule_id = current.get("id")
                if not rule_id:
                    continue
                try:
                    self._client.update_evaluation_rule(rule_id, payload)
                    logger.info("updated rule %s (agents=%d)", name, len(group.tags))
                except LangfuseError as exc:
                    ok = False
                    self._metrics.errors.labels(cluster, "rules").inc()
                    logger.error("could not update rule %s: %s", name, exc)

        for name, rule in sorted(mine.items()):
            if name in desired or not rule.get("id"):
                continue
            # A held group keeps every rule it has, including a sibling the new
            # plan no longer wants: deleting it would drop its agents too.
            if any(_is_sibling_of(name, base) for base in held):
                continue
            try:
                self._client.delete_evaluation_rule(rule["id"])
                del mine[name]
                logger.info("deleted rule %s: no agent needs it any more", name)
            except LangfuseError as exc:
                ok = False
                self._metrics.errors.labels(cluster, "rules").inc()
                logger.error("could not delete rule %s: %s", name, exc)

        # What this cluster owns in Langfuse after the pass, which differs from
        # the plan while a group is held.
        self._metrics.rules_active.labels(cluster).set(len(mine))
        # Replaced as a set each pass, so a rule that is gone leaves no series.
        # Only for rules that now carry their planned payload: a held group's
        # rules still hold their previous lists.
        self._metrics.rule_budget_ratio.clear()
        budget = self._settings.rule_body_budget_bytes
        for name, group in desired.items():
            if name not in mine or group.base_name(cluster) in held:
                continue
            self._metrics.rule_budget_ratio.labels(cluster, name).set(
                body_bytes(group.payload(cluster)) / budget
            )
        self._metrics.agents_declared.labels(cluster).set(plan.declared)
        self._metrics.agents_skipped.labels(cluster).set(plan.skipped)
        self._metrics.publish_thresholds(plan.thresholds)
        self._metrics.publish_info(plan.info)
        return ok

    def _published_evaluator_ids(self) -> dict[str, str]:
        """Evaluator object name -> stable id, for the evaluators the hub owns.

        Only evaluators bound to the platform's judge provider are considered.
        v4 names are not identifiers, so a human could create their own
        `safety` in the UI; attaching a rule to that one would silently score
        agents with somebody's draft prompt.
        """
        ids: dict[str, str] = {}
        for item in self._client.list_evaluators():
            name, ident = item.get("name"), item.get("id")
            if not name or not ident:
                continue
            if (item.get("modelConfig") or {}).get("provider") != JUDGE_PROVIDER:
                continue
            # Oldest wins, so repeated passes keep choosing the same object.
            if name in ids:
                continue
            ids[name] = ident
        return ids

    @staticmethod
    def _rule_matches(current: dict, desired: dict) -> bool:
        """Compare only the fields this loop sets, so a pass is idempotent."""
        # Compare the assigned evaluator IDS. Langfuse echoes assignments back
        # enriched with the resolved version and the evaluator's definition, so
        # comparing whole objects would make every pass look like a change.
        if _assigned_ids(current) != _assigned_ids(desired):
            return False
        if bool(current.get("enabled")) != desired["enabled"]:
            return False
        # Sampling is omitted from the payload when it is 1, because the API
        # rejects null and treats absent as "every match" — so an absent value
        # on either side means 1, not 0.
        if abs(_sampling_of(current) - _sampling_of(desired)) > 1e-9:
            return False
        # The WHOLE filter, not just the agent tags. Comparing only the tags
        # left the reconciler unable to converge on a filter change: when the
        # root-span clause was corrected, every rule already in Langfuse kept
        # the old, non-matching clause forever, because the tags were identical
        # so the rule looked up to date. A rule whose filter cannot be corrected
        # silently scores nothing.
        return _filter_of(current) == _filter_of(desired)


def _sampling_of(rule: dict) -> float:
    value = rule.get("sampling")
    return 1.0 if value is None else float(value)


def _filter_of(rule: dict) -> list[tuple]:
    """A rule's filter, normalised so two equivalent filters compare equal.

    Sorted because clause order is not meaningful, and values are sorted within
    a clause for the same reason. Only the fields this loop sets are included,
    so a field Langfuse adds on read cannot make an unchanged rule look changed.
    """
    out = []
    for clause in rule.get("filter") or []:
        value = clause.get("value")
        if isinstance(value, list):
            value = tuple(sorted(str(v) for v in value))
        out.append(
            (
                str(clause.get("column") or ""),
                str(clause.get("operator") or ""),
                str(clause.get("type") or ""),
                value,
            )
        )
    return sorted(out, key=repr)


def _tags_of(rule: dict) -> list[str]:
    for clause in rule.get("filter") or []:
        if clause.get("column") == "tags" and clause.get("operator") == "any of":
            return sorted(clause.get("value") or [])
    return []


def _assigned_ids(rule: dict) -> list[str]:
    """The stable ids of the evaluators attached to a rule, sorted."""
    return sorted(
        a.get("evaluatorId") or ((a.get("evaluator") or {}).get("id") or "")
        for a in (rule.get("evaluatorAssignments") or [])
    )


def _mapping_for(evaluator) -> tuple[tuple[str, str], ...]:
    """variable -> observation field for one catalog entry.

    Defaults to the two variables every catalog prompt uses. An entry whose
    prompt also scores tool calls declares the mapping explicitly, because
    `tool_calls` is only present on observations that made any.
    """
    items = evaluator.mapping or DEFAULT_MAPPING
    return tuple(sorted(items.items()))
