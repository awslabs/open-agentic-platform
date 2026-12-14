"""Guarded call(s). env T token; arg1 URL path prefix (e.g. /llm/standard/v1); arg2 N; arg3 prompt. SLEEP between."""
import os, sys, json, time, urllib.request
path, n = sys.argv[1], int(sys.argv[2])
prompt = sys.argv[3] if len(sys.argv) > 3 else "Reply with the single word: ok"
port = os.environ.get("PORT", "18080"); sl = float(os.environ.get("SLEEP", "0"))
body = json.dumps({"model": "claude-sonnet", "max_tokens": 8, "messages": [{"role": "user", "content": prompt}]}).encode()
for i in range(n):
    r = urllib.request.Request(f"http://127.0.0.1:{port}{path}/chat/completions", data=body,
        headers={"Content-Type": "application/json", "Host": "agentgateway-proxy.agentgateway-system.svc.cluster.local",
                 "Authorization": "Bearer " + os.environ["T"]})
    t = time.perf_counter()
    try:
        with urllib.request.urlopen(r, timeout=60) as x: code, b = x.status, x.read()[:200]
    except urllib.error.HTTPError as e: code, b = e.code, e.read()[:200]
    except Exception as e: code, b = 0, str(e).encode()
    print(time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()), path, code, round(time.perf_counter() - t, 3),
          "ok" if code == 200 else b.decode(errors="replace").replace("\n", " ")[:80])
    sys.stdout.flush(); time.sleep(sl)
