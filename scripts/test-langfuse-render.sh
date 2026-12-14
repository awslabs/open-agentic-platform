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
    --set keycloak.issuerUrl=https://kc.example.com/realms/x "$@" 2>&1
}

# --- renders that must SUCCEED, and what they must contain -------------------

ok() { # ok <name> <grep-pattern> <args...>
  local name="$1" pat="$2"; shift 2
  local out; out=$(base "$@")
  if [ $? -ne 0 ]; then fail "$name" "render failed: $(printf '%s' "$out" | tail -1)"; return; fi
  if printf '%s' "$out" | grep -q -- "$pat"; then pass "$name"
  else fail "$name" "pattern not found: $pat"; fi
}

absent() { # absent <name> <grep-pattern> <args...>
  local name="$1" pat="$2"; shift 2
  local out; out=$(base "$@")
  if [ $? -ne 0 ]; then fail "$name" "render failed: $(printf '%s' "$out" | tail -1)"; return; fi
  if printf '%s' "$out" | grep -q -- "$pat"; then fail "$name" "pattern should be absent: $pat"
  else pass "$name"; fi
}

printf 'rendering (must succeed)\n'

DERIVED="--set global.awsRegion=eu-west-1 --set global.resourcePrefix=peeks --set clusterName=peeks-hub"
# shellcheck disable=SC2086
ok  'ACK Bucket, not Crossplane'        'apiVersion: s3.services.k8s.aws/v1alpha1' $DERIVED
# shellcheck disable=SC2086
ok  'derived bucket name'               'name: peeks-hub-langfuse-events'          $DERIVED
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
ok 'prefix already present is not repeated' 'name: peeks-hub-langfuse-events' $DERIVED
ok 'prefix-substring is NOT treated as present' 'name: peeks-peeksdemo-hub-langfuse-events' \
  --set global.awsRegion=eu-west-1 --set global.resourcePrefix=peeks --set clusterName=peeksdemo-hub

# --- renders that must FAIL, with a named reason ------------------------------

printf 'guards (must fail the render)\n'

guard() { # guard <name> <expected-substring> <args...>
  local name="$1" want="$2"; shift 2
  local out; out=$(base "$@")
  if [ $? -eq 0 ]; then fail "$name" 'render SUCCEEDED; the guard did not fire'; return; fi
  if printf '%s' "$out" | grep -q -- "$want"; then pass "$name"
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

printf '\n%s failed case(s)\n' "$FAILED"
exit "$FAILED"
