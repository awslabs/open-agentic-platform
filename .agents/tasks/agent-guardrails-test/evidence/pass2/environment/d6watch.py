"""Watch the live llm-standard-guard and the Argo app until the scope equals WANT (JSON list)
and the app is Synced at a revision starting with REV, then keep watching HOLD seconds more.
Prints a line every 5 s: time, Argo sync/health/phase/revision, identifier suffix, version, failureMode, scope."""
import json, os, subprocess, sys, time
want = json.loads(os.environ["WANT"]); rev = os.environ["REV"]; hold = float(os.environ.get("HOLD", "30"))
deadline = time.time() + float(os.environ.get("MAX", "600")); done_at = None
def kj(kc, ctx, *a):
    r = subprocess.run(["kubectl", "--kubeconfig", os.path.expanduser(kc), "--context", ctx, *a, "-o", "json"],
                       capture_output=True, text=True, stdin=subprocess.DEVNULL)
    return json.loads(r.stdout) if r.returncode == 0 else {}
while time.time() < deadline:
    app = kj("~/.kube/hub-guardrails.kc", "hub", "-n", "argocd", "get", "application", "agent-gateway-oap-dev")
    st = app.get("status", {}); op = st.get("operationState", {})
    pol = kj("~/.kube/oap-dev-guardrails.kc", "oap-dev", "-n", "agentgateway-system", "get", "agentgatewaypolicy", "llm-standard-guard")
    g = pol["spec"]["backend"]["ai"]["promptGuard"]["request"][0]; bg = g["bedrockGuardrails"]
    r = (st.get("sync", {}).get("revisions") or [""])[0][:8]
    line = (f"{time.strftime('%H:%M:%SZ', time.gmtime())} argo={st.get('sync', {}).get('status')}/{st.get('health', {}).get('status')}/"
            f"{op.get('phase')} rev={r} id=…{bg['identifier'][-12:]} version={bg['version']} failureMode={bg.get('failureMode')} scope={g.get('scope')}")
    print(line, flush=True)
    if done_at is None and g.get("scope") == want and r.startswith(rev) and st.get("sync", {}).get("status") == "Synced":
        done_at = time.time(); print("converged", flush=True)
    if done_at and time.time() - done_at >= hold:
        sys.exit(0)
    time.sleep(5)
print("timeout", flush=True); sys.exit(1)
