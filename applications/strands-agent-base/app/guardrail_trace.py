"""Langfuse trace tags for a model call the agent gateway's guardrail refused.

The guarded route answers a content violation with HTTP 403 and the platform's
rejection message, and a guard that could not run (fail closed) with HTTP 503. The
two are different tags so "the guardrail broke" never reads as "the agent misbehaved"
(docs/architecture/agent-guardrails.md D8).

Tags carry the outcome and the profile name only. The refusal text, the prompt and
the guard's findings are never copied: Bedrock's trace returns unmasked values.
"""
import logging
from typing import Optional

from strands.hooks import AfterModelCallEvent

from .config import config

logger = logging.getLogger(__name__)

TAG_BLOCKED = "guardrail:blocked"
TAG_ERROR = "guardrail:error"
TAG_PROFILE_PREFIX = "guardrail:profile:"
# A 403 on a guarded route is also what the route's access rule answers for an agent
# without a grant ("authorization failed"), and what an upstream denial can look like.
# Only a body carrying the platform's rejection message is a guardrail violation.


def is_guarded() -> bool:
    """The agent's model calls go through a guardrail route (set by the platform)."""
    return config.LLM_GATEWAY_AUTH_MODE == "workload-token"


def guardrail_profile() -> Optional[str]:
    """The profile in LLM_GATEWAY_URL ``.../llm/<profile>/v1``, else None."""
    parts = [p for p in config.LLM_GATEWAY_URL.split("/") if p]
    if "llm" in parts:
        i = parts.index("llm")
        if i + 1 < len(parts) and parts[i + 1] != "v1":
            return parts[i + 1]
    return None


def violation_tags(exc: Optional[BaseException]) -> list[str]:
    """The tags to add for a failed model call. Empty when it is not a guardrail refusal."""
    if exc is None or not is_guarded():
        return []
    status = getattr(exc, "status_code", None)
    reject = (config.GUARDRAIL_REJECT_MESSAGE or "").strip().lower()
    if status == 403 and reject and reject in str(exc).lower():
        tags = [TAG_BLOCKED]
        profile = guardrail_profile()
        if profile:
            tags.append(TAG_PROFILE_PREFIX + profile)
        return tags
    if status == 503:
        return [TAG_ERROR]
    return []


def install_violation_tag(agent) -> None:
    """Add the violation tags to the trace of the request whose model call was refused.

    Runs after the model call, inside the agent's trace span, so the tags land on the
    same Langfuse trace as the source and identity tags, which are kept.
    """
    if not is_guarded():
        return

    def _on_model_call(event: AfterModelCallEvent) -> None:
        extra = violation_tags(event.exception)
        span = getattr(agent, "trace_span", None)
        if not extra or span is None:
            return
        # Start from the span's current tags so a second refusal in one turn (a retry)
        # adds to the first instead of replacing it.
        current = getattr(span, "attributes", None) or {}
        tags = list(current.get("langfuse.trace.tags")
                    or (getattr(agent, "trace_attributes", None) or {}).get("langfuse.trace.tags", []))
        tags += [t for t in extra if t not in tags]
        span.set_attribute("langfuse.trace.tags", tags)
        span.set_attribute("tags", tags)
        logger.warning("Model call refused by the guardrail route: status=%s tags=%s",
                       getattr(event.exception, "status_code", None), extra)

    agent.add_hook(_on_model_call, AfterModelCallEvent)
