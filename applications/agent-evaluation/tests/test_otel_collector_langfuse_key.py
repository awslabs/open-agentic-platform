"""otel-collector refuses to render the Langfuse exporter without a Secrets Manager key (#53)."""
from __future__ import annotations

import shutil
import subprocess
from pathlib import Path

import pytest
import yaml

ROOT = Path(__file__).resolve().parents[3]
CHART = ROOT / "gitops/addons/charts/otel-collector"
ENDPOINT = ["--set", "langfuse.endpoint=https://example.invalid/api/public/otel"]

pytestmark = pytest.mark.skipif(shutil.which("helm") is None, reason="helm not installed")


def _helm(*extra: str) -> subprocess.CompletedProcess:
    return subprocess.run(
        ["helm", "template", "otel", str(CHART), "-n", "otel", *extra],
        capture_output=True, text=True,
    )


def _docs(*extra: str) -> list[dict]:
    res = _helm(*extra)
    assert res.returncode == 0, res.stderr
    return [d for d in yaml.safe_load_all(res.stdout) if d]


@pytest.mark.parametrize("key", ["", "   ", "-hub/langfuse-otel"])
def test_exporter_without_usable_key_fails_loud(key):
    res = _helm(*ENDPOINT, "--set-string", f"langfuse.secretManagerKey={key}")
    assert res.returncode != 0
    assert "langfuse.secretManagerKey" in res.stderr
    assert "rejected with 401" in res.stderr


def test_exporter_with_key_renders_external_secret():
    docs = _docs(*ENDPOINT, "--set", "langfuse.secretManagerKey=demo-hub/langfuse-otel")
    es = next(d for d in docs if d["kind"] == "ExternalSecret" and d["metadata"]["name"] == "langfuse-otel-auth")
    assert {r["remoteRef"]["key"] for r in es["spec"]["data"]} == {"demo-hub/langfuse-otel"}


def test_chart_defaults_still_render():
    # Defaults have no endpoint, so no exporter: the empty default key must not fail.
    docs = _docs()
    assert not [d for d in docs if d["kind"] == "ExternalSecret" and d["metadata"]["name"] == "langfuse-otel-auth"]


def test_langfuse_disabled_does_not_need_a_key():
    _docs(*ENDPOINT, "--set", "langfuse.enabled=false")
