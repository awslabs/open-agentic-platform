"""CloudTrail lookup for Bedrock guardrail events. args: event_name start_iso [max].
Prints time, event, role (from the assumed-role ARN), guardrail id suffix, error code. Account masked."""
import sys, json, subprocess, re
name, start = sys.argv[1], sys.argv[2]; mx = int(sys.argv[3]) if len(sys.argv) > 3 else 50
out = subprocess.run(["aws", "cloudtrail", "lookup-events", "--region", "us-west-2", "--start-time", start,
    "--lookup-attributes", f"AttributeKey=EventName,AttributeValue={name}", "--max-results", str(mx), "--output", "json"],
    capture_output=True, text=True, stdin=subprocess.DEVNULL)
if out.returncode: print("error", out.stderr[:300]); sys.exit(1)
ev = json.loads(out.stdout)["Events"]
by = {}
for e in ev:
    c = json.loads(e["CloudTrailEvent"])
    arn = c.get("userIdentity", {}).get("arn", "")
    role = re.sub(r".*assumed-role/([^/]+)/.*", r"\1", arn) if "assumed-role" in arn else arn
    rp = c.get("requestParameters") or {}
    gid = str(rp.get("guardrailIdentifier") or (c.get("responseElements") or {}).get("guardrailId") or rp.get("name") or "")[-14:]
    line = f"{e['EventTime'] if isinstance(e['EventTime'], str) else e['EventTime']} {name} role={role} guardrail=…{gid} source={c.get('eventSource')} type={c.get('eventCategory')}/{c.get('managementEvent')} error={c.get('errorCode')}"
    print(re.sub(r"\d{8}(\d{4})", r"****\1", line))
    by[(role, c.get("errorCode"))] = by.get((role, c.get("errorCode")), 0) + 1
print("summary", {f"{k[0]} error={k[1]}": v for k, v in by.items()}, "events", len(ev))
