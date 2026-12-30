"""The MCP connect bound (MCP_CONNECT_TIMEOUT_SECONDS) against real backends.

These tests run the real strands MCPClient and the real streamable HTTP
transport against local servers on 127.0.0.1, so they also catch a strands
upgrade that changes how a timed-out start can be unblocked:
  * a backend that accepts the TCP connection and never answers must not hang
    /ready, and /ready must stay bounded on the next probe (lock released);
  * a backend that answers the handshake but never answers tools/list is bounded
    the same way;
  * a tool call that takes longer than the bound must NOT be cut: the bound
    covers connecting only.
"""

import asyncio
import socket
import threading
import time

import pytest
import uvicorn
from mcp.server.mcpserver import MCPServer

from app import agent as agent_mod
from app.config import config

BOUND = 1  # seconds; config.MCP_CONNECT_TIMEOUT_SECONDS for these tests
# Bound + the abort grace + slack for a loaded CI host. Without the fix the
# black-hole case takes the httpx read timeout (300 s) or never returns.
LIMIT = BOUND + agent_mod._MCP_ABORT_GRACE_SECONDS + 3


def _listening_socket() -> socket.socket:
    sock = socket.socket()
    sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    sock.bind(("127.0.0.1", 0))
    sock.listen(64)
    return sock


class _BlackHole:
    """Accepts every TCP connection and never sends a byte."""

    def __init__(self):
        self.sock = _listening_socket()
        self.port = self.sock.getsockname()[1]
        self.conns: list = []
        threading.Thread(target=self._accept, daemon=True).start()

    def _accept(self):
        while True:
            try:
                conn, _ = self.sock.accept()
            except OSError:
                return
            self.conns.append(conn)

    def close(self):
        for conn in self.conns:
            conn.close()
        self.sock.close()


class _HangingListTools(MCPServer):
    """Answers the MCP handshake, then never answers tools/list."""

    async def list_tools(self, *args, **kwargs):
        await asyncio.Event().wait()


class _McpHttpServer:
    """A real MCP server over streamable HTTP, served at /mcp/<name>."""

    def __init__(self, server: MCPServer, name: str):
        app = server.streamable_http_app(streamable_http_path=f"/mcp/{name}")
        self.sock = _listening_socket()
        self.port = self.sock.getsockname()[1]
        self.server = uvicorn.Server(uvicorn.Config(app, log_level="warning", lifespan="on"))
        self.thread = threading.Thread(target=self.server.run, kwargs={"sockets": [self.sock]}, daemon=True)
        self.thread.start()
        deadline = time.monotonic() + 10
        while not self.server.started:
            if time.monotonic() > deadline:
                raise RuntimeError("local MCP server did not start")
            time.sleep(0.05)

    def close(self):
        self.server.should_exit = True
        self.thread.join(5)


def _slow_server() -> MCPServer:
    server = MCPServer("slow")

    @server.tool()
    async def slow(seconds: float) -> str:
        """Sleep, then answer."""
        await asyncio.sleep(seconds)
        return f"slept {seconds}"

    return server


@pytest.fixture
def backend(monkeypatch, tmp_path):
    """Point the agent at one local MCP server named "probe-mcp" with BOUND s."""
    started: list = []

    def use(port: int):
        monkeypatch.setattr(config, "GATEWAY_URL", f"http://127.0.0.1:{port}")

    monkeypatch.setattr(config, "MCP_SERVER_NAMES_RAW", "probe-mcp")
    monkeypatch.setattr(config, "MCP_CONNECT_TIMEOUT_SECONDS", BOUND)
    monkeypatch.setattr(agent_mod, "_pools", {})
    sa = tmp_path / "token"
    sa.write_text("sa-token")
    monkeypatch.setenv("WORKLOAD_TOKEN_PATH", str(sa))
    yield use, started
    agent_mod.shutdown_mcp()
    for srv in started:
        srv.close()


def _assert_no_connect_attempt_left_running():
    """A timed-out attempt must actually end (its client stopped), not linger
    blocked in the handshake until the httpx read timeout."""
    deadline = time.monotonic() + 5
    while any(t.name == "mcp-connect" for t in threading.enumerate()):
        assert time.monotonic() < deadline, "a timed-out MCP connect attempt is still running"
        time.sleep(0.05)


def _timed_readiness():
    t0 = time.monotonic()
    ready, reasons = agent_mod.mcp_readiness()
    return ready, reasons, time.monotonic() - t0


def test_ready_is_bounded_on_a_backend_that_never_answers_then_recovers(backend):
    use, started = backend
    hole = _BlackHole()
    started.append(hole)
    use(hole.port)

    # Two probes in a row: each is bounded, so the readiness lock is released.
    for _ in range(2):
        ready, reasons, elapsed = _timed_readiness()
        assert ready is False
        assert "no answer within" in reasons["probe-mcp"]
        assert elapsed < LIMIT, f"/ready took {elapsed:.1f}s on a silent backend"
    assert hole.conns, "the client did reach the silent backend"
    assert not agent_mod._readiness_lock.locked()
    _assert_no_connect_attempt_left_running()

    # The backend comes up: the next probe connects and reports ready.
    real = _McpHttpServer(_slow_server(), "probe-mcp")
    started.append(real)
    use(real.port)
    ready, reasons, _ = _timed_readiness()
    assert ready is True and reasons == {}
    pool = next(iter(agent_mod._pools.values()))
    assert [t.tool_name for t in pool.tools] == ["slow"]
    assert len(pool.clients) == 1, "the timed-out attempts left no client in the pool"


def test_ready_is_bounded_when_tools_list_never_answers(backend):
    use, started = backend
    srv = _McpHttpServer(_HangingListTools("hang"), "probe-mcp")
    started.append(srv)
    use(srv.port)

    ready, reasons, elapsed = _timed_readiness()
    assert ready is False
    assert "no answer within" in reasons["probe-mcp"]
    assert elapsed < LIMIT, f"/ready took {elapsed:.1f}s on a hanging tools/list"
    _assert_no_connect_attempt_left_running()


def test_a_tool_call_longer_than_the_connect_bound_is_not_cut(backend):
    use, started = backend
    srv = _McpHttpServer(_slow_server(), "probe-mcp")
    started.append(srv)
    use(srv.port)

    ready, _, _ = _timed_readiness()
    assert ready is True
    pool = next(iter(agent_mod._pools.values()))
    client = pool.clients[0]

    seconds = BOUND + 2.0
    t0 = time.monotonic()
    result = client.call_tool_sync("call-1", "slow", {"seconds": seconds})
    elapsed = time.monotonic() - t0
    assert result["status"] == "success", result
    assert f"slept {seconds}" in result["content"][0]["text"]
    assert elapsed >= seconds


@pytest.mark.parametrize(
    "raw, expected",
    [("0", 1), ("-5", 1), ("abc", 10), ("", 10), ("2.5", 10), (" 7 ", 7), ("3", 3), (None, 10)],
)
def test_connect_timeout_env_parsing(monkeypatch, raw, expected):
    import importlib

    import app.config as cfg

    if raw is None:
        monkeypatch.delenv("MCP_CONNECT_TIMEOUT_SECONDS", raising=False)
    else:
        monkeypatch.setenv("MCP_CONNECT_TIMEOUT_SECONDS", raw)
    try:
        assert importlib.reload(cfg).Config().MCP_CONNECT_TIMEOUT_SECONDS == expected
    finally:
        monkeypatch.undo()
        importlib.reload(cfg)  # back to the process environment for later tests
