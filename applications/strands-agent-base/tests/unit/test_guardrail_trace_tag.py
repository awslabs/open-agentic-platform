"""A refused model call tags the trace of the affected request.

Real strands Agent, a stub model that fails like the guarded route does, and an
in-memory span exporter. The assertions read the exported spans, so they prove the
tag reaches the same trace id the source and identity tags are on.
"""
import contextlib
from typing import ClassVar

import pytest
from opentelemetry import trace as trace_api
from opentelemetry.sdk.trace import TracerProvider
from opentelemetry.sdk.trace.export import SimpleSpanProcessor
from opentelemetry.sdk.trace.export.in_memory_span_exporter import InMemorySpanExporter
from strands import Agent
from strands.models.model import Model

from app import agent as agent_mod
from app import guardrail_trace
from app.config import config

PROMPT = "SECRET-PROMPT-TEXT jane.doe@example.com"
REJECT = "The request was blocked by the platform guardrail."


class _HttpError(Exception):
    """Shaped like openai.APIStatusError: a status_code and the body in str()."""

    def __init__(self, status_code, body):
        super().__init__(f"Error code: {status_code} - {body}")
        self.status_code = status_code


class _Model(Model):
    def __init__(self, error=None):
        self.error = error

    def update_config(self, **kw): ...

    def get_config(self): return {}

    async def structured_output(self, *a, **k):
        raise NotImplementedError
        yield

    async def stream(self, *a, **k):
        if self.error:
            raise self.error
        yield {"messageStart": {"role": "assistant"}}
        yield {"contentBlockStart": {"start": {}}}
        yield {"contentBlockDelta": {"delta": {"text": "ok"}}}
        yield {"contentBlockStop": {}}
        yield {"messageStop": {"stopReason": "end_turn"}}


@pytest.fixture
def spans(monkeypatch):
    exporter = InMemorySpanExporter()
    provider = TracerProvider()
    provider.add_span_processor(SimpleSpanProcessor(exporter))
    monkeypatch.setattr(trace_api, "get_tracer_provider", lambda: provider)
    import strands.telemetry.tracer as t
    monkeypatch.setattr(t, "_tracer_instance", None, raising=False)
    return exporter


def _agent(monkeypatch, error=None, guarded=True, profile="standard"):
    monkeypatch.setattr(config, "LLM_GATEWAY_AUTH_MODE", "workload-token" if guarded else "")
    monkeypatch.setattr(config, "LLM_GATEWAY_URL", f"http://gw:8080/llm/{profile}/v1")
    a = Agent(model=_Model(error), callback_handler=None, tools=[],
              trace_attributes=agent_mod._trace_attributes("sess-1", "user-1"))
    agent_mod.install_violation_tag(a)
    return a


async def _run(a):
    # the refusal propagates; the test reads the trace
    with contextlib.suppress(_HttpError):
        await a.invoke_async(PROMPT)


def _tags_by_trace(exporter):
    out = {}
    for s in exporter.get_finished_spans():
        tags = s.attributes.get("langfuse.trace.tags")
        if tags:
            out.setdefault(s.context.trace_id, []).append(list(tags))
    return out


def _all_text(exporter):
    return " ".join(f"{k}={v}" for s in exporter.get_finished_spans()
                    for k, v in s.attributes.items() if k.startswith(("tags", "langfuse.trace")))


@pytest.mark.asyncio
async def test_refused_call_tags_the_same_trace_and_keeps_existing_tags(monkeypatch, spans):
    a = _agent(monkeypatch, _HttpError(403, REJECT))
    await _run(a)
    by_trace = _tags_by_trace(spans)
    agent_spans = [s for s in spans.get_finished_spans() if s.attributes.get("langfuse.trace.tags")]
    assert len({s.context.trace_id for s in agent_spans}) == 1
    final = by_trace[agent_spans[0].context.trace_id][-1]
    assert "guardrail:blocked" in final and "guardrail:profile:standard" in final
    assert "source:chat" in final and config.AGENT_NAME in final
    assert "guardrail:error" not in final


@pytest.mark.asyncio
async def test_failed_closed_guard_is_a_separate_tag_not_a_violation(monkeypatch, spans):
    await _run(_agent(monkeypatch, _HttpError(503, "failed to process LLM request")))
    text = _all_text(spans)
    assert "guardrail:error" in text and "guardrail:blocked" not in text


@pytest.mark.asyncio
async def test_clean_call_has_no_violation_tag(monkeypatch, spans):
    await _run(_agent(monkeypatch))
    assert "guardrail:" not in _all_text(spans)
    assert _tags_by_trace(spans)  # the source tags are still there


@pytest.mark.asyncio
async def test_unguarded_agent_never_emits_it(monkeypatch, spans):
    await _run(_agent(monkeypatch, _HttpError(403, REJECT), guarded=False))
    assert "guardrail:" not in _all_text(spans)


@pytest.mark.asyncio
async def test_route_authorization_denial_is_not_a_violation(monkeypatch, spans):
    await _run(_agent(monkeypatch, _HttpError(403, "authorization failed")))
    assert "guardrail:" not in _all_text(spans)


@pytest.mark.asyncio
async def test_no_prompt_or_refusal_text_in_tags(monkeypatch, spans):
    await _run(_agent(monkeypatch, _HttpError(403, REJECT)))
    text = _all_text(spans)
    assert "SECRET-PROMPT-TEXT" not in text and "jane.doe" not in text
    assert "platform guardrail" not in text


def test_profile_comes_from_the_route_url(monkeypatch):
    monkeypatch.setattr(config, "LLM_GATEWAY_URL", "http://gw/llm/strict/v1")
    assert guardrail_trace.guardrail_profile() == "strict"
    monkeypatch.setattr(config, "LLM_GATEWAY_URL", "http://bifrost:8080/v1")
    assert guardrail_trace.guardrail_profile() is None


@pytest.mark.asyncio
async def test_unrelated_403_body_is_not_a_violation(monkeypatch, spans):
    await _run(_agent(monkeypatch, _HttpError(403, "model access denied for this account")))
    assert "guardrail:" not in _all_text(spans)


@pytest.mark.asyncio
async def test_custom_reject_message_is_matched(monkeypatch, spans):
    monkeypatch.setattr(config, "GUARDRAIL_REJECT_MESSAGE", "Blocked by policy X.")
    await _run(_agent(monkeypatch, _HttpError(403, "Blocked by policy X.")))
    assert "guardrail:blocked" in _all_text(spans)


def test_second_refusal_in_one_turn_keeps_the_first_tags(monkeypatch):
    monkeypatch.setattr(config, "LLM_GATEWAY_AUTH_MODE", "workload-token")
    monkeypatch.setattr(config, "LLM_GATEWAY_URL", "http://gw:8080/llm/standard/v1")

    class _Span:
        attributes: ClassVar[dict] = {}

        def set_attribute(self, k, v):
            self.attributes[k] = v

    class _Event:
        exception = None

    a = Agent(model=_Model(), callback_handler=None, tools=[],
              trace_attributes=agent_mod._trace_attributes("sess-1", "user-1"))
    a.trace_span = _Span()
    agent_mod.install_violation_tag(a)
    entries = a.hooks._registered_callbacks[guardrail_trace.AfterModelCallEvent]
    hook = next(e.callback for e in entries if e.callback.__name__ == "_on_model_call")
    for status, body in ((503, "failed"), (403, REJECT)):
        ev = _Event()
        ev.exception = _HttpError(status, body)
        hook(ev)
    tags = a.trace_span.attributes["langfuse.trace.tags"]
    assert "guardrail:error" in tags and "guardrail:blocked" in tags
