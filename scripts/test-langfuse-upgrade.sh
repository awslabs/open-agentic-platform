#!/usr/bin/env bash
# langfuse chart: upgrading from main's MinIO-era chart cannot leave static S3
# keys where the new pods read them.
# PASS/FAIL per case; exit code = number of failed cases.
#
# WHY THIS EXISTS. main's chart wrote LANGFUSE_S3_EVENT_UPLOAD_ACCESS_KEY_ID,
# LANGFUSE_S3_EVENT_UPLOAD_SECRET_ACCESS_KEY and MINIO_ROOT_PASSWORD into the
# Secret langfuse-secrets through stringData. Under ServerSideApply, keys dropped
# from stringData are not reliably removed from the live data, so after an
# upgrade the live Secret may still hold all three. The web and worker pods read
# their Secret with envFrom, and a static key wins over Pod Identity in the AWS
# SDK's credential chain: every S3 call would then fail.
#
# So the worst-case live state after the upgrade is main's Secret plus the new
# render's keys. This test builds exactly that state and checks that no pod or
# Job in the new render reads any of the three keys from it, by envFrom or by
# secretKeyRef, and that none of them still names a Secret only the base wrote
# (langfuse-secrets): that resolves on an upgraded hub and fails on a fresh one.
# It does not depend on how Argo CD merges: it assumes nothing was removed.
#
# Fully offline: `git archive` of the base revision and `helm template`.
#
# usage: scripts/test-langfuse-upgrade.sh
#        BASE_REF=<rev> scripts/test-langfuse-upgrade.sh   # default: origin/main
# Requires: git, helm, python3 (PyYAML).
set -uo pipefail

for t in git helm python3; do
  command -v "$t" >/dev/null || { printf 'missing: %s\n' "$t" >&2; exit 127; }
done

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
REL=gitops/addons/charts/langfuse
BASE_REF="${BASE_REF:-origin/main}"
if ! git -C "$ROOT" rev-parse --verify -q "$BASE_REF^{commit}" >/dev/null; then
  printf 'base revision %s not found; fetch it or set BASE_REF\n' "$BASE_REF" >&2; exit 127
fi

WORK=$(mktemp -d)
trap 'rm -rf -- "$WORK"' EXIT
git -C "$ROOT" archive "$BASE_REF" "$REL" | tar -x -C "$WORK" \
  || { printf 'cannot extract %s from %s\n' "$REL" "$BASE_REF" >&2; exit 127; }

# Values both revisions accept; extra keys are ignored by whichever chart does
# not use them.
VALS=(--namespace lf-ns
  --set ingress.host=lf.example.com
  --set keycloak.issuerUrl=https://kc.example.com/realms/x
  --set global.awsRegion=eu-west-1 --set global.resourcePrefix=peeks
  --set clusterName=peeks-hub --set-string global.accountId=012345678901)

helm template langfuse "$WORK/$REL" "${VALS[@]}" >"$WORK/old.yaml" 2>"$WORK/old.err" \
  || { printf 'base chart does not render: %s\n' "$(tail -1 "$WORK/old.err")" >&2; exit 127; }
helm template langfuse "$ROOT/$REL" "${VALS[@]}" >"$WORK/new.yaml" 2>"$WORK/new.err" \
  || { printf 'chart does not render: %s\n' "$(tail -1 "$WORK/new.err")" >&2; exit 1; }

CHECK_PY='
import sys, yaml
STATIC = {"LANGFUSE_S3_EVENT_UPLOAD_ACCESS_KEY_ID",
          "LANGFUSE_S3_EVENT_UPLOAD_SECRET_ACCESS_KEY", "MINIO_ROOT_PASSWORD"}
def load(p): return [d for d in yaml.safe_load_all(open(p)) if d]
def secrets(docs):
    out = {}
    for d in docs:
        if d.get("kind") == "Secret":
            out[d["metadata"]["name"]] = set((d.get("data") or {}) | (d.get("stringData") or {}))
    return out
old, new = load(sys.argv[1]), load(sys.argv[2])
old_s, new_s = secrets(old), secrets(new)
res = []
def check(n, ok, msg=""): res.append(("PASS" if ok else "FAIL", n, msg))

check("base revision really carries the static keys (test is meaningful)",
      any(STATIC <= keys for keys in old_s.values()), repr({k: sorted(v & STATIC) for k, v in old_s.items()}))

# Worst-case live state: every key the base wrote survives, new keys are added.
live = {k: set(v) for k, v in old_s.items()}
for k, v in new_s.items(): live.setdefault(k, set()).update(v)

check("new render writes none of the static keys",
      not any(v & STATIC for v in new_s.values()), repr({k: sorted(v & STATIC) for k, v in new_s.items()}))

def pod_specs(docs):
    for d in docs:
        k = d.get("kind")
        if k in ("Deployment", "StatefulSet", "DaemonSet", "Job"):
            yield "%s/%s" % (k, d["metadata"]["name"]), d["spec"]["template"]["spec"]
        elif k == "CronJob":
            yield "%s/%s" % (k, d["metadata"]["name"]), d["spec"]["jobTemplate"]["spec"]["template"]["spec"]

# Secrets the new render owns: written directly, or as an ExternalSecret target.
owned = set(new_s)
for d in new:
    if d.get("kind") == "ExternalSecret":
        owned.add(((d.get("spec") or {}).get("target") or {}).get("name") or d["metadata"]["name"])
# A reference to a Secret only the base wrote still resolves on an upgraded hub
# (the old Secret survives), so it passes there and fails on a fresh install.
def owned_check(name, c, how, ref):
    if ref in old_s and ref not in owned:
        check("%s/%s %s %s must be a Secret the new render still writes" % (name, c["name"], how, ref),
              False, "%s exists only in the base render" % ref)

seen = 0
for name, spec in pod_specs(new):
    for c in (spec.get("initContainers") or []) + (spec.get("containers") or []):
        for ef in c.get("envFrom") or []:
            ref = (ef.get("secretRef") or {}).get("name")
            if ref:
                owned_check(name, c, "envFrom", ref)
                seen += 1
                leaked = sorted(live.get(ref, set()) & STATIC)
                check("%s/%s envFrom %s carries no static key after upgrade" % (name, c["name"], ref),
                      not leaked, "live %s may still hold %s" % (ref, leaked))
        for e in c.get("env") or []:
            ref = ((e.get("valueFrom") or {}).get("secretKeyRef") or {})
            if ref.get("name"):
                owned_check(name, c, "secretKeyRef", ref["name"])
            if ref.get("key") in STATIC:
                check("%s/%s does not read %s" % (name, c["name"], ref["key"]), False, repr(ref))
check("found Secret consumers to check", seen > 0, "no envFrom secretRef in the new render")
for st, n, msg in res: print("\t".join([st, n, msg]))
'

LINES=$(python3 -c "$CHECK_PY" "$WORK/old.yaml" "$WORK/new.yaml" 2>&1) \
  || { printf 'checker crashed: %s\n' "$LINES" >&2; exit 1; }
FAILED=0
while IFS=$'\t' read -r st n msg; do
  if [ "$st" = PASS ]; then printf '  PASS  %s\n' "$n"
  else printf '  FAIL  %s\n        %s\n' "$n" "$msg"; FAILED=$(( FAILED + 1 )); fi
done <<<"$LINES"
printf '\n%s failed case(s)\n' "$FAILED"
exit "$FAILED"
