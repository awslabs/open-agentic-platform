"""Hub: identity rows that need no Keycloak user token, same requests and expected codes as
tests/live/test_identity.py (I1, U2, W1 to W4). env KC (kubeconfig), PORT (gateway tunnel). Tokens never printed."""
import os, json, base64, subprocess, httpx
KC, PORT = os.environ["KC"], os.environ["PORT"]
def tok(ns, sa, aud="agentgateway"):
    return subprocess.run(["kubectl", "--kubeconfig", KC, "-n", ns, "create", "token", sa, "--audience", aud, "--duration", "10m"],
                          capture_output=True, text=True, stdin=subprocess.DEVNULL, check=True).stdout.strip()
def claims(t):
    p = t.split(".")[1]; p += "=" * (-len(p) % 4); return json.loads(base64.urlsafe_b64decode(p))
AGENT, NS, MCP = "oap-assistant-a", "default", "mcp-time"
T = {"agent": tok(NS, AGENT), "other": tok(NS, "default"), "wrong-aud": tok(NS, AGENT, "not-the-gateway"), "none": None}
INIT = {"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": {"name": "live-tests", "version": "1"}}}
SAY = {"message": "Say hi."}
rule = json.loads(subprocess.run(["kubectl", "--kubeconfig", KC, "-n", "agentgateway-system", "get", "agentgatewaypolicy", "jwt-auth-policy", "-o", "json"],
    capture_output=True, text=True, stdin=subprocess.DEVNULL, check=True).stdout)["spec"]["traffic"]["authorization"]["policy"]["matchExpressions"][0]
iss = claims(T["agent"])["iss"]
print("I1 workload branch pins issuer:", "PASS" if f'jwt.iss == "{iss}"' in rule else "FAIL")
print("I2 human branch excludes SA subjects:", "PASS" if '&& !(has(jwt.sub) && jwt.sub.startsWith("system:serviceaccount:"))' in rule else "FAIL")
rows = [("U2", "none", f"/{AGENT}/chat", SAY, 401), ("W1", "agent", f"/mcp/{MCP}", INIT, 200), ("W2", "other", f"/mcp/{MCP}", INIT, 403),
        ("W3", "other", f"/{AGENT}/chat", SAY, 200), ("W4", "wrong-aud", f"/{AGENT}/chat", SAY, 401)]
for rid, caller, path, body, exp in rows:
    h = {"Content-Type": "application/json", "Accept": "application/json, text/event-stream"}
    if T[caller]: h["Authorization"] = "Bearer " + T[caller]
    r = httpx.post(f"http://127.0.0.1:{PORT}{path}", headers=h, json=body, timeout=120)
    print(f"{rid} {caller} POST {path} expected {exp} got {r.status_code}:", "PASS" if r.status_code == exp else "FAIL")
