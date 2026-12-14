"""Capped burst: sequential calls for DURATION seconds, at least MINGAP s between starts. env T, PORT, NAME.
Stops at the first 429, 503 or a body mentioning throttling. Prints each call and a summary (JSON)."""
import os, json, time, urllib.request, statistics
port, name = os.environ["PORT"], os.environ["NAME"]
dur, gap = float(os.environ.get("DURATION", "30")), float(os.environ.get("MINGAP", "1.0"))
start_at = float(os.environ.get("START_AT", "0"))
body = json.dumps({"model": "claude-sonnet", "max_tokens": 8, "messages": [{"role": "user", "content": "Reply with the single word: ok"}]}).encode()
while time.time() < start_at: time.sleep(0.05)
t0 = time.time(); rows = []; stopped = None
while time.time() - t0 < dur:
    s = time.time()
    r = urllib.request.Request(f"http://127.0.0.1:{port}/llm/standard/v1/chat/completions", data=body,
        headers={"Content-Type": "application/json", "Host": "agentgateway-proxy.agentgateway-system.svc.cluster.local", "Authorization": "Bearer " + os.environ["T"]})
    try:
        with urllib.request.urlopen(r, timeout=30) as x: code, b = x.status, x.read()
    except urllib.error.HTTPError as e: code, b = e.code, e.read()
    except Exception as e: code, b = 0, str(e).encode()
    lat = time.time() - s; rows.append((code, lat))
    txt = b.decode(errors="replace").lower()
    print(f"{name} {time.strftime('%H:%M:%SZ', time.gmtime(s))} {code} {lat:.3f}", flush=True)
    if code in (429, 503) or "throttl" in txt:
        stopped = f"stopped on {code}: {txt[:100]}"; break
    time.sleep(max(0, gap - (time.time() - s)))
ok = sorted(l for c, l in rows if c == 200)
q = lambda p: ok[min(len(ok) - 1, int(round((len(ok) - 1) * p)))] if ok else None
print(json.dumps({"name": name, "start": time.strftime('%FT%TZ', time.gmtime(t0)), "end": time.strftime('%FT%TZ', time.gmtime()),
    "calls": len(rows), "ok": len(ok), "codes": {str(c): sum(1 for x, _ in rows if x == c) for c in {c for c, _ in rows}},
    "rate_per_s": round(len(rows) / (time.time() - t0), 3), "p50_s": q(.5) and round(q(.5), 3), "p99_s": q(.99) and round(q(.99), 3),
    "mean_s": ok and round(statistics.mean(ok), 3), "stopped": stopped}), flush=True)
