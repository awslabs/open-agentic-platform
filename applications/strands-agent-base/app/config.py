"""Configuration management for Strands agent."""

import json
import os
from typing import Optional


def _int_env(name: str, default: int, minimum: int) -> int:
    """Read an integer env var; fall back to ``default`` if unset or not an int."""
    try:
        value = int(os.getenv(name, str(default)).strip())
    except ValueError:
        return default
    return max(minimum, value)


# A2A contextId prefixes that identify where a request came from. The harness
# prefix is a platform contract shared with applications/agent-evaluation (the
# cluster_loop exclusion of harness traffic from online evaluation, and the
# harness runner that sends `oap-harness-<12 hex>-<caseId>`) and documented in
# docs/architecture/agent-evaluation.md. Change all of them together.
HARNESS_SESSION_PREFIX = "oap-harness-"
# Set by the incident-bridge for autonomous RCA: "incident-<fingerprint>".
RCA_SESSION_PREFIX = "incident-"


def trace_source(session_id: str | None) -> str:
    """The `source:<x>` trace tag value for a request's session id (contextId).

    "harness" for offline agent-harness traffic, "rca" for incident-bridge
    traffic, "chat" for everything else, including a missing session id. Prefix
    semantics: a contextId that merely contains a marker mid-string is chat.
    """
    session_id = session_id or ""
    if session_id.startswith(HARNESS_SESSION_PREFIX):
        return "harness"
    if session_id.startswith(RCA_SESSION_PREFIX):
        return "rca"
    return "chat"


class Config:
    """Application configuration from environment variables."""

    # Agent configuration
    AGENT_NAME: str = os.getenv("AGENT_NAME", "strands-agent")
    AGENT_DESCRIPTION: str = os.getenv(
        "AGENT_DESCRIPTION", "A Strands agent with A2A protocol support"
    )
    # Where this agent runs. Supplied by the platform (the agent component sets
    # both), and used only to scope this agent's Langfuse trace tag so continuous
    # evaluation can tell one deployment of an Application from another: every
    # cluster's traces land in the same hub Langfuse project, so the same
    # Application on dev and prod would otherwise be one indistinguishable series.
    # Both default to empty, which is what a local run looks like, and the scoped
    # tag is then simply not added.
    CLUSTER_NAME: str = os.getenv("CLUSTER_NAME", "")
    AGENT_NAMESPACE: str = os.getenv("AGENT_NAMESPACE", "")
    
    # System prompt
    SYSTEM_PROMPT: str = os.getenv(
        "SYSTEM_PROMPT",
        """You are a helpful AI assistant with access to various tools and capabilities.
You can help with general questions, data analysis, and task automation.
Always be clear, concise, and helpful in your responses.
Use the A2A protocol to communicate with other agents when needed.
When tools are available, always prefer using them over relying on your training data.
For example, always use the time tool when asked about the current time or date.""",
    )
    
    # Model configuration
    MODEL_ID: str = os.getenv("MODEL_ID", "claude-sonnet")
    AWS_REGION: str = os.getenv("AWS_REGION", "us-west-2")
    # Max output tokens per generation. The previous hardcoded value of 1000 was
    # too low for an agent that reasons *and* calls tools: a long reasoning
    # preamble could exhaust the budget and raise MaxTokensReachedException
    # before any tool (e.g. opening a PR/MR) was ever invoked. Configurable via
    # env, default 4096.
    MAX_TOKENS: int = int(os.getenv("MAX_TOKENS", "4096"))
    # Sampling temperature. Omitted by default so the model uses its own: newer
    # Bedrock models (e.g. Claude Sonnet 5) reject non-default values with a 400.
    _MODEL_TEMPERATURE_RAW = os.getenv("MODEL_TEMPERATURE", "").strip()
    MODEL_TEMPERATURE: Optional[float] = (
        None
        if _MODEL_TEMPERATURE_RAW.lower() in ("", "none")
        else float(_MODEL_TEMPERATURE_RAW)
    )

    # When the model hits MAX_TOKENS mid-answer, Strands raises
    # MaxTokensReachedException. Left unhandled the A2A task goes to `failed`
    # (the chat shows an opaque "Agent execution failed" with the answer cut off
    # and no explanation). With this enabled, the agent instead finishes the
    # turn gracefully: it streams the partial answer it already produced, then
    # appends MAX_TOKENS_NOTICE so the user sees *why* it stopped. Disable to
    # restore the raise-and-fail behaviour.
    MAX_TOKENS_NOTICE_ENABLED: bool = os.getenv(
        "MAX_TOKENS_NOTICE_ENABLED", "true"
    ).lower() not in ("false", "0", "no")
    MAX_TOKENS_NOTICE: str = os.getenv(
        "MAX_TOKENS_NOTICE",
        "⚠️ Response truncated — the per-request output limit "
        "(MAX_TOKENS) was reached. Ask me to continue, or narrow the "
        "request for a shorter answer.",
    )

    # Max tool calls the agent runs at the same time within one model turn.
    # strands defaults to unlimited, which can OOM a per-request-process MCP
    # server on fleet-wide questions. 1 = sequential. Non-numeric falls back to 4; values below 1 become 1.
    TOOL_MAX_CONCURRENCY: int = _int_env("TOOL_MAX_CONCURRENCY", 4, minimum=1)

    # LLM Gateway configuration (Bifrost, OpenAI-compatible endpoint at /v1)
    LLM_GATEWAY_URL: str = os.getenv(
        "LLM_GATEWAY_URL",
        "http://bifrost.bifrost.svc.cluster.local:8080/v1"
    )
    # Bifrost virtual key — presented to the gateway via the x-bf-vk header.
    LLM_GATEWAY_API_KEY: str = os.getenv("LLM_GATEWAY_API_KEY", "")
    # "workload-token": send the projected ServiceAccount token (WORKLOAD_TOKEN_PATH) as the
    # bearer on model calls. Set by the agent component when guardrails are enabled, because
    # the guardrail routes sit behind the gateway's JWT policy. Unset keeps the Bifrost
    # request headers exactly as they were.
    LLM_GATEWAY_AUTH_MODE: str = os.getenv("LLM_GATEWAY_AUTH_MODE", "")
    # The agent-gateway chart's guardrails.rejectMessage. The agent component sets it from the
    # same platform value when guardrails are on; the default is the chart default.
    GUARDRAIL_REJECT_MESSAGE: str = os.getenv(
        "GUARDRAIL_REJECT_MESSAGE", "The request was blocked by the platform guardrail.")
    
    # AgentGateway MCP proxy base URL (internal cluster DNS)
    GATEWAY_URL: str = os.getenv(
        "GATEWAY_URL",
        "http://agentgateway-proxy.agentgateway-system.svc.cluster.local:8080"
    )

    # MCP server names to load via the gateway (comma-separated, maps to /mcp/<name>)
    MCP_SERVER_NAMES_RAW: Optional[str] = os.getenv("MCP_SERVER_NAMES")

    # Longest one MCP connect attempt may take (session start plus the initial
    # tools/list), per server. Bounds only connecting, never tool calls, so a
    # backend that accepts the connection and never answers cannot hang /ready.
    # It is also the start timeout of the in-place recycle of workload
    # connections (every 45 min), which was the strands default of 30 s before:
    # a backend that takes longer than this to answer a reconnect fails that
    # recycle, and its tools fail until the next one while /ready stays 200.
    # All missing servers are tried in parallel, so a /ready call takes at most
    # this plus the abort grace (agent._MCP_ABORT_GRACE_SECONDS, 1 s), however
    # many servers are silent. Keep that sum below the readiness probe's
    # timeoutSeconds (10, platform/oam/definitions/components/agent.cue) so the
    # kubelet reads the 503 and its reason instead of timing out; the default
    # of 8 leaves that margin. A server that needs longer than this to connect
    # the first time never becomes ready: raise it (and the probe timeout).
    # Non-numeric falls back to 8; values below 1 become 1.
    MCP_CONNECT_TIMEOUT_SECONDS: int = _int_env("MCP_CONNECT_TIMEOUT_SECONDS", 8, minimum=1)

    # Which credential outbound MCP calls carry. Default (unset or any value other
    # than true/1/yes): the agent's own ServiceAccount token, so the gateway knows
    # which agent is calling. "true" forwards the caller's bearer token instead,
    # the passthrough the MCP spec forbids. The platform chart always sets this
    # (global.agentIdentity.propagateCallerToken); the safe default covers images
    # run without it. main.py logs the active mode at startup.
    PROPAGATE_CALLER_TOKEN: bool = os.getenv("PROPAGATE_CALLER_TOKEN", "false").strip().lower() in (
        "true",
        "1",
        "yes",
    )

    @property
    def MCP_SERVER_NAMES(self) -> list[str]:
        """Parse MCP server names from comma-separated string."""
        if not self.MCP_SERVER_NAMES_RAW:
            return []
        return [s.strip() for s in self.MCP_SERVER_NAMES_RAW.split(",") if s.strip()]

    @property
    def MCP_SERVER_URLS(self) -> list[str]:
        """Build full MCP URLs from server names via the gateway."""
        return [
            f"{self.GATEWAY_URL}/mcp/{name}"
            for name in self.MCP_SERVER_NAMES
        ]
    
    # Memory configuration
    MEMORY_PROVIDER: Optional[str] = os.getenv("MEMORY_PROVIDER")
    _MEMORY_CONFIG_RAW: Optional[str] = os.getenv("MEMORY_CONFIG")

    @property
    def MEMORY_CONFIG(self) -> dict:
        """Parse MEMORY_CONFIG from JSON string."""
        if not self._MEMORY_CONFIG_RAW:
            return {}
        return json.loads(self._MEMORY_CONFIG_RAW)

    # Server configuration
    PORT: int = int(os.getenv("PORT", "8083"))
    HOST: str = os.getenv("HOST", "0.0.0.0")
    LOG_LEVEL: str = os.getenv("LOG_LEVEL", "INFO")
    
    # A2A configuration
    A2A_BASE_PATH: str = ""  # Mount at root
    
    def scoped_agent_tag(self) -> Optional[str]:
        """Cluster-scoped identity for this agent, or None off-platform.

        `agent:<cluster>/<namespace>/<name>`. Continuous agent evaluation's
        Langfuse rules select an agent's traces by exactly this tag, and the
        reports group by it.

        Returns None unless BOTH halves are present. A local run has no cluster,
        and emitting something like `agent://support` would be worse than
        emitting nothing: it would match a rule's tag filter for an agent on no
        cluster.

        Lives here, not in agent.py, so it is importable and testable without
        the model and AWS SDK stack that module pulls in.
        """
        if self.CLUSTER_NAME and self.AGENT_NAMESPACE:
            return f"agent:{self.CLUSTER_NAME}/{self.AGENT_NAMESPACE}/{self.AGENT_NAME}"
        return None

    def __repr__(self) -> str:
        """String representation of config (hiding sensitive data)."""
        return (
            f"Config(agent_name={self.AGENT_NAME}, "
            f"model_id={self.MODEL_ID}, "
            f"max_tokens={self.MAX_TOKENS}, "
            f"region={self.AWS_REGION}, "
            f"llm_gateway={self.LLM_GATEWAY_URL}, "
            f"llm_auth_mode={self.LLM_GATEWAY_AUTH_MODE or 'none'}, "
            f"mcp_servers={self.MCP_SERVER_NAMES}, "
            f"port={self.PORT})"
        )


# Global config instance
config = Config()
