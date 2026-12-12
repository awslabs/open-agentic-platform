"""R19: added latency of the guard. Alternates a gateway call (/llm/standard/v1, guard on) and a
direct Bifrost call (no guard) with the same clean prompt. Token from env T."""
import os, time, json, statistics, urllib.request
N = int(os.environ.get("N", "50"))
body = json.dumps({"model": "claude-sonnet", "max_tokens": 16,
    "messages": [{"role": "user", "content": "Reply with the single word: ok"}]}).encode()
def call(url, headers):
    r = urllib.request.Request(url, data=body, headers={"Content-Type": "application/json", **headers})
    t = time.perf_counter()
    try:
        with urllib.request.urlopen(r, timeout=60) as x:
            x.read(); code = x.status
    except urllib.error.HTTPError as e:
        code = e.code
    return code, time.perf_counter() - t
G = ("http://127.0.0.1:18080/llm/standard/v1/chat/completions",
     {"Host": "agentgateway-proxy.agentgateway-system.svc.cluster.local", "Authorization": "Bearer " + os.environ["T"]})
D = ("http://127.0.0.1:18081/v1/chat/completions", {})
res = {"gateway": [], "direct": []}
for i in range(N):
    order = [("gateway", G), ("direct", D)] if i % 2 == 0 else [("direct", D), ("gateway", G)]
    for name, (u, h) in order:
        res[name].append(call(u, h))
def q(v, p):
    v = sorted(v); k = (len(v) - 1) * p; f = int(k); c = min(f + 1, len(v) - 1)
    return v[f] + (v[c] - v[f]) * (k - f)
out = {}
for n, rows in res.items():
    ok = [t for c, t in rows if c == 200]
    out[n] = {"calls": len(rows), "ok": len(ok), "codes": sorted({c for c, _ in rows}),
              "p50_s": round(q(ok, .5), 3), "p90_s": round(q(ok, .9), 3), "p99_s": round(q(ok, .99), 3),
              "mean_s": round(statistics.mean(ok), 3), "min_s": round(min(ok), 3), "max_s": round(max(ok), 3)}
out["added_p50_s"] = round(out["gateway"]["p50_s"] - out["direct"]["p50_s"], 3)
out["added_p99_s"] = round(out["gateway"]["p99_s"] - out["direct"]["p99_s"], 3)
out["added_mean_s"] = round(out["gateway"]["mean_s"] - out["direct"]["mean_s"], 3)
print(json.dumps(out, indent=1))
json.dump(res, open(os.path.join(os.path.dirname(__file__), "r19-raw.json"), "w"))
