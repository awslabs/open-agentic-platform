"""crossplane-agentcore XRDs carry the networkMode values the AgentCore API accepts.

AgentCore Control API: BrowserNetworkConfiguration accepts PUBLIC | VPC, and
CodeInterpreterNetworkConfiguration accepts PUBLIC | SANDBOX | VPC. The XRDs expose no
vpcConfig, so VPC is not offered on either.
"""
from __future__ import annotations
from tests._guardrails_helm import needs_helm, of_kind, render
pytestmark = needs_helm


def _network_mode(kind: str) -> dict:
    docs = render("crossplane-agentcore", "--set", "global.eksClusterName=c1")
    xrd = next(d for d in of_kind(docs, "CompositeResourceDefinition")
               if d["spec"]["claimNames"]["kind"] == kind)
    schema = xrd["spec"]["versions"][0]["schema"]["openAPIV3Schema"]
    return schema["properties"]["spec"]["properties"]["parameters"]["properties"]["networkMode"]


def test_browser_network_mode_has_no_sandbox():
    mode = _network_mode("AgentCoreBrowser")
    assert mode["enum"] == ["PUBLIC"]
    assert mode["default"] == "PUBLIC"


def test_code_interpreter_network_mode_keeps_sandbox():
    assert _network_mode("AgentCoreCodeInterpreter")["enum"] == ["PUBLIC", "SANDBOX"]
