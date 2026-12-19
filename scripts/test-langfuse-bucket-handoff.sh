#!/usr/bin/env bash
# langfuse chart: the upgrade from the directly managed ACK Bucket to the
# S3BucketApp instance hands one live object over without deleting the bucket.
# PASS/FAIL per case; exit code = number of failed cases.
#
# WHY THIS EXISTS. The previous chart revision rendered the Bucket itself; this
# one renders an S3BucketApp, and kro renders a Bucket with the SAME name in the
# SAME namespace (metadata.name = spec.name = the bucket name). On upgrade Argo CD
# wants to prune the old Bucket, and what a prune does depends only on the
# deletion-policy live on it: retain removes the CR with no AWS call, delete (or
# no annotation, which ACK reads as delete) makes ACK call DeleteBucket. Whether
# Argo CD's prune or kro's takeover comes first is not fixed, so the bucket is
# safe only if retain is live before the upgrade sync. gitops/DEPLOYMENT.md
# ("Upgrading from the directly managed Bucket to the S3BucketApp") prescribes
# that as step 1: set s3.retainOnDelete: true on the previous revision first.
#
# For every values set this test renders both revisions and checks:
#   - the handoff really exists: the old Bucket and the new instance's
#     spec.name are the same name in the same namespace (else the test is moot);
#   - after step 1 the old Bucket renders retain, and the new instance renders
#     deletionPolicy retain with an adopting policy, so a prune of the old CR
#     costs no AWS call and the CR kro recreates adopts the bucket;
#   - without step 1, a values set that renders delete is reported UNSAFE by
#     the same predicate (so the predicate is not vacuous);
#   - on a prune-off hub, the objects still pending after the upgrade (from the
#     MinIO-era revision too: langfuse-minio, langfuse-secrets) are not hit by
#     step 3.3: every documented prune carries an exact --resource that matches
#     the old IAMRoleSelector and nothing else;
#   - the documented procedure is still in DEPLOYMENT.md.
# It does not run Argo CD, kro or ACK: the prune/takeover order, kro's
# server-side apply onto an existing object and the ResourceAdoption gate are
# checked on a cluster, not here.
#
# Fully offline: `git archive` of the previous revision and `helm template`.
#
# usage: scripts/test-langfuse-bucket-handoff.sh
#        HANDOFF_BASE_REF=<rev> scripts/test-langfuse-bucket-handoff.sh
# Default base: the newest ancestor of HEAD whose s3-blob-store.yaml renders a
# top-level `kind: Bucket` (the directly managed revision).
# Requires: git, helm, python3 (PyYAML).
set -uo pipefail

for t in git helm python3; do
  command -v "$t" >/dev/null || { printf 'missing: %s\n' "$t" >&2; exit 127; }
done

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
REL=gitops/addons/charts/langfuse
TPL=$REL/templates/s3-blob-store.yaml

BASE="${HANDOFF_BASE_REF:-}"
if [ -z "$BASE" ]; then
  # Walk the template's history back to the commit that dropped the direct
  # Bucket; its first parent is the last directly managed revision as a whole
  # (later commits there may have changed other chart files).
  removed=
  for c in $(git -C "$ROOT" rev-list HEAD -- "$TPL"); do
    if git -C "$ROOT" show "$c:$TPL" 2>/dev/null | grep -qx 'kind: Bucket'; then
      BASE=${removed:+$removed^}; BASE=${BASE:-$c}; break
    fi
    removed=$c
  done
fi
if [ -z "$BASE" ] || ! git -C "$ROOT" rev-parse --verify -q "$BASE^{commit}" >/dev/null; then
  printf 'no directly managed Bucket revision found (shallow clone?); set HANDOFF_BASE_REF\n' >&2; exit 127
fi
printf 'base revision: %s\n' "$(git -C "$ROOT" rev-parse --short "$BASE")"

WORK=$(mktemp -d)
trap 'rm -rf -- "$WORK"' EXIT
git -C "$ROOT" archive "$BASE" "$REL" | tar -x -C "$WORK" \
  || { printf 'cannot extract %s from %s\n' "$REL" "$BASE" >&2; exit 127; }

COMMON=(--namespace lf-ns
  --set ingress.host=lf.example.com
  --set keycloak.issuerUrl=https://kc.example.com/realms/x
  --set global.awsRegion=eu-west-1 --set global.resourcePrefix=peeks
  --set clusterName=peeks-hub --set-string global.accountId=012345678901)

FAILED=0
pass() { printf '  PASS  %s\n' "$1"; }
fail() { printf '  FAIL  %s\n' "$1"; printf '        %s\n' "$2"; FAILED=$(( FAILED + 1 )); }

render() { # <chart-dir> <out> [extra --set...]
  local dir=$1 out=$2; shift 2
  helm template langfuse "$dir" "${COMMON[@]}" "$@" >"$out" 2>"$out.err"
}

# Prints: OLDNS OLDNAME OLDPOLICY NEWNS NEWNAME NEWDEL NEWADOPT (or "-" each).
EXTRACT_PY='
import sys, yaml
def load(p): return [d for d in yaml.safe_load_all(open(p)) if d]
ob = [d for d in load(sys.argv[1]) if d.get("kind") == "Bucket"]
na = [d for d in load(sys.argv[2]) if d.get("kind") == "S3BucketApp"]
nb = [d for d in load(sys.argv[2]) if d.get("kind") == "Bucket"]
if len(ob) > 1 or len(na) > 1 or nb:
    print("ERR old_buckets=%d new_apps=%d new_direct_buckets=%d" % (len(ob), len(na), len(nb))); sys.exit(0)
o = ob[0] if ob else None
n = na[0] if na else None
ann = ((o or {}).get("metadata") or {}).get("annotations") or {}
print(" ".join([
  (o["metadata"].get("namespace") or "-") if o else "-",
  o["metadata"]["name"] if o else "-",
  # No annotation means ACK default, which is delete.
  ann.get("services.k8s.aws/deletion-policy", "<none>") if o else "-",
  (n["metadata"].get("namespace") or "-") if n else "-",
  str(n["spec"].get("name")) if n else "-",
  str(n["spec"].get("deletionPolicy", "<default>")) if n else "-",
  str(n["spec"].get("adoptionPolicy", "<default>")) if n else "-",
]))
'

# A handoff is safe when the old CR can be pruned with no AWS call (retain) and
# the CR kro renders keeps retain and adopts, so a recreate re-attaches the
# bucket instead of creating or deleting one.
safe() { # OLDPOLICY NEWDEL NEWADOPT
  [ "$1" = retain ] && [ "$2" = retain ] && [ "$3" != create-only ] && [ "$3" != "<default>" ]
}

# name | extra --set flags (bash words)
CASES=(
  "default|"
  "retainOnDelete=false|--set s3.retainOnDelete=false"
  "explicit s3.bucket|--set s3.bucket=lf-existing-blobs"
  "explicit s3.bucket with retainOnDelete=false|--set s3.bucket=lf-existing-blobs --set s3.retainOnDelete=false"
)

i=0
for entry in "${CASES[@]}"; do
  i=$(( i + 1 ))
  name=${entry%%|*}; read -r -a extra <<<"${entry#*|}"
  for phase in raw step1; do
    set_extra=("${extra[@]}")
    [ "$phase" = step1 ] && set_extra+=(--set s3.retainOnDelete=true)
    o="$WORK/old-$i-$phase.yaml"; n="$WORK/new-$i-$phase.yaml"
    if ! render "$WORK/$REL" "$o" "${set_extra[@]}"; then
      fail "[$name/$phase] previous revision renders" "$(tail -1 "$o.err")"; continue; fi
    if ! render "$ROOT/$REL" "$n" "${set_extra[@]}"; then
      fail "[$name/$phase] this revision renders" "$(tail -1 "$n.err")"; continue; fi
    read -r ons oname opol nns nname ndel nadopt <<<"$(python3 -c "$EXTRACT_PY" "$o" "$n")"
    if [ "$ons" = ERR ]; then fail "[$name/$phase] one Bucket before, one S3BucketApp and no Bucket after" "$oname $opol $nns"; continue; fi
    if [ "$oname" = - ] || [ "$nname" = - ]; then
      fail "[$name/$phase] both revisions render the managed bucket" "old=$oname new=$nname"; continue; fi
    if [ "$ons/$oname" = "$nns/$nname" ]; then
      pass "[$name/$phase] same Bucket name and namespace on both sides ($oname): a handoff, not a replacement"
    else
      fail "[$name/$phase] same Bucket name and namespace on both sides" "old=$ons/$oname new=$nns/$nname"
    fi
    if [ "$phase" = step1 ]; then
      if safe "$opol" "$ndel" "$nadopt"; then
        pass "[$name/step1] after step 1 the handoff is safe (old=$opol, new=$ndel/$nadopt)"
      else
        fail "[$name/step1] after step 1 the handoff is safe" "old deletion-policy=$opol, new deletionPolicy=$ndel adoptionPolicy=$nadopt: a prune of the old CR, or the CR kro recreates, could delete or lose the bucket"
      fi
    else
      # Without step 1 the predicate must tell the delete case apart, or the
      # step1 check above proves nothing.
      if [ "$opol" = retain ]; then want=safe; else want=unsafe; fi
      if safe "$opol" "$ndel" "$nadopt"; then got=safe; else got=unsafe; fi
      if [ "$got" = "$want" ]; then
        pass "[$name/raw] old policy $opol is judged $got"
      else
        fail "[$name/raw] old policy $opol is judged $want" "judged $got (new=$ndel/$nadopt)"
      fi
    fi
  done
done

# Step 1 folded into the upgrade commit: retainOnDelete: true set together with
# the chart bump. The new side then renders retain, but the prune acts on the
# policy still live on the OLD CR, which is delete. This must be unsafe, which is
# why DEPLOYMENT.md says to sync retain on the previous revision first.
read -r _ _ opol _ _ _ _ <<<"$(python3 -c "$EXTRACT_PY" "$WORK/old-2-raw.yaml" "$WORK/new-2-step1.yaml" 2>/dev/null)"
read -r _ _ _ _ _ ndel nadopt <<<"$(python3 -c "$EXTRACT_PY" "$WORK/old-2-raw.yaml" "$WORK/new-2-step1.yaml" 2>/dev/null)"
if [ "${opol:-}" = delete ] && [ "${ndel:-}" = retain ] && ! safe "$opol" "$ndel" "$nadopt"; then
  pass "retain set only in the upgrade commit is judged unsafe (old CR still delete at the prune)"
else
  fail "retain set only in the upgrade commit is judged unsafe" "old=${opol:-?} new=${ndel:-?}/${nadopt:-?}"
fi

# The delete case must exist, or nothing above exercised an unsafe handoff.
read -r _ _ p _ <<<"$(python3 -c "$EXTRACT_PY" "$WORK/old-2-raw.yaml" "$WORK/new-2-raw.yaml" 2>/dev/null)"
if [ "${p:-}" = delete ]; then
  pass "previous revision with retainOnDelete=false really renders delete (the unsafe case is exercised)"
else
  fail "previous revision with retainOnDelete=false really renders delete" "got ${p:-nothing}"
fi

# The procedure this test backs must stay documented.
DOC="$ROOT/gitops/DEPLOYMENT.md"
SEC=$(awk '/^#### Upgrading from the directly managed Bucket to the S3BucketApp/{f=1;next} /^#### /{f=0} f' "$DOC")

# STEP 3.3 PRUNES ONE OBJECT. On a prune-off hub nothing the chart stopped
# rendering has been deleted, so after step 3.1 everything the MinIO-era and the
# directly managed revisions rendered, and this one does not, waits for a prune.
# Build that set from the three renders and check that every documented
# `argocd app sync ... --prune` in the section is scoped with --resource, and
# that the scope matches the old IAMRoleSelector and no other pending object.
MINIO_BASE="${MINIO_BASE_REF:-}"
if [ -z "$MINIO_BASE" ]; then
  for c in $(git -C "$ROOT" rev-list "$BASE" -- "$REL/templates"); do
    if git -C "$ROOT" grep -q -e '^  name: langfuse-minio$' "$c" -- "$REL/templates" 2>/dev/null; then
      MINIO_BASE=$c; break; fi
  done
fi
if [ -z "$MINIO_BASE" ] || ! git -C "$ROOT" rev-parse --verify -q "$MINIO_BASE^{commit}" >/dev/null; then
  fail "MinIO-era revision found" "none in the history of $BASE; set MINIO_BASE_REF"
else
  printf 'MinIO-era revision: %s\n' "$(git -C "$ROOT" rev-parse --short "$MINIO_BASE")"
  mkdir -p "$WORK/minio"
  git -C "$ROOT" archive "$MINIO_BASE" "$REL" | tar -x -C "$WORK/minio"
  # Step 1 is in force from here on, so every render carries retainOnDelete.
  if ! render "$WORK/minio/$REL" "$WORK/minio.yaml" --set s3.retainOnDelete=true; then
    fail "MinIO-era revision renders" "$(tail -1 "$WORK/minio.yaml.err")"
  else
    printf '%s\n' "$SEC" >"$WORK/prune-section.md"
    # shellcheck disable=SC2016  # Python source, nothing to expand
    PRUNE_PY='
import sys, re, yaml, fnmatch
minio, old, new, sec, ns = sys.argv[1:6]
CLUSTER = {"IAMRoleSelector", "ClusterRole", "ClusterRoleBinding", "Namespace",
           "CustomResourceDefinition", "StorageClass", "PriorityClass"}
HOOK = ("helm.sh/hook", "argocd.argoproj.io/hook")
def keys(p):
    out = set()
    for d in yaml.safe_load_all(open(p)):
        if not d: continue
        ann = (d.get("metadata") or {}).get("annotations") or {}
        if any(h in ann for h in HOOK): continue   # hooks are not pruned
        g = d["apiVersion"].rpartition("/")[0]
        k = d["kind"]
        n = (d.get("metadata") or {}).get("namespace") or ("" if k in CLUSTER else ns)
        out.add((g, k, n, d["metadata"]["name"]))
    return out
pending = (keys(minio) | keys(old)) - keys(new)
def show(r): return "%s:%s:%s" % (r[0], r[1], (r[2] + "/" if r[2] else "") + r[3])
print("PENDING " + " ".join(sorted(show(r) for r in pending)))
text = open(sec).read().replace("\\\n", " ")
cmds = [l.strip() for l in text.splitlines() if re.search(r"argocd app sync\b.*--prune", l)]
print("CMDS %d" % len(cmds))
for c in cmds:
    rs = re.findall(r"--resource[ =](\S+)", c)
    if not rs: print("UNSCOPED " + c); continue
    for r in rs:
        r = r.replace("<langfuse-namespace>", ns)
        if "*" in r or r.startswith("!"): print("WILDCARD " + r); continue
        g, k, rest = (r.split(":", 2) + ["", ""])[:3]
        rn, _, rname = rest.rpartition("/")
        hit = [show(p) for p in pending if p[0] == g and p[1] == k and p[3] == rname and (not rn or p[2] == rn)]
        print("MATCH %s -> %s" % (r, ",".join(sorted(hit)) or "-"))
'
    out=$(python3 -c "$PRUNE_PY" "$WORK/minio.yaml" "$WORK/old-1-step1.yaml" "$WORK/new-1-step1.yaml" "$WORK/prune-section.md" lf-ns 2>&1)
    pend=$(sed -n 's/^PENDING //p' <<<"$out")
    sel=services.k8s.aws:IAMRoleSelector:lf-ns-langfuse-s3
    for want in "$sel" apps:StatefulSet:lf-ns/langfuse-minio :Secret:lf-ns/langfuse-secrets; do
      if grep -qwF -- "$want" <<<"${pend// /$'\n'}"; then pass "prune-off hub has pending after step 3.1: $want"
      else fail "prune-off hub has pending after step 3.1: $want" "pending set: ${pend:-<empty>}"; fi
    done
    if [ "$(sed -n 's/^CMDS //p' <<<"$out")" -ge 1 ] 2>/dev/null; then pass "DEPLOYMENT.md handoff section documents a prune command"
    else fail "DEPLOYMENT.md handoff section documents a prune command" "$out"; fi
    bad=$(grep -E '^(UNSCOPED|WILDCARD) ' <<<"$out")
    if [ -z "$bad" ]; then pass "every documented prune in the handoff section is scoped with an exact --resource"
    else fail "every documented prune in the handoff section is scoped with an exact --resource" "$bad"; fi
    matches=$(grep '^MATCH ' <<<"$out")
    if [ -n "$matches" ] && ! grep -qvE " -> $sel\$" <<<"$matches"; then
      pass "step 3.3 --resource prunes the old selector and no other pending object ($sel)"
    else
      fail "step 3.3 --resource prunes the old selector and no other pending object" "${matches:-no --resource found}"
    fi
  fi
fi
# Steps 2-5 are runtime ordering this test cannot run; it pins that the git
# prune override (not a hand annotation, which self-heal reverts), the selector
# prune and the tracking-id gate stay written down.
for needle in 's3.retainOnDelete: true' 'prune: false' '.spec.syncPolicy.automated.prune // false' 'does not carry the step 2 override' 'argocd app sync <langfuse-application> --prune' 'get s3bucketapps.kro.run langfuse-blob-store' 'argocd\.argoproj\.io/tracking-id' 'Restore automatic prune' 'select(.requiresPruning)' '--resource services.k8s.aws:IAMRoleSelector:<langfuse-namespace>-langfuse-s3' 'ResourceAdoption'; do
  if grep -qF -- "$needle" <<<"$SEC"; then pass "DEPLOYMENT.md handoff section names: $needle"
  else fail "DEPLOYMENT.md handoff section names: $needle" "missing from the section"; fi
done
# The appset-chart replaces the whole syncPolicy, so the documented override
# must be the _defaults.yaml one with only automated.prune flipped to false; a
# dropped default (selfHeal, retry, syncOptions) would silently change the
# Application for the duration of the handoff.
# shellcheck disable=SC2016  # Python source, nothing to expand
OVR_PY='
import sys, re, yaml
sec, defaults = sys.argv[1], sys.argv[2]
blocks = re.findall(r"```yaml\n(.*?)```", open(sec).read(), re.S)
ovr = [b for b in (yaml.safe_load(x) or {} for x in blocks)
       if isinstance(b, dict) and isinstance(b.get("langfuse"), dict) and "syncPolicy" in b["langfuse"]]
if len(ovr) != 1: print("found %d override blocks" % len(ovr)); sys.exit(1)
want = yaml.safe_load(open(defaults))["syncPolicy"]
want["automated"]["prune"] = False
got = ovr[0]["langfuse"]["syncPolicy"]
if got != want: print("override %r != defaults with prune=false %r" % (got, want)); sys.exit(1)
'
printf '%s\n' "$SEC" >"$WORK/handoff-section.md"
if msg=$(python3 -c "$OVR_PY" "$WORK/handoff-section.md" "$ROOT/gitops/addons/registry/_defaults.yaml" 2>&1); then
  pass "DEPLOYMENT.md prune override equals _defaults.yaml syncPolicy with prune: false"
else fail "DEPLOYMENT.md prune override equals _defaults.yaml syncPolicy with prune: false" "$msg"; fi
# A hand `kubectl annotate` of the Bucket is reverted by self-heal: the section
# must not prescribe one as the prune guard.
if grep -qE 'kubectl .*annotate' <<<"$SEC"; then
  fail "DEPLOYMENT.md handoff section prescribes no hand annotate" "found a kubectl annotate command"
else pass "DEPLOYMENT.md handoff section prescribes no hand annotate"; fi

printf '\n%s failed case(s)\n' "$FAILED"
exit "$FAILED"
