"""CloudWatch AWS/Bedrock/Guardrails, Operation=ApplyGuardrail. args: start_iso end_iso period_s.
Prints totals, peak per-period, and per-second peak estimate. Also per guardrail ARN (masked) totals."""
import sys, json, subprocess, re
start, end, period = sys.argv[1], sys.argv[2], int(sys.argv[3])
def stat(metric, dims, s="Sum"):
    out = subprocess.run(["aws", "cloudwatch", "get-metric-statistics", "--region", "us-west-2", "--namespace", "AWS/Bedrock/Guardrails",
        "--metric-name", metric, "--start-time", start, "--end-time", end, "--period", str(period), "--statistics", s,
        "--dimensions", *dims, "--output", "json"], capture_output=True, text=True, stdin=subprocess.DEVNULL)
    if out.returncode: return {"error": out.stderr.strip()[:200]}
    pts = json.loads(out.stdout)["Datapoints"]
    return sorted(pts, key=lambda p: p["Timestamp"])
op = ["Name=Operation,Value=ApplyGuardrail"]
for m in ("Invocations", "TextUnitCount", "InvocationsIntervened", "InvocationThrottles", "InvocationClientErrors", "InvocationServerErrors"):
    pts = stat(m, op)
    if isinstance(pts, dict): print(m, pts); continue
    tot = sum(p["Sum"] for p in pts); peak = max((p["Sum"] for p in pts), default=0)
    print(f"{m}: total={tot:g} datapoints={len(pts)} peak_per_{period}s={peak:g} peak_per_s~{peak/period:.3f}")
for s in ("Average", "Maximum"):
    pts = stat("InvocationLatency", op, s)
    if not isinstance(pts, dict) and pts:
        print(f"InvocationLatency {s}: " + ", ".join(f"{p['Timestamp'][11:16]}={p[s]:.0f}ms" for p in pts[-6:]))
pts = stat("InvocationLatency", op, "Average")
