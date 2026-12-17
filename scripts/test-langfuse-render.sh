#!/usr/bin/env bash
# langfuse chart: S3 blob-store rendering and its guards.
# PASS/FAIL per case; exit code = number of failed cases.
#
# WHY THIS EXISTS. Two defects in this chart were found only by rendering it, and
# neither was visible by reading the diff: a Go-template comment placed inside an
# already-open action (which made the whole chart unrenderable), and an IAM role
# name derived from the bucket name, so a valid 63-character bucket produced an
# 80-character role name that IAM rejects. Both would have reached a cluster.
#
# The guards matter as much as the happy path. langfuse.s3Bucket is supposed to
# FAIL the render on a name S3 would reject -- an earlier version only checked
# length, case and underscores, and silently admitted names with spaces, leading
# hyphens, dots and IP-address shapes. A guard that stops firing is worse than
# one that never existed, because the bucket is then created wrong (or not at
# all) and the failure surfaces as a CR that never reconciles.
#
# Fully offline: `helm template` only, no cluster and no AWS call.
#
# usage: scripts/test-langfuse-render.sh
# Requires: helm, python3 (PyYAML).
set -uo pipefail

for t in helm python3; do
  command -v "$t" >/dev/null || { printf 'missing: %s\n' "$t" >&2; exit 127; }
done

CHART="$(cd "$(dirname "$0")/.." && pwd)/gitops/addons/charts/langfuse"
[ -d "$CHART" ] || { printf 'chart not found: %s\n' "$CHART" >&2; exit 127; }

FAILED=0
pass() { printf '  PASS  %s\n' "$1"; }
fail() { printf '  FAIL  %s\n' "$1"; printf '        %s\n' "$2"; FAILED=$(( FAILED + 1 )); }

# Minimum values every render needs, independent of what each case probes.
base() {
  helm template langfuse "$CHART" \
    --set ingress.host=lf.example.com \
    --set keycloak.issuerUrl=https://kc.example.com/realms/x \
    --set-string global.accountId=012345678901 "$@" 2>&1
}

# --- renders that must SUCCEED, and what they must contain -------------------
#
# Patterns are matched with a here-string, never `printf | grep -q`: under
# pipefail, grep -q exits on the first match, printf then dies of SIGPIPE on a
# large render, and the pipeline reports 141 -- a found pattern read as missing.
# That made cases fail at random once the render grew.

ok() { # ok <name> <grep-pattern> <args...>
  local name="$1" pat="$2"; shift 2
  local out; out=$(base "$@")
  if [ $? -ne 0 ]; then fail "$name" "render failed: $(printf '%s' "$out" | tail -1)"; return; fi
  if grep -q -- "$pat" <<<"$out"; then pass "$name"
  else fail "$name" "pattern not found: $pat"; fi
}

absent() { # absent <name> <grep-pattern> <args...>
  local name="$1" pat="$2"; shift 2
  local out; out=$(base "$@")
  if [ $? -ne 0 ]; then fail "$name" "render failed: $(printf '%s' "$out" | tail -1)"; return; fi
  if grep -q -- "$pat" <<<"$out"; then fail "$name" "pattern should be absent: $pat"
  else pass "$name"; fi
}

printf 'rendering (must succeed)\n'

DERIVED="--set global.awsRegion=eu-west-1 --set global.resourcePrefix=peeks --set clusterName=peeks-hub"
# shellcheck disable=SC2086
ok  'ACK Bucket, not Crossplane'        'apiVersion: s3.services.k8s.aws/v1alpha1' $DERIVED
# shellcheck disable=SC2086
ok  'derived bucket name'               'name: peeks-hub-langfuse-012345678901-eu-west-1'          $DERIVED
# shellcheck disable=SC2086
ok  'ACK capitalisation blockPublicACLs' 'blockPublicACLs: true'                   $DERIVED
# shellcheck disable=SC2086
absent 'no Crossplane S3 kinds'         's3.aws.upbound.io'                        $DERIVED
# shellcheck disable=SC2086
absent 'no separate PublicAccessBlock'  'kind: BucketPublicAccessBlock'            $DERIVED
# shellcheck disable=SC2086
absent 'no langfuse-minio object left'  'name: langfuse-minio'                     $DERIVED

# LocationConstraint must be present everywhere EXCEPT us-east-1, where S3
# rejects an explicit constraint with InvalidLocationConstraint.
# shellcheck disable=SC2086
ok     'locationConstraint in eu-west-1' 'locationConstraint: eu-west-1'            $DERIVED
absent 'locationConstraint omitted in us-east-1' 'locationConstraint' \
  --set global.awsRegion=us-east-1 --set global.resourcePrefix=peeks --set clusterName=peeks-hub

# retainOnDelete drives the ACK deletion-policy annotation. The string form
# matters because the addon registry templates values as strings, and a non-empty
# string is truthy in Helm.
# shellcheck disable=SC2086
ok 'default retains'      'services.k8s.aws/deletion-policy: retain' $DERIVED
# shellcheck disable=SC2086
ok 'bool false deletes'   'services.k8s.aws/deletion-policy: delete' $DERIVED --set s3.retainOnDelete=false
# shellcheck disable=SC2086
ok 'string "false" deletes' 'services.k8s.aws/deletion-policy: delete' $DERIVED --set-string s3.retainOnDelete=false

# The role name must come from prefix+cluster, never from the bucket: an adopted
# bucket would otherwise yield a role with no resource prefix, and a 63-char
# bucket a role over IAM's 64-char limit.
ok 'role keeps the prefix with an adopted bucket' 'name: peeks-hub-langfuse-s3-role' \
  --set global.awsRegion=eu-west-1 --set global.resourcePrefix=peeks \
  --set clusterName=peeks-hub --set s3.bucket=my-adopted-bucket

# Prefix de-duplication must compare "<prefix>-", not the bare prefix, or
# prefix=peeks/cluster=peeksdemo-hub collides with prefix=peeksdemo/cluster=hub.
ok 'prefix already present is not repeated' 'name: peeks-hub-langfuse-012345678901-eu-west-1' $DERIVED
ok 'prefix-substring is NOT treated as present' 'name: peeks-peeksdemo-hub-langfuse-012345678901-eu-west-1' \
  --set global.awsRegion=eu-west-1 --set global.resourcePrefix=peeks --set clusterName=peeksdemo-hub

# An explicit s3.bucket may name a bucket that already exists. ACK adopts it, so
# the chart must never be able to delete it: retainOnDelete=false is overridden.
ok 'adopted bucket always retains' 'services.k8s.aws/deletion-policy: retain' \
  --set global.awsRegion=eu-west-1 --set global.resourcePrefix=peeks \
  --set clusterName=peeks-hub --set s3.bucket=my-adopted-bucket --set s3.retainOnDelete=false

# ACK places the bucket from the region annotation (steering: ack-and-crossplane §4).
# shellcheck disable=SC2086
ok 'Bucket carries the ACK region annotation' 'services.k8s.aws/region: eu-west-1' $DERIVED

# --- renders that must FAIL, with a named reason ------------------------------

printf 'guards (must fail the render)\n'

guard() { # guard <name> <expected-substring> <args...>
  local name="$1" want="$2"; shift 2
  local out; out=$(base "$@")
  if [ $? -eq 0 ]; then fail "$name" 'render SUCCEEDED; the guard did not fire'; return; fi
  if grep -q -- "$want" <<<"$out"; then pass "$name"
  else fail "$name" "failed, but not for the expected reason (wanted: $want)"; fi
}

P='--set global.resourcePrefix=peeks'
R='--set global.awsRegion=eu-west-1'
C='--set clusterName=peeks-hub'

# shellcheck disable=SC2086
guard 'space in the name'      'is not valid'                  $R $P --set-string clusterName='peeks hub'
# shellcheck disable=SC2086
guard 'leading hyphen'         'is not valid'                  $R $P $C --set s3.bucket=-nope
# shellcheck disable=SC2086
guard 'trailing hyphen'        'is not valid'                  $R $P $C --set s3.bucket=nope-
# shellcheck disable=SC2086
guard 'dots break vhost TLS'   'is not valid'                  $R $P $C --set s3.bucket=my.bucket.example
# shellcheck disable=SC2086
guard 'too short'              'is not valid'                  $R $P $C --set s3.bucket=ab
# shellcheck disable=SC2086
# An IP-shaped name is rejected by the character class (dots), not by a dedicated
# check -- the helper documents why it carries no separate IP guard.
# shellcheck disable=SC2086
guard 'IP-address shape'       'is not valid'                  $R $P $C --set s3.bucket=192.168.1.1
# shellcheck disable=SC2086
guard 'xn-- prefix'            'must not start with xn'        $R $P $C --set s3.bucket=xn--bucketabc
# shellcheck disable=SC2086
guard 'reserved -s3alias'      'reserves for access points'    $R $P $C --set s3.bucket=foo-s3alias
# shellcheck disable=SC2086
guard 'over 63 characters'     'is not valid'                  $R $P --set clusterName="$(printf 'c%.0s' $(seq 60))"
# shellcheck disable=SC2086
guard 'missing awsRegion'      'must be set'                   $P $C
# shellcheck disable=SC2086
guard 'missing clusterName'    'must be set'                   $R $P
# shellcheck disable=SC2086
guard 'missing resourcePrefix' 'must be set'                   $R $C

# --- the IAM policy must stay least-privilege --------------------------------

printf 'IAM policy\n'
POLICY_CHECK=$(base --set global.awsRegion=eu-west-1 --set global.resourcePrefix=peeks \
  --set clusterName=peeks-hub | python3 -c '
import sys, yaml, json
want = {"s3:ListBucket","s3:PutObject","s3:GetObject","s3:DeleteObject","s3:AbortMultipartUpload"}
got = set()
for d in yaml.safe_load_all(sys.stdin):
    if d and d.get("kind") == "Role" and d["metadata"]["name"].endswith("-langfuse-s3-role"):
        for p in d["spec"]["forProvider"]["inlinePolicy"]:
            for s in json.loads(p["policy"])["Statement"]:
                a = s["Action"]
                got |= set(a if isinstance(a, list) else [a])
if got == want:
    print("OK")
else:
    print("extra:", sorted(got - want), "missing:", sorted(want - got))
' 2>&1)
if [ "$POLICY_CHECK" = "OK" ]; then pass 'exactly the 5 actions langfuse 4.72.0 calls'
else fail 'exactly the 5 actions langfuse 4.72.0 calls' "$POLICY_CHECK"; fi

# --- wiring: the objects must point at each other -----------------------------
#
# The cases above pin names and guards. These pin what makes the feature work:
# the bucket Langfuse is told to use is the bucket that is created and the one
# the role grants, and each pod runs as the ServiceAccount its association binds.
# A non-default release namespace is used so a namespace left at `default`
# cannot pass by coincidence.

printf 'wiring\n'

WIRING_PY='
import sys, yaml, json
ns, cluster = sys.argv[1], sys.argv[2]
docs = [d for d in yaml.safe_load_all(sys.stdin) if d]
def kind(k): return [d for d in docs if d.get("kind") == k]
res = []
def check(name, ok, msg=""):
    res.append(("PASS" if ok else "FAIL", name, msg))

cms = [d for d in kind("ConfigMap") if d["metadata"]["name"] == "langfuse-config"]
buckets = [d for d in kind("Bucket") if d["apiVersion"].startswith("s3.services.k8s.aws/")]
roles = [d for d in kind("Role") if d["metadata"]["name"].endswith("-langfuse-s3-role")]
pias = [d for d in kind("PodIdentityAssociation") if d["metadata"]["name"].endswith("-s3")]
sas = {d["metadata"]["name"]: d for d in kind("ServiceAccount")}
deps = {d["metadata"]["name"]: d for d in kind("Deployment")}
if not (len(cms) == 1 and len(buckets) == 1 and len(roles) == 1):
    print("FAIL\tobjects present\tconfigmaps=%d buckets=%d roles=%d" % (len(cms), len(buckets), len(roles)))
    sys.exit(0)
cm, b, role = cms[0], buckets[0], roles[0]

name = b["spec"]["name"]
cmb = cm["data"].get("LANGFUSE_S3_EVENT_UPLOAD_BUCKET")
check("ConfigMap bucket == Bucket spec.name", cmb == name, "configmap=%r bucket=%r" % (cmb, name))
check("Bucket metadata.name == spec.name", b["metadata"]["name"] == name, b["metadata"]["name"])
check("Bucket metadata.namespace == release namespace",
      b["metadata"].get("namespace") == ns, repr(b["metadata"].get("namespace")))

pab = b["spec"].get("publicAccessBlock") or {}
flags = ["blockPublicACLs", "blockPublicPolicy", "ignorePublicACLs", "restrictPublicBuckets"]
check("all four publicAccessBlock flags true",
      all(pab.get(f) is True for f in flags), json.dumps(pab))

# Every Resource in the policy must be this bucket or its objects, and both
# must appear: ListBucket on the bucket, object actions on bucket/*.
want_b, want_o = "arn:aws:s3:::" + name, "arn:aws:s3:::" + name + "/*"
seen, bad = set(), []
for p in role["spec"]["forProvider"]["inlinePolicy"]:
    for s in json.loads(p["policy"])["Statement"]:
        r = s["Resource"]
        for x in (r if isinstance(r, list) else [r]):
            seen.add(x)
            a = s["Action"]; a = a if isinstance(a, list) else [a]
            exp = want_b if a == ["s3:ListBucket"] else want_o
            if x != exp: bad.append("%s on %s" % (a, x))
check("policy Resources are exactly this bucket and bucket/*",
      not bad and seen == {want_b, want_o}, "unexpected: %s, seen: %s" % (bad, sorted(seen)))

rname = role["metadata"]["name"]
for dep in ("langfuse", "langfuse-worker"):
    d = deps.get(dep)
    if d is None:
        check("%s: Deployment present" % dep, False, "missing"); continue
    sa = d["spec"]["template"]["spec"].get("serviceAccountName")
    m = [p for p in pias if p["spec"]["forProvider"].get("serviceAccount") == sa]
    check("%s: runs as a dedicated SA, not default" % dep, sa not in (None, "default"), repr(sa))
    check("%s: SA object exists in the release namespace" % dep,
          sa in sas and sas[sa]["metadata"].get("namespace") == ns, repr(sa))
    if len(m) != 1:
        check("%s: exactly one PIA binds its SA" % dep, False,
              "serviceAccountName=%r, PIA serviceAccounts=%r" % (sa, [p["spec"]["forProvider"].get("serviceAccount") for p in pias]))
        continue
    fp = m[0]["spec"]["forProvider"]
    check("%s: PIA namespace == release namespace" % dep, fp.get("namespace") == ns, repr(fp.get("namespace")))
    check("%s: PIA roleArnRef.name == Role name" % dep,
          (fp.get("roleArnRef") or {}).get("name") == rname, "%r vs %r" % (fp.get("roleArnRef"), rname))
    check("%s: PIA clusterName" % dep, fp.get("clusterName") == cluster, repr(fp.get("clusterName")))
for st, n, msg in res:
    print("\t".join([st, n, msg]))
'

wiring() { # wiring <label> <cluster> <args...>
  local label="$1" cluster="$2"; shift 2
  local out rc lines
  out=$(base --namespace lf-ns --set clusterName="$cluster" "$@"); rc=$?
  if [ $rc -ne 0 ]; then fail "$label: render" "$(printf '%s' "$out" | tail -1)"; return; fi
  lines=$(printf '%s' "$out" | python3 -c "$WIRING_PY" lf-ns "$cluster" 2>&1) \
    || { fail "$label: wiring check" "$lines"; return; }
  [ -n "$lines" ] || { fail "$label: wiring check" 'no result'; return; }
  while IFS=$'\t' read -r st n msg; do
    if [ "$st" = PASS ]; then pass "$label: $n"; else fail "$label: $n" "$msg"; fi
  done <<<"$lines"
}

wiring derived peeks-hub --set global.awsRegion=eu-west-1 --set global.resourcePrefix=peeks
wiring adopted peeks-hub --set global.awsRegion=us-east-1 --set global.resourcePrefix=peeks \
  --set s3.bucket=my-adopted-bucket

# The pods must roll when the DERIVED bucket changes. clusterName feeds nothing
# else in langfuse-config, so a checksum over the raw (empty) s3.bucket value
# would not move here.
cksum() {
  base --set global.awsRegion=eu-west-1 --set global.resourcePrefix=peeks --set clusterName="$1" \
    | python3 -c '
import sys, yaml
for d in yaml.safe_load_all(sys.stdin):
    if d and d.get("kind") == "Deployment" and d["metadata"]["name"] == "langfuse-worker":
        print(d["spec"]["template"]["metadata"]["annotations"]["checksum/config"])'
}
C1=$(cksum peeks-hub); C2=$(cksum peeks-hub2)
if [ -n "$C1" ] && [ -n "$C2" ] && [ "$C1" != "$C2" ]; then pass 'checksum follows the derived bucket name'
else fail 'checksum follows the derived bucket name' "peeks-hub=$C1 peeks-hub2=$C2"; fi

# --- length boundary and the remaining reserved suffix ------------------------

printf 'boundaries\n'
B63="b$(printf 'a%.0s' $(seq 61))z"   # 63 characters
B64="b$(printf 'a%.0s' $(seq 62))z"   # 64 characters
# shellcheck disable=SC2086
ok    '63-character bucket accepted'  "name: $B63"         $R $P $C --set s3.bucket="$B63"
# shellcheck disable=SC2086
guard '64-character bucket rejected'  'is not valid'       $R $P $C --set s3.bucket="$B64"
# shellcheck disable=SC2086
guard 'reserved --ol-s3'              'reserves for access points' $R $P $C --set s3.bucket=foo--ol-s3

# --- ACK role selection -------------------------------------------------------
#
# Without an IAMRoleSelector for the release namespace, ACK falls back to the
# capability role, which holds no S3 permission, and CreateBucket is denied.
# These pin that the selector exists, points at the cluster-mgmt-s3 role of this
# prefix and account, covers exactly this namespace and Bucket kind, and selects
# the Bucket by a label the Bucket actually carries.

printf 'ACK IAMRoleSelector\n'

SELECTOR_PY='
import sys, yaml
ns, retain = sys.argv[1], sys.argv[2] == "retain"
docs = [d for d in yaml.safe_load_all(sys.stdin) if d]
sel = [d for d in docs if d.get("kind") == "IAMRoleSelector"]
bkt = [d for d in docs if d.get("kind") == "Bucket"]
res = []
def check(n, ok, msg=""): res.append(("PASS" if ok else "FAIL", n, msg))
if len(sel) != 1 or len(bkt) != 1:
    print("FAIL\texactly one selector and one Bucket\tselectors=%d buckets=%d" % (len(sel), len(bkt))); sys.exit(0)
s, b = sel[0], bkt[0]
sp = s["spec"]
check("selector ARN is <prefix>-cluster-mgmt-s3 in the hub account",
      sp.get("arn") == "arn:aws:iam::012345678901:role/peeks-cluster-mgmt-s3", repr(sp.get("arn")))
check("selector is cluster-scoped and named after the namespace",
      "namespace" not in s["metadata"] and s["metadata"]["name"] == ns + "-langfuse-s3", repr(s["metadata"]))
check("selector covers exactly the release namespace",
      (sp.get("namespaceSelector") or {}).get("names") == [ns], repr(sp.get("namespaceSelector")))
check("selector covers the s3 Bucket kind only",
      sp.get("resourceTypeSelector") == [{"group": "s3.services.k8s.aws", "kind": "Bucket", "version": "v1alpha1"}],
      repr(sp.get("resourceTypeSelector")))
want = (sp.get("resourceLabelSelector") or {}).get("matchLabels") or {}
have = b["metadata"].get("labels") or {}
check("selector label matches a label on the Bucket",
      bool(want) and all(have.get(k) == v for k, v in want.items()), "want=%r have=%r" % (want, have))
wave = lambda d: int(d["metadata"]["annotations"]["argocd.argoproj.io/sync-wave"])
check("selector applied before the Bucket", wave(s) < wave(b), "%d vs %d" % (wave(s), wave(b)))
opts = s["metadata"]["annotations"].get("argocd.argoproj.io/sync-options", "")
if retain:
    check("selector is deleted with the Application", "Delete=false" not in opts, opts)
else:
    check("selector outlives the Application (Delete=false)", "Delete=false" in opts, opts)
for st, n, msg in res: print("\t".join([st, n, msg]))
'

selector() { # selector <label> <retain|delete> <args...>
  local label="$1" mode="$2"; shift 2
  local out lines
  out=$(base --namespace lf-ns "$@") || { fail "$label: render" "$(printf '%s' "$out" | tail -1)"; return; }
  lines=$(printf '%s' "$out" | python3 -c "$SELECTOR_PY" lf-ns "$mode" 2>&1) \
    || { fail "$label: selector check" "$lines"; return; }
  while IFS=$'\t' read -r st n msg; do
    if [ "$st" = PASS ]; then pass "$label: $n"; else fail "$label: $n" "$msg"; fi
  done <<<"$lines"
}

# shellcheck disable=SC2086
selector retain retain $R $P $C
# shellcheck disable=SC2086
selector delete delete $R $P $C --set s3.retainOnDelete=false

# Partition: the ARNs follow global.awsPartition (GovCloud / China hubs).
# shellcheck disable=SC2086
ok     'partition in selector ARN'      'arn: arn:aws-cn:iam::012345678901:role/peeks-cluster-mgmt-s3' $R $P $C --set global.awsPartition=aws-cn
# shellcheck disable=SC2086
ok     'partition in pod bucket policy' '"Resource": "arn:aws-cn:s3:::peeks-hub-langfuse-012345678901-eu-west-1/\*"'   $R $P $C --set global.awsPartition=aws-cn
# shellcheck disable=SC2086
absent 'no hardcoded arn:aws:s3 left'   'arn:aws:s3:::'                                                $R $P $C --set global.awsPartition=aws-cn

# shellcheck disable=SC2086
guard 'accountId required'   'global.accountId must be set'  $R $P $C --set-string global.accountId=
# shellcheck disable=SC2086
guard 'accountId 12 digits'  'is not a 12-digit AWS account id' $R $P $C --set-string global.accountId=12345

# --- review round 2: name uniqueness, adoption, role length, no S3 keys ------

printf 'review round 2\n'

# The derived name carries the account id and the Region, so two accounts (or
# two Regions of one account) with the same prefix and cluster never collide.
name_of() { # name_of <args...> -> Bucket spec.name, or the render error
  base "$@" | python3 -c '
import sys, yaml
for d in yaml.safe_load_all(sys.stdin):
    if d and d.get("kind") == "Bucket": print(d["spec"]["name"])' 2>&1
}
# shellcheck disable=SC2086
N1=$(name_of $R $P $C)
# shellcheck disable=SC2086
N2=$(name_of $R $P $C --set-string global.accountId=999999999999)
# shellcheck disable=SC2086
N3=$(name_of $P $C --set global.awsRegion=us-east-2)
if [ -n "$N1" ] && [ "$N1" != "$N2" ] && [ "$N1" != "$N3" ] && [ "$N2" != "$N3" ]; then
  pass 'bucket name differs per account and per Region'
else fail 'bucket name differs per account and per Region' "base=$N1 acct2=$N2 region2=$N3"; fi
# Still starts with the resource prefix, which the account teardown sweep matches on.
case "$N1" in peeks-*) pass 'derived name keeps the resource prefix' ;;
  *) fail 'derived name keeps the resource prefix' "$N1" ;; esac
# The longest Region names are 14 characters; a 26-character base still fits 63.
# shellcheck disable=SC2086
ok    'longest base + longest Region fits'  'name: peeks-abcdefghijklmnopqrst-langfuse-012345678901-ap-southeast-2' \
  $P --set global.awsRegion=ap-southeast-2 --set clusterName=abcdefghijklmnopqrst
# shellcheck disable=SC2086
guard 'base one character too long'        'is not valid' \
  $P --set global.awsRegion=ap-southeast-2 --set clusterName=abcdefghijklmnopqrstu

# Adoption: rendered on every Bucket, keyed by the bucket name.
ADOPT_PY='
import sys, yaml, json
want = sys.argv[1]
for d in yaml.safe_load_all(sys.stdin):
    if d and d.get("kind") == "Bucket":
        a = d["metadata"].get("annotations") or {}
        pol = a.get("services.k8s.aws/adoption-policy")
        try: fields = json.loads(a.get("services.k8s.aws/adoption-fields", ""))
        except ValueError as e: fields = "unparseable: %s" % e
        ok = pol == "adopt-or-create" and fields == {"name": d["spec"]["name"]} and d["spec"]["name"] == want
        print("OK" if ok else "policy=%r fields=%r name=%r" % (pol, fields, d["spec"]["name"]))'
adopt() { # adopt <label> <expected-bucket> <args...>
  local label="$1" want="$2"; shift 2
  local got; got=$(base "$@" | python3 -c "$ADOPT_PY" "$want" 2>&1)
  if [ "$got" = OK ]; then pass "$label"; else fail "$label" "$got"; fi
}
# shellcheck disable=SC2086
adopt 'adopt-or-create on the derived bucket' "$N1" $R $P $C
# shellcheck disable=SC2086
adopt 'adopt-or-create on an explicit bucket' my-adopted-bucket $R $P $C --set s3.bucket=my-adopted-bucket
# shellcheck disable=SC2086
adopt 'adopt-or-create with the delete policy' "$N1" $R $P $C --set s3.retainOnDelete=false

# IAM caps role names at 64. The derived bucket bounds the base; an explicit
# s3.bucket does not, so the role guard is what fires there.
L48=$(printf 'c%.0s' $(seq 48))
# shellcheck disable=SC2086
guard 'role name over 64 on the adopted path' 'IAM allows 64' $R $P --set clusterName="$L48" --set s3.bucket=my-adopted-bucket
L41=$(printf 'c%.0s' $(seq 41))   # base peeks-<41> = 47, role = 64
# shellcheck disable=SC2086
ok    'role name of exactly 64 accepted' "name: peeks-$L41-langfuse-s3-role" $R $P --set clusterName="peeks-$L41" --set s3.bucket=my-adopted-bucket

# No static S3 credential, MinIO endpoint or path-style switch anywhere in the
# render: any of them would steer the SDK away from Pod Identity or from S3.
for k in LANGFUSE_S3_EVENT_UPLOAD_ACCESS_KEY_ID LANGFUSE_S3_EVENT_UPLOAD_SECRET_ACCESS_KEY \
         MINIO_ROOT_PASSWORD LANGFUSE_S3_EVENT_UPLOAD_ENDPOINT LANGFUSE_S3_EVENT_UPLOAD_FORCE_PATH_STYLE; do
  # shellcheck disable=SC2086
  absent "no $k in the render" "$k:" $R $P $C
done

# Every Secret a workload reads (secretKeyRef / secretRef) is rendered by this
# chart, as a Secret or an ExternalSecret target, or is in KNOWN_EXTERNAL. A
# reference left on the former Secret name (langfuse-secrets) renders and
# passes every other case, then fails at runtime with CreateContainerConfigError.
KNOWN_EXTERNAL=""   # space-separated names a hub provides outside this chart
secret_refs() { # secret_refs <label> <args...>
  local label="$1"; shift
  local out; out=$(base "$@")
  if [ $? -ne 0 ]; then fail "$label" "render failed: $(printf '%s' "$out" | tail -1)"; return; fi
  local res
  res=$(KNOWN_EXTERNAL="$KNOWN_EXTERNAL" python3 -c '
import os, sys, yaml
docs = [d for d in yaml.safe_load_all(sys.stdin) if isinstance(d, dict)]
made = set(os.environ["KNOWN_EXTERNAL"].split())
for d in docs:
    n = d.get("metadata", {}).get("name")
    if d.get("kind") == "Secret":
        made.add(n)
    if d.get("kind") == "ExternalSecret":
        made.add(((d.get("spec") or {}).get("target") or {}).get("name") or n)
refs = []
def walk(o, where):
    if isinstance(o, dict):
        for k, v in o.items():
            if k in ("secretKeyRef", "secretRef") and isinstance(v, dict) and "name" in v:
                refs.append((where, k, v["name"]))
            walk(v, where)
    elif isinstance(o, list):
        for x in o:
            walk(x, where)
for d in docs:
    walk(d, "%s/%s" % (d.get("kind"), d.get("metadata", {}).get("name")))
if not refs:
    print("no secretKeyRef/secretRef found at all"); sys.exit(1)
bad = ["%s %s=%s" % r for r in refs if r[2] not in made]
if bad:
    print("; ".join(bad)); sys.exit(1)
print("%d reference(s), all rendered" % len(refs))
' <<<"$out")
  if [ $? -eq 0 ]; then pass "$label ($res)"; else fail "$label" "unrendered Secret: $res"; fi
}
# shellcheck disable=SC2086
secret_refs 'every referenced Secret is rendered' $R $P $C
# shellcheck disable=SC2086
secret_refs 'every referenced Secret is rendered (explicit bucket)' $R $P $C --set s3.bucket=my-adopted-bucket

# --- review round 5: an existing bucket ACK does not reconcile ---------------
#
# In the managed mode ACK adopts a bucket of the same name and reconciles it to
# the chart's spec, which removes its policy, encryption, lifecycle, tags and
# CORS. s3.manageBucket: false must use the bucket by name only: no Bucket CR,
# no IAMRoleSelector, no adoption annotation anywhere, while the ConfigMap and
# the pod role still name the bucket. The managed default must not change.

printf 'review round 5: unmanaged bucket\n'

MODE_PY='
import sys, yaml, json
mode, want = sys.argv[1], sys.argv[2]
docs = [d for d in yaml.safe_load_all(sys.stdin) if isinstance(d, dict)]
def kind(k): return [d for d in docs if d.get("kind") == k]
res = []
def check(n, ok, msg=""): res.append(("PASS" if ok else "FAIL", n, msg))
ack = [d for d in docs if str(d.get("apiVersion", "")).startswith(("s3.services.k8s.aws/", "services.k8s.aws/"))]
buckets, sels = kind("Bucket"), kind("IAMRoleSelector")
adopt = [d for d in docs if "services.k8s.aws/adoption-policy" in ((d.get("metadata") or {}).get("annotations") or {})]
cm = [d for d in kind("ConfigMap") if d["metadata"]["name"] == "langfuse-config"]
cmb = cm[0]["data"].get("LANGFUSE_S3_EVENT_UPLOAD_BUCKET") if len(cm) == 1 else None
check("ConfigMap names the bucket", cmb == want, "configmap=%r want=%r" % (cmb, want))
roles = [d for d in kind("Role") if d["metadata"]["name"].endswith("-langfuse-s3-role")]
res_arns = set()
if len(roles) == 1:
    for p in roles[0]["spec"]["forProvider"]["inlinePolicy"]:
        for st in json.loads(p["policy"])["Statement"]:
            r = st["Resource"]; res_arns.update(r if isinstance(r, list) else [r])
check("pod role scoped to this bucket",
      res_arns == {"arn:aws:s3:::" + want, "arn:aws:s3:::" + want + "/*"}, repr(sorted(res_arns)))
pias = sorted(d["spec"]["forProvider"]["serviceAccount"] for d in kind("PodIdentityAssociation") if d["metadata"]["name"].endswith("-s3"))
check("both pods keep their Pod Identity association", pias == ["langfuse", "langfuse-worker"], repr(pias))
if mode == "managed":
    check("one ACK Bucket and one IAMRoleSelector", len(buckets) == 1 and len(sels) == 1,
          "buckets=%d selectors=%d" % (len(buckets), len(sels)))
    check("Bucket is the named bucket", len(buckets) == 1 and buckets[0]["spec"]["name"] == want,
          repr([b["spec"]["name"] for b in buckets]))
else:
    check("no ACK object at all (no Bucket, no IAMRoleSelector)", not ack,
          repr(["%s/%s" % (d["kind"], d["metadata"]["name"]) for d in ack]))
    check("no adoption annotation anywhere", not adopt,
          repr(["%s/%s" % (d["kind"], d["metadata"]["name"]) for d in adopt]))
for st, n, msg in res: print("\t".join([st, n, msg]))
'
mode() { # mode <label> <managed|unmanaged> <expected-bucket> <args...>
  local label="$1" m="$2" want="$3"; shift 3
  local out lines
  out=$(base "$@") || { fail "$label: render" "$(printf '%s' "$out" | tail -1)"; return; }
  lines=$(printf '%s' "$out" | python3 -c "$MODE_PY" "$m" "$want" 2>&1) \
    || { fail "$label: check" "$lines"; return; }
  while IFS=$'\t' read -r st n msg; do
    if [ "$st" = PASS ]; then pass "$label: $n"; else fail "$label: $n" "$msg"; fi
  done <<<"$lines"
}
# shellcheck disable=SC2086
mode 'default (key unset)'          managed   "$N1"              $R $P $C
# shellcheck disable=SC2086
mode 'manageBucket=true, explicit'  managed   my-adopted-bucket  $R $P $C --set s3.manageBucket=true --set s3.bucket=my-adopted-bucket
# shellcheck disable=SC2086
mode 'existing bucket, unmanaged'   unmanaged my-existing-bucket $R $P $C --set s3.manageBucket=false --set s3.bucket=my-existing-bucket
# A bucket retained by an earlier install: derived name, used as it is.
# shellcheck disable=SC2086
mode 'retained bucket, unmanaged'   unmanaged "$N1"              $R $P $C --set s3.manageBucket=false
# A string "false" (values file quoting, --set-string) is the same switch.
# shellcheck disable=SC2086
mode 'manageBucket="false" string'  unmanaged my-existing-bucket $R $P $C --set-string s3.manageBucket=false --set s3.bucket=my-existing-bucket
# The delete policy cannot reach an unmanaged bucket: nothing ACK could delete.
# shellcheck disable=SC2086
mode 'unmanaged ignores retainOnDelete=false' unmanaged "$N1"   $R $P $C --set s3.manageBucket=false --set s3.retainOnDelete=false
# The name guards still run in the unmanaged mode: the ConfigMap and the IAM
# policy would otherwise carry a name S3 can never serve.
# shellcheck disable=SC2086
guard 'unmanaged: invalid name still rejected' 'is not valid' $R $P $C --set s3.manageBucket=false --set s3.bucket=Bad_Bucket
# shellcheck disable=SC2086
secret_refs 'every referenced Secret is rendered (unmanaged)' $R $P $C --set s3.manageBucket=false --set s3.bucket=my-existing-bucket

# A typo must not silently select the managed mode, which reconciles an
# existing bucket's configuration away.
# shellcheck disable=SC2086
guard 'manageBucket typo rejected' 'must be true or false' $R $P $C --set-string s3.manageBucket=False --set s3.bucket=my-existing-bucket

printf '\n%s failed case(s)\n' "$FAILED"
exit "$FAILED"
