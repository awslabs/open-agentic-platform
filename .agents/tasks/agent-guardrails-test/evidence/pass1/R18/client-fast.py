import json, os, sys, time, urllib.request, urllib.error
GW = os.environ["LLM_GATEWAY_URL"] + "/chat/completions"
BIF = "http://bifrost.bifrost.svc.cluster.local:8080"
body = json.dumps({"model": "claude-sonnet", "max_tokens": 10,
                   "messages": [{"role": "user", "content": "Reply with the single word: ok"}]}).encode()
def call(url, data=None, auth=True, timeout=8):
    h = {"Content-Type": "application/json"}
    if auth:
        h["Authorization"] = "Bearer " + open(os.environ["WORKLOAD_TOKEN_PATH"]).read().strip()
    t0 = time.time()
    try:
        r = urllib.request.urlopen(urllib.request.Request(url, data=data, headers=h), timeout=timeout)
        return r.status, round(time.time() - t0, 2), r.read(120).decode("utf8", "replace")
    except urllib.error.HTTPError as e:
        return e.code, round(time.time() - t0, 2), e.read(120).decode("utf8", "replace")
    except Exception as e:
        return type(e).__name__, round(time.time() - t0, 2), str(e)[:100]
n = int(sys.argv[1]); direct_at = set(int(x) for x in sys.argv[2].split(","))
for i in range(n):
    ts = time.strftime("%H:%M:%S", time.gmtime())
    s, d, b = call(GW, body)
    print(f"{ts} gw   #{i:03d} status={s} {d}s {b[:70]!r}", flush=True)
    if i in direct_at:
        s, d, b = call(BIF + "/v1/models", auth=False)
        print(f"{ts} bifrost-direct GET /v1/models status={s} {d}s", flush=True)
        s, d, b = call(BIF + "/v1/chat/completions", body, auth=False)
        print(f"{ts} bifrost-direct POST chat status={s} {d}s {b[:70]!r}", flush=True)
    time.sleep(0.5)
