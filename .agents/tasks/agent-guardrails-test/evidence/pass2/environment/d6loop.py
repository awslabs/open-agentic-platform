"""Guarded call every GAP s on /llm/standard/v1 until the file STOP exists. env T, PORT. Prints each call; summary at the end."""
import json, os, time, urllib.request
port, gap, stop = os.environ["PORT"], float(os.environ.get("GAP", "3")), os.environ["STOP"]
body = json.dumps({"model": "claude-sonnet", "max_tokens": 8, "messages": [{"role": "user", "content": "Reply with the single word: ok"}]}).encode()
codes = {}
while not os.path.exists(stop):
    s = time.time()
    r = urllib.request.Request(f"http://127.0.0.1:{port}/llm/standard/v1/chat/completions", data=body,
        headers={"Content-Type": "application/json", "Host": "agentgateway-proxy.agentgateway-system.svc.cluster.local", "Authorization": "Bearer " + os.environ["T"]})
    try:
        with urllib.request.urlopen(r, timeout=30) as x: code = x.status; x.read()
    except urllib.error.HTTPError as e: code = e.code
    except Exception as e: code = 0
    codes[code] = codes.get(code, 0) + 1
    print(f"{time.strftime('%H:%M:%SZ', time.gmtime(s))} {code} {time.time() - s:.3f}", flush=True)
    time.sleep(max(0, gap - (time.time() - s)))
print("summary", json.dumps({str(k): v for k, v in codes.items()}), flush=True)
