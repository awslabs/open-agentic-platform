"""R21: evaluate each panel of the Agent Guardrails dashboard through AMG /api/ds/query.
env GF_URL, GF_TOKEN_FILE. Prints one line per panel. The token is never printed."""
import json, os, time, urllib.request
URL = os.environ["GF_URL"]; TOK = open(os.environ["GF_TOKEN_FILE"]).read().strip()
def req(path, body=None):
    r = urllib.request.Request(URL + path, data=json.dumps(body).encode() if body else None,
        headers={"Authorization": "Bearer " + TOK, "Content-Type": "application/json"})
    with urllib.request.urlopen(r, timeout=60) as x: return json.load(x)
dash = req("/api/dashboards/uid/agent-guardrails")["dashboard"]
ds_list = req("/api/datasources")
prom = [d for d in ds_list if d["type"] == "prometheus"]
print("datasources (prometheus):", [(d["name"], d["uid"], d.get("isDefault")) for d in prom])
def panels(ps):
    for p in ps:
        yield p
        yield from panels(p.get("panels", []))
now = int(time.time() * 1000); frm = now - 3 * 3600 * 1000
variables = {v["name"]: v for v in dash.get("templating", {}).get("list", [])}
print("variables:", {k: (v.get("type"), v.get("query") if isinstance(v.get("query"), str) else v.get("query", {}).get("query") if isinstance(v.get("query"), dict) else None) for k, v in variables.items()})
def resolve_ds(dsref):
    uid = (dsref or {}).get("uid") if isinstance(dsref, dict) else dsref
    if not uid or str(uid).startswith("$"):
        return (prom[0]["uid"] if len(prom) == 1 else next((d["uid"] for d in prom if d.get("isDefault")), prom[0]["uid"]))
    return uid
def subst(expr):
    for name in variables:
        for form in ("${%s}" % name, "$%s" % name):
            expr = expr.replace(form, ".*")
    return expr.replace("$__rate_interval", "2m").replace("$__interval", "1m").replace("$__range", "3h")
n = 0
for p in panels(dash.get("panels", [])):
    if p.get("type") == "row":
        print(f"[row] {p.get('title')}"); continue
    n += 1
    results = []
    for t in p.get("targets", []):
        expr = t.get("expr")
        if not expr: continue
        e = subst(expr)
        body = {"from": str(frm), "to": str(now), "queries": [{"refId": t.get("refId", "A"), "expr": e,
                "datasource": {"type": "prometheus", "uid": resolve_ds(t.get("datasource") or p.get("datasource"))},
                "range": True, "instant": False, "intervalMs": 60000, "maxDataPoints": 200}]}
        try:
            out = req("/api/ds/query", body)
            fr = out["results"][t.get("refId", "A")].get("frames", [])
            pts = sum(len(f["data"]["values"][0]) if f.get("data", {}).get("values") else 0 for f in fr)
            labels = []
            for f in fr[:4]:
                fl = (f.get("schema", {}).get("fields") or [{}, {}])[-1].get("labels") or {}
                labels.append({k: v for k, v in fl.items() if k in ("cluster", "profile", "outcome", "agent", "action", "failure_mode", "namespace", "loop")})
            results.append((t.get("refId"), len(fr), pts, labels))
        except Exception as ex:
            results.append((t.get("refId"), "error", str(ex)[:120], []))
    print(f"panel {n}: {p.get('title')} | type {p.get('type')} | " + "; ".join(f"{r[0]}: series={r[1]} points={r[2]} sample={r[3]}" for r in results))
