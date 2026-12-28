#!/usr/bin/env bash
# albInboundCidrs / spokeAlbInboundCidrs: fail fast and spoke NAT seed. PASS/FAIL
# per case; exit code = number of failed cases.
#
# A source-IP allowlist is a security setting, so platform:configure must stop
# with an error, before it writes the platform config, on every combination the
# platform would ignore. platform:seed-fleet-nat-egress (run at the end of
# install and upgrade) must call the platform's seed only when albInboundCidrs is
# set, wait (bounded) until every kro spoke on the hub has a NAT address that the
# platform's result holds, and fail with a re-run hint when that does not happen.
#
# Each case copies the Taskfile.yml next to this folder (scripts/..) into a
# fresh temp folder with its own config.local.yaml, points platform.repo at a
# local bare repo built here, and runs the real task targets. The fake platform
# has a config.schema.json (branch main has both keys, branch old has neither)
# and a Taskfile whose seed task prints a marker and a fleet_nat_egress_cidrs
# line like the real one, or fails when the case's folder holds seed-fails.
# Fake kubectl and aws on PATH stand for the hub: the case folder's file kro lists
# the kro spoke instances ("<ns>", "<ns> deleting", or "<ns> control-plane" for a
# pivoted hub's own instance, spec.fleetMember control-plane, or "<ns> from<N>" for an
# instance listed from check N on), and eip-<ns> holds
# "<ip> <check> [deleting]": the spoke's NAT address, visible from that check on (a check is
# one listing of the kro spokes, counted in the file checks). The fake platform
# result applies the platform's own rule, not OAP's reads: every visible address
# except a control-plane instance's (<none> when there is none), less the first one
# with seed-drops. kro-fails makes the listing fail, no-kro-type makes the type absent,
# eip-fails makes the address read fail.
# The fleet's declared kro spokes are the Applications of the hub's clusters-kro
# ApplicationSet: the case folder's file apps lists them as "<spoke> [state]". No state:
# compared, its desired state holds the spoke's EksclusterWithVpc (Missing until the
# instance exists). stale: the leftover of a removed spoke (clusters-kro never deletes an
# Application), Synced with no instance in its resources. pending: not compared yet (no
# status). compare-error: a ComparisonError and no resources. stale-outofsync: OutOfSync
# with no resources. stale-other-kind: Synced, only a resource of another kind in the
# spoke's namespace. deleting: being deleted.
# other: an Application of another ApplicationSet. no-appset makes the
# ApplicationSet absent, appset-error gives it an ErrorOccurred condition, apps-fails makes
# the Application listing fail. Without apps the fleet declares no spoke (hub-only).
# Fully offline. Never touches the repo's own .platform/.
#
# usage: scripts/test-alb-inbound-cidrs.sh
# Requires: task, yq, git.
set -uo pipefail

for t in task yq git; do
  command -v "$t" >/dev/null || { echo "missing: $t" >&2; exit 1; }
done

TASKFILE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/Taskfile.yml"
[ -f "$TASKFILE" ] || { echo "missing: $TASKFILE" >&2; exit 1; }

WORK="$(mktemp -d "${TMPDIR:-/tmp}/test-alb-inbound-cidrs.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
FAILS=0

export GIT_CONFIG_GLOBAL=/dev/null
export GIT_CONFIG_NOSYSTEM=1
export GIT_ADVICE=0
export GIT_AUTHOR_NAME="test" GIT_AUTHOR_EMAIL="test@example.invalid"
export GIT_COMMITTER_NAME="test" GIT_COMMITTER_EMAIL="test@example.invalid"

pass() { printf 'PASS  %-3s %s\n' "$1" "$2"; }
fail() { # fail <id> <description> <reason> [log]
  printf 'FAIL  %-3s %s: %s\n' "$1" "$2" "$3"
  if [ -n "${4:-}" ] && [ -f "$4" ]; then
    echo "      --- task output ---"
    sed 's/^/      /' "$4"
  fi
  FAILS=$((FAILS + 1))
}

# ------------------------------------------------------------ fake platform
UPSTREAM="$WORK/platform.git"
SRC="$WORK/platform-src"
git init --quiet --bare "$UPSTREAM"
git init --quiet -b old "$SRC"
cat > "$SRC/Taskfile.yml" <<'EOF'
version: '3'
tasks:
  install:
    cmds:
      - echo platform installed
  kind-kro-ack:secrets-manager:seed-fleet-nat-egress:
    cmds:
      - '[ ! -f ../seed-fails ] || exit 3'
      - echo SEED-RAN kind-kro-ack
      - sh ../../fake-result.sh
      # echoed as command text (this fake is not silent): only the result line may count
      - "true 'fleet_nat_egress_cidrs=<none>'"
  kind-crossplane:secrets-manager:seed-fleet-nat-egress:
    cmds:
      - '[ ! -f ../seed-fails ] || exit 3'
      - echo SEED-RAN kind-crossplane
      - sh ../../fake-result.sh
EOF
echo '{"properties":{"domain":{"type":"string"}}}' > "$SRC/config.schema.json"
git -C "$SRC" add -A && git -C "$SRC" commit --quiet -m old
git -C "$SRC" checkout --quiet -b main
echo '{"properties":{"domain":{"type":"string"},"albInboundCidrs":{},"spokeAlbInboundCidrs":{}}}' \
  > "$SRC/config.schema.json"
git -C "$SRC" commit --quiet -am main
git -C "$SRC" push --quiet "$UPSTREAM" old main

# --------------------------------------------------------------- fake hub
# Run from a case's .platform/ (fake platform) or the case folder (kubectl).
cat > "$WORK/fake-result.sh" <<'EOF'
# Like the platform seed, leave out the NAT of a control-plane instance (a pivoted
# hub, "<ns> control-plane" in kro): the hub's NAT is not a fleet NAT.
V=$(for F in ../eip-*; do
  [ -f "$F" ] || continue
  NS=${F#../eip-}
  grep -qx "$NS control-plane" ../kro 2>/dev/null && continue
  read -r IP AT STATE < "$F"
  [ "$(cat ../checks 2>/dev/null || echo 0)" -ge "$AT" ] && echo "$IP/32"; done | sort -u)
[ ! -f ../seed-drops ] || V=$(echo "$V" | sed 1d)
V=$(echo "$V" | awk 'NF' | paste -sd, -)
echo "[seed-fleet-nat-egress] fleet_nat_egress_cidrs=${V:-<none>}"
EOF
mkdir -p "$WORK/bin"
cat > "$WORK/bin/aws" <<'EOF'
#!/bin/sh
exit 0
EOF
cat > "$WORK/bin/kubectl" <<'EOF'
#!/bin/sh
# kubectl --context <hub> get <type> (-A | -n <ns>) -o json
echo "kubectl $*" >> kubectl.log
case "$*" in
  *eksclusterwithvpcs*)
    echo $(( $(cat checks 2>/dev/null || echo 0) + 1 )) > checks
    [ ! -f kro-fails ] || { echo 'error: the server is unavailable' >&2; exit 1; }
    [ ! -f no-kro-type ] || { echo 'error: the server doesn'"'"'t have a resource type "eksclusterwithvpcs"' >&2; exit 1; }
    printf '{"items":['
    SEP=""
    [ -f kro ] && while read -r NS STATE; do
      case "$STATE" in from*) [ "$(cat checks)" -ge "${STATE#from}" ] || continue ;; esac
      DEL=""; [ "$STATE" = deleting ] && DEL=',"deletionTimestamp":"2026-01-01T00:00:00Z"'
      FM=spoke; [ "$STATE" = control-plane ] && FM=control-plane
      printf '%s{"metadata":{"name":"%s","namespace":"%s"%s},"spec":{"fleetMember":"%s"}}' "$SEP" "$NS" "$NS" "$DEL" "$FM"; SEP=,
    done < kro
    printf ']}\n' ;;
  *applicationsets*)
    [ ! -f no-appset ] || { echo 'Error from server (NotFound): applicationsets.argoproj.io "clusters-kro" not found' >&2; exit 1; }
    if [ -f appset-error ]; then
      echo '{"metadata":{"name":"clusters-kro"},"status":{"conditions":[{"type":"ErrorOccurred","status":"True","message":"repository not accessible"}]}}'
    else
      echo '{"metadata":{"name":"clusters-kro"},"status":{"conditions":[{"type":"ErrorOccurred","status":"False"}]}}'
    fi ;;
  *applications.argoproj.io*)
    [ ! -f apps-fails ] || { echo 'error: the server is unavailable' >&2; exit 1; }
    printf '{"items":['
    SEP=""
    [ -f apps ] && while read -r NAME STATE; do
      DEL=""; [ "$STATE" = deleting ] && DEL=',"deletionTimestamp":"2026-01-01T00:00:00Z"'
      OWNER=clusters-kro; [ "$STATE" = other ] && OWNER=cluster-addons
      case "$STATE" in
        stale) ST=',"status":{"sync":{"status":"Synced"},"resources":[]}' ;;
        stale-outofsync) ST=',"status":{"sync":{"status":"OutOfSync"},"resources":[]}' ;;
        stale-other-kind) ST=$(printf ',"status":{"sync":{"status":"Synced"},"resources":[{"group":"services.k8s.aws","kind":"IAMRoleSelector","namespace":"%s","name":"x"}]}' "$NAME") ;;
        pending) ST='' ;;
        compare-error) ST=',"status":{"sync":{"status":"Unknown"},"conditions":[{"type":"ComparisonError","message":"rpc error"}]}' ;;
        *) ST=$(printf ',"status":{"sync":{"status":"OutOfSync"},"resources":[{"group":"kro.run","kind":"EksclusterWithVpc","namespace":"%s","name":"%s","status":"OutOfSync","health":{"status":"Missing"}}]}' "$NAME" "$NAME") ;;
      esac
      printf '%s{"metadata":{"name":"clusters-kro-%s","namespace":"argocd"%s,"ownerReferences":[{"apiVersion":"argoproj.io/v1alpha1","kind":"ApplicationSet","name":"%s"}]}%s}' "$SEP" "$NAME" "$DEL" "$OWNER" "$ST"; SEP=,
    done < apps
    printf ']}\n' ;;
  *elasticipaddresses*)
    NS=$(echo "$*" | sed -n 's/.* -n \([^ ]*\).*/\1/p')
    printf '{"items":['
    [ ! -f eip-fails ] || { echo 'error: the server is unavailable' >&2; exit 1; }
    if [ -f "eip-$NS" ]; then
      read -r IP AT STATE < "eip-$NS"
      DEL=""; [ "$STATE" = deleting ] && DEL=',"deletionTimestamp":"2026-01-01T00:00:00Z"'
      if [ "$(cat checks)" -ge "$AT" ]; then
        printf '{"metadata":{"name":"eip","namespace":"%s"%s},"status":{"publicIP":"%s"}}' "$NS" "$DEL" "$IP"
      else
        printf '{"metadata":{"name":"eip","namespace":"%s"},"status":{}}' "$NS"
      fi
    fi
    printf ']}\n' ;;
  *) echo "fake kubectl: unexpected: $*" >&2; exit 1 ;;
esac
EOF
chmod +x "$WORK/bin/aws" "$WORK/bin/kubectl"
export PATH="$WORK/bin:$PATH"

# ------------------------------------------------------------------ helpers
# mkcase <provider> <ref> <yaml lines...> -> prints a fresh case folder. It runs in
# a $(...) subshell, so the folder name comes from mktemp, not from a counter.
mkcase() {
  local d provider="$1" ref="$2"
  shift 2
  d="$(mktemp -d "$WORK/case.XXXXXX")"
  cp "$TASKFILE" "$d/Taskfile.yml"
  {
    echo "platform:"
    echo "  repo: \"$UPSTREAM\""
    echo "  ref: \"$ref\""
    echo "  clusterProvider: \"$provider\""
    echo "aws: {region: us-west-2, accountId: \"000000000000\", profile: default}"
    echo "hub: {clusterName: hub}"
    for l in "$@"; do echo "$l"; done
  } > "$d/config.local.yaml"
  echo "$d"
}
run() { # run <dir> <task...> -> rc; output in <dir>/out.log
  local d="$1"
  shift
  (cd "$d" && task "$@") > "$d/out.log" 2>&1
}

# expect_refused <id> <desc> <dir> <message fragment>
expect_refused() {
  local id="$1" desc="$2" d="$3" msg="$4"
  if run "$d" platform:configure; then
    fail "$id" "$desc" "rc 0, expected an error" "$d/out.log"
  # Only the ERROR line: task also echoes the command text, which holds every message.
  elif ! grep '^ERROR: ' "$d/out.log" | grep -qF -- "$msg"; then
    fail "$id" "$desc" "no ERROR line with \"$msg\"" "$d/out.log"
  elif [ -f "$d/.platform/config.local.yaml" ]; then
    fail "$id" "$desc" "platform config written despite the error" "$d/out.log"
  else
    pass "$id" "$desc"
  fi
}
# expect_written <id> <desc> <dir> <yq expr> <expected value>
expect_written() {
  local id="$1" desc="$2" d="$3" expr="$4" want="$5" got
  if ! run "$d" platform:configure; then
    fail "$id" "$desc" "rc != 0" "$d/out.log"
    return
  fi
  got="$(yq -r "$expr" "$d/.platform/config.local.yaml")"
  if [ "$got" = "$want" ]; then
    pass "$id" "$desc"
  else
    fail "$id" "$desc" "$expr is \"$got\", expected \"$want\"" "$d/out.log"
  fi
}

SPOKES='spokes: {spoke-a: {region: us-west-2}}'

# ------------------------------------------------------------ configure cases
expect_written 1 "no key, terraform: configured as before" \
  "$(mkcase terraform main)" '[has("albInboundCidrs"), has("spokeAlbInboundCidrs")] | join(",")' "false,false"
expect_refused 2 "albInboundCidrs on terraform is refused" \
  "$(mkcase terraform main 'albInboundCidrs: "203.0.113.0/24"')" "applied only by clusterProvider kind-kro-ack or kind-crossplane"
expect_refused 2b "an entry without a mask is refused" \
  "$(mkcase kind-kro-ack main 'albInboundCidrs: "203.0.113.5"')" "albInboundCidrs must be IPv4 CIDRs"
expect_refused 2c "a blank entry in spokeAlbInboundCidrs is refused" \
  "$(mkcase kind-kro-ack main 'spokeAlbInboundCidrs: "203.0.113.0/24,,198.51.100.0/24"')" "spokeAlbInboundCidrs must be IPv4 CIDRs"
D="$(mkcase kind-kro-ack main "albInboundCidrs: \"203.0.113.0/24'; echo INJECTED; '\"")"
expect_refused 2d "a quote in a value is refused and does not run" "$D" "albInboundCidrs must be IPv4 CIDRs"
if grep -qx 'INJECTED' "$D/out.log"; then fail 2d "a quote in a value does not run" "INJECTED printed" "$D/out.log"; fi
expect_refused 2e "a double quote in a value is refused before the YAML is written" \
  "$(mkcase kind-kro-ack main 'albInboundCidrs: "203.0.113.0/24\" x: \"y"')" "albInboundCidrs must be IPv4 CIDRs"
expect_written 2f "a comma string with spaces is accepted" \
  "$(mkcase kind-kro-ack main 'albInboundCidrs: "203.0.113.0/24, 198.51.100.0/24"')" '.albInboundCidrs' "203.0.113.0/24, 198.51.100.0/24"
expect_refused 2g "a map value is refused, not dropped" \
  "$(mkcase kind-kro-ack main 'albInboundCidrs: {corp: 203.0.113.0/24}')" "albInboundCidrs must be a YAML list or a comma-separated string"
expect_refused 2h "a list of maps in spokeAlbInboundCidrs is refused, not dropped" \
  "$(mkcase kind-kro-ack main 'spokeAlbInboundCidrs: [{corp: 203.0.113.0/24}]')" "spokeAlbInboundCidrs must be a YAML list or a comma-separated string"
expect_refused 2i "a number is refused" \
  "$(mkcase kind-kro-ack main 'albInboundCidrs: 10')" "albInboundCidrs must be a YAML list or a comma-separated string"
expect_refused 2j "a newline inside a value is refused" \
  "$(mkcase kind-kro-ack main 'albInboundCidrs: "203.0.113.0/24\n198.51.100.0/24"')" "albInboundCidrs must be IPv4 CIDRs"
expect_refused 3 "spokeAlbInboundCidrs on byoc is refused" \
  "$(mkcase byoc main 'spokeAlbInboundCidrs: ["203.0.113.0/24"]')" "applied only by clusterProvider kind-kro-ack or kind-crossplane"
expect_written 4 "albInboundCidrs list on kind-kro-ack is forwarded" \
  "$(mkcase kind-kro-ack main 'albInboundCidrs: ["203.0.113.0/24", "198.51.100.0/24"]')" '.albInboundCidrs' "203.0.113.0/24,198.51.100.0/24"
expect_refused 5 "albInboundCidrs with a platform ref that lacks the key is refused" \
  "$(mkcase kind-kro-ack old 'albInboundCidrs: "203.0.113.0/24"')" "does not support it"
expect_refused 6 "spokeAlbInboundCidrs with a platform ref that lacks the key is refused" \
  "$(mkcase kind-kro-ack old 'spokeAlbInboundCidrs: "203.0.113.0/24"')" "does not support it"
expect_refused 7 "spokeAlbInboundCidrs, kind-crossplane, spokes: set is refused" \
  "$(mkcase kind-crossplane main 'spokeAlbInboundCidrs: "203.0.113.0/24"' "$SPOKES")" "spokeAlbInboundCidrs is not applied to the spokes: entries"
expect_written 8 "spokeAlbInboundCidrs, kind-crossplane, spokes: {} is forwarded" \
  "$(mkcase kind-crossplane main 'spokeAlbInboundCidrs: "203.0.113.0/24"' 'spokes: {}')" '.spokeAlbInboundCidrs' "203.0.113.0/24"
expect_refused 9 "albInboundCidrs, kind-crossplane, spokes: set is refused" \
  "$(mkcase kind-crossplane main 'albInboundCidrs: "203.0.113.0/24"' "$SPOKES")" "albInboundCidrs with spokes: entries on kind-crossplane"
expect_written 10 "spokes: set on kind-kro-ack does not block albInboundCidrs" \
  "$(mkcase kind-kro-ack main 'albInboundCidrs: "203.0.113.0/24"' "$SPOKES")" '.albInboundCidrs' "203.0.113.0/24"
expect_refused 11 "albInboundCidrs with insecure: true is refused" \
  "$(mkcase kind-kro-ack main 'albInboundCidrs: "203.0.113.0/24"' 'insecure: true')" "cannot be used with insecure: true"
expect_written 12 "spokeAlbInboundCidrs with insecure: true is forwarded" \
  "$(mkcase kind-kro-ack main 'spokeAlbInboundCidrs: "203.0.113.0/24"' 'insecure: true')" '.spokeAlbInboundCidrs' "203.0.113.0/24"
expect_written 13 "no key, kind-crossplane with spokes: configured as before" \
  "$(mkcase kind-crossplane main "$SPOKES")" 'has("albInboundCidrs")' "false"
expect_written 13b "no key, platform ref without the keys: configured as before" \
  "$(mkcase kind-kro-ack old)" 'has("albInboundCidrs")' "false"

# ------------------------------------------------------------ seed cases
# seed_run <dir> [task args...] -> rc of platform:seed-fleet-nat-egress (after a clone),
# with a short bounded wait: 4 checks, no sleep.
seed_run() {
  local d="$1"
  shift
  run "$d" platform:clone >/dev/null || { echo "platform:clone failed" >> "$d/out.log"; return 99; }
  run "$d" platform:seed-fleet-nat-egress FLEET_NAT_ATTEMPTS=4 FLEET_NAT_INTERVAL=0 "$@"
}
# seed_case <id> <desc> <dir> <want rc: 0|fail> <seed runs> <line fragment> [task args...]
#   seed runs: how many times the platform seed must have been called (0, 1, ...).
seed_case() {
  local id="$1" desc="$2" d="$3" want="$4" runs="$5" line="$6" rc got
  shift 6
  seed_run "$d" "$@"; rc=$?
  got=$(grep -c '^SEED-RAN' "$d/out.log")
  if [ "$rc" = 99 ]; then
    fail "$id" "$desc" "platform:clone failed" "$d/out.log"
  elif [ "$want" = 0 ] && [ "$rc" != 0 ]; then
    fail "$id" "$desc" "rc $rc, expected 0" "$d/out.log"
  elif [ "$want" = fail ] && [ "$rc" = 0 ]; then
    fail "$id" "$desc" "rc 0, expected a failure" "$d/out.log"
  elif [ "$got" != "$runs" ]; then
    fail "$id" "$desc" "platform seed called $got time(s), expected $runs" "$d/out.log"
  elif [ -n "$line" ] && ! grep -v '^task: \[\|printf \|MISSING=' "$d/out.log" | grep -qF -- "$line"; then
    fail "$id" "$desc" "no line with \"$line\"" "$d/out.log"
  elif [ "$want" = fail ] && [ "$runs" != 0 ] && ! grep -qx '  Re-run: task platform:seed-fleet-nat-egress' "$d/out.log"; then
    fail "$id" "$desc" "no re-run hint" "$d/out.log"
  else
    pass "$id" "$desc"
  fi
}
HUB='albInboundCidrs: "203.0.113.0/24"'
# with_spoke <dir> <ns> <ip> <check> -> the dir, with a live kro spoke whose NAT
# address appears at that check.
with_spoke() { echo "$2" >> "$1/kro"; echo "$3 $4" > "$1/eip-$2"; echo "$1"; }

seed_case 14 "kind-kro-ack, no kro spoke on the hub: seed runs once, succeeds" \
  "$(mkcase kind-kro-ack main "$HUB")" 0 1 "✓ No kro spoke declared or on the hub"
seed_case 14b "kind-kro-ack, kro spoke with its NAT: seed runs once, succeeds" \
  "$(with_spoke "$(mkcase kind-kro-ack main "$HUB")" spoke-a 203.0.113.9 1)" 0 1 \
  "✓ The hub ALB allowlist holds the NAT egress IPs of every kro spoke: spoke-a"
seed_case 15 "kind-crossplane, kro spoke with its NAT: same result" \
  "$(with_spoke "$(mkcase kind-crossplane main "$HUB")" spoke-a 203.0.113.9 1)" 0 1 \
  "✓ The hub ALB allowlist holds the NAT egress IPs of every kro spoke: spoke-a"
D="$(mkcase kind-kro-ack main 'spokeAlbInboundCidrs: "203.0.113.0/24"')"
seed_case 16 "seed is skipped without albInboundCidrs" "$D" 0 0 "albInboundCidrs is not set"
if [ -f "$D/kubectl.log" ]; then fail 16b "no hub read without albInboundCidrs" "kubectl called" "$D/kubectl.log"; else pass 16b "no hub read without albInboundCidrs"; fi
D="$(mkcase kind-kro-ack main "$HUB")"; touch "$D/seed-fails"
seed_case 17 "a seed that keeps failing fails after the bounded wait, with a re-run hint" \
  "$D" fail 0 "(platform seed failed)"
if grep -q 'exit status 3' "$D/out.log"; then pass 17a "the failing platform seed was called"; else fail 17a "the failing platform seed was called" "no exit status 3" "$D/out.log"; fi
# The review case: a configured kro spoke with no NAT address yet must not succeed.
D="$(with_spoke "$(mkcase kind-kro-ack main "$HUB")" spoke-a 203.0.113.9 99)"
seed_case 17b "a kro spoke whose NAT never appears: fails after 4 checks, names it" \
  "$D" fail 1 "still lacks: spoke-a"
W=$(grep -c '^… waiting for: spoke-a' "$D/out.log")
if [ "$W" = 3 ]; then pass 17b2 "waited 3 times before the last check"; else fail 17b2 "waited 3 times before the last check" "$W waiting line(s)" "$D/out.log"; fi
# A NAT address that becomes available later, with no manual re-run.
for P in kind-kro-ack kind-crossplane; do
  D="$(with_spoke "$(mkcase "$P" main "$HUB")" spoke-a 203.0.113.9 3)"
  seed_case "17d-$P" "$P: a delayed NAT is waited for and added in the same run" "$D" 0 1 \
    "✓ The hub ALB allowlist holds the NAT egress IPs of every kro spoke: spoke-a"
  if grep -q '^\[seed-fleet-nat-egress\] fleet_nat_egress_cidrs=203.0.113.9/32$' "$D/out.log"; then
    pass "17e-$P" "$P: the delayed NAT is in the platform result"
  else
    fail "17e-$P" "$P: the delayed NAT is in the platform result" "no result line with it" "$D/out.log"
  fi
done
D="$(with_spoke "$(with_spoke "$(mkcase kind-kro-ack main "$HUB")" spoke-a 203.0.113.9 1)" spoke-b 198.51.100.7 2)"
seed_case 17f "two kro spokes, the second NAT later: succeeds once both are in" "$D" 0 1 \
  "every kro spoke: spoke-a spoke-b"
D="$(with_spoke "$(mkcase kind-kro-ack main "$HUB")" spoke-a 203.0.113.9 1)"; touch "$D/seed-drops"
seed_case 17g "a NAT missing from the platform result is not success; the seed is not re-run on the same input" \
  "$D" fail 2 "203.0.113.9/32(not-in-result)"
D="$(with_spoke "$(mkcase kind-kro-ack main "$HUB")" spoke-a 203.0.113.9 1)"; touch "$D/seed-drops"
echo 'spoke-b from2' >> "$D/kro"; echo '198.51.100.7 2' > "$D/eip-spoke-b"
seed_case 17o "a new spoke address after a not-in-result re-runs the seed" "$D" fail 3 "198.51.100.7/32(not-in-result)"
# A pivoted hub's own kro instance (fleetMember control-plane): the platform leaves its
# NAT out of fleet_nat_egress_cidrs, so it must not be waited for.
D="$(mkcase kind-kro-ack main "$HUB")"; echo 'hub control-plane' > "$D/kro"; echo '198.51.100.20 1' > "$D/eip-hub"
with_spoke "$D" spoke-a 203.0.113.9 1 >/dev/null
seed_case 17n "a pivoted hub's own instance (fleetMember control-plane) is not waited for" "$D" 0 1 \
  "✓ The hub ALB allowlist holds the NAT egress IPs of every kro spoke: spoke-a"
if grep -q '^\[seed-fleet-nat-egress\] fleet_nat_egress_cidrs=203.0.113.9/32$' "$D/out.log"; then
  pass 17n2 "the hub NAT is absent from the platform result"
else
  fail 17n2 "the hub NAT is absent from the platform result" "unexpected result line" "$D/out.log"
fi
D="$(mkcase kind-kro-ack main "$HUB")"; touch "$D/kro-fails"
seed_case 17h "a failed listing of the kro spokes is not 'no spoke'" "$D" fail 1 "could not list the kro spokes"
D="$(mkcase kind-crossplane main "$HUB")"; touch "$D/no-kro-type"
seed_case 17i "a hub without the kro type (kind-crossplane hub-only) succeeds" "$D" 0 1 "✓ No kro spoke declared or on the hub"
D="$(mkcase kind-kro-ack main "$HUB")"; echo 'spoke-old deleting' > "$D/kro"
seed_case 17j "a kro spoke being deleted is not waited for" "$D" 0 1 "✓ No kro spoke declared or on the hub"
seed_case 17k "a non-numeric FLEET_NAT_ATTEMPTS is refused" \
  "$(mkcase kind-kro-ack main "$HUB")" fail 0 "FLEET_NAT_ATTEMPTS must be a whole number" FLEET_NAT_ATTEMPTS=abc
D="$(with_spoke "$(mkcase kind-kro-ack main "$HUB")" spoke-a 203.0.113.9 1)"; touch "$D/eip-fails"
seed_case 17l "a failed read of a spoke's NAT is not success" "$D" fail 1 "spoke-a(read-failed)"
D="$(mkcase kind-kro-ack main "$HUB")"; echo spoke-a > "$D/kro"; echo '203.0.113.9 1 deleting' > "$D/eip-spoke-a"
seed_case 17m "a NAT address being released does not count" "$D" fail 1 "still lacks: spoke-a"
# The second review case: the fleet declares oap-dev, whose kro instance is on the hub only
# from check 2. The first check must not end with "No kro spoke".
D="$(mkcase kind-kro-ack main "$HUB")"; echo oap-dev > "$D/apps"
echo 'oap-dev from2' > "$D/kro"; echo '203.0.113.9 2' > "$D/eip-oap-dev"
seed_case 18a "a declared spoke on the hub only from check 2 is waited for, then its NAT" "$D" 0 1 \
  "✓ The hub ALB allowlist holds the NAT egress IPs of every kro spoke: oap-dev"
if grep -q '^… waiting for: oap-dev(not-on-hub-yet) (check 1/4' "$D/out.log" \
   && grep -q '^\[seed-fleet-nat-egress\] fleet_nat_egress_cidrs=203.0.113.9/32$' "$D/out.log"; then
  pass 18a2 "check 1 waits for the declared spoke; its NAT is in the platform result"
else
  fail 18a2 "check 1 waits for the declared spoke; its NAT is in the platform result" "no wait line or result line" "$D/out.log"
fi
D="$(mkcase kind-kro-ack main "$HUB")"; echo oap-dev > "$D/apps"
echo 'oap-dev from3' > "$D/kro"; echo '203.0.113.9 4' > "$D/eip-oap-dev"
seed_case 18b "a declared spoke late on the hub, then its NAT later still: succeeds on check 4" "$D" 0 1 \
  "every kro spoke: oap-dev"
D="$(mkcase kind-kro-ack main "$HUB")"; echo oap-dev > "$D/apps"
seed_case 18c "a declared spoke that never reaches the hub: fails after 4 checks, names it" "$D" fail 1 \
  "still lacks: oap-dev(not-on-hub-yet)"
W=$(grep -c '^… waiting for: oap-dev(not-on-hub-yet)' "$D/out.log")
if [ "$W" = 3 ]; then pass 18c2 "waited 3 times before the last check"; else fail 18c2 "waited 3 times before the last check" "$W waiting line(s)" "$D/out.log"; fi
D="$(mkcase kind-kro-ack main "$HUB")"
seed_case 18d "hub-only fleet (ApplicationSet, no declared spoke): succeeds on the first check" "$D" 0 1 \
  "✓ No kro spoke declared or on the hub"
if [ "$(cat "$D/checks")" = 1 ] && ! grep -q '^… waiting' "$D/out.log"; then pass 18d2 "hub-only: one check, no wait"; else fail 18d2 "hub-only: one check, no wait" "checks=$(cat "$D/checks")" "$D/out.log"; fi
D="$(mkcase kind-crossplane main "$HUB")"; touch "$D/no-appset" "$D/no-kro-type"
seed_case 18e "hub without clusters-kro or the kro type: succeeds on the first check" "$D" 0 1 \
  "✓ No kro spoke declared or on the hub"
D="$(mkcase kind-kro-ack main "$HUB")"; touch "$D/appset-error"
seed_case 18f "a clusters-kro generation error is not 'none declared', and is named" "$D" fail 1 \
  "ApplicationSet clusters-kro reports ErrorOccurred: repository not accessible"
D="$(mkcase kind-kro-ack main "$HUB")"; touch "$D/apps-fails"
seed_case 18g "a failed Application listing is not 'none declared'" "$D" fail 1 \
  "could not read the declared kro spokes"
D="$(with_spoke "$(mkcase kind-kro-ack main "$HUB")" spoke-a 203.0.113.9 1)"
printf 'spoke-a\nhub\nspoke-old deleting\nspoke-x other\n' > "$D/apps"
seed_case 18h "the hub's own name, a deleting and a foreign Application are not waited for" "$D" 0 1 \
  "every kro spoke: spoke-a"
# Pre-review C1 (R1/R2): clusters-kro never deletes an Application, so a removed spoke
# leaves one behind that renders no instance. It must not be waited for.
D="$(with_spoke "$(mkcase kind-kro-ack main "$HUB")" spoke-a 203.0.113.9 1)"
printf 'spoke-a\nspoke-gone stale\n' > "$D/apps"
seed_case 18j "R1: the leftover Application of a removed spoke is not waited for" "$D" 0 1 \
  "every kro spoke: spoke-a"
D="$(mkcase kind-kro-ack main "$HUB")"; echo 'spoke-gone stale' > "$D/apps"
seed_case 18k "R2: hub-only after removing the last spoke (leftover Application) succeeds" "$D" 0 1 \
  "✓ No kro spoke declared or on the hub"
if [ "$(cat "$D/checks")" = 1 ]; then pass 18k2 "R2: one check"; else fail 18k2 "R2: one check" "checks=$(cat "$D/checks")" "$D/out.log"; fi
# An Application not compared yet, or that Argo CD cannot compare, is still a declaration.
D="$(mkcase kind-kro-ack main "$HUB")"; echo 'oap-dev pending' > "$D/apps"
echo 'oap-dev from2' > "$D/kro"; echo '203.0.113.9 2' > "$D/eip-oap-dev"
seed_case 18l "an Application not compared yet is waited for" "$D" 0 1 "every kro spoke: oap-dev"
D="$(mkcase kind-kro-ack main "$HUB")"; echo 'oap-dev compare-error' > "$D/apps"
seed_case 18m "an Application with a ComparisonError is waited for, then named as such" "$D" fail 1 \
  "still lacks: oap-dev(app-comparison-error: rpc error)"
if grep -qx '  (clusters-kro never deletes an Application): delete it (deletion runbook step 2, argocd app delete clusters-kro-oap-dev).' "$D/out.log"; then
  pass 18m2 "the ComparisonError failure says how to clear a leftover"
else
  fail 18m2 "the ComparisonError failure says how to clear a leftover" "no hint line" "$D/out.log"
fi
# Pre-review r2 P1: a removed spoke's leftover Application that Argo CD cannot compare
# (frozen revision). Still waited for (it could be a new spoke), but named apart.
D="$(with_spoke "$(mkcase kind-kro-ack main "$HUB")" spoke-a 203.0.113.9 1)"
printf 'spoke-a\nspoke-gone compare-error\n' > "$D/apps"
seed_case 18o "P1: a leftover Application in ComparisonError is named, not reported as not-on-hub-yet" "$D" fail 1 \
  "still lacks: spoke-gone(app-comparison-error: rpc error)"
if grep -q 'spoke-gone(not-on-hub-yet)' "$D/out.log"; then fail 18o2 "P1: never reported as not-on-hub-yet" "not-on-hub-yet printed" "$D/out.log"; else pass 18o2 "P1: never reported as not-on-hub-yet"; fi
# Leftovers in other states, and a resource of another kind: not declarations.
D="$(with_spoke "$(mkcase kind-kro-ack main "$HUB")" spoke-a 203.0.113.9 1)"
printf 'spoke-a\ngone-a stale-outofsync\ngone-b stale-other-kind\n' > "$D/apps"
seed_case 18n "an OutOfSync leftover and one with only another kind are not waited for" "$D" 0 1 \
  "every kro spoke: spoke-a"
# An Application list that cannot be parsed is named, not an empty reason.
D="$(mkcase kind-kro-ack main "$HUB")"; echo 'bad"name' > "$D/apps"
seed_case 18p "an unparsable Application list fails with a reason" "$D" fail 1 \
  "could not parse the Applications of clusters-kro"
# Exact names: a declared oap is not taken as present when only oap-dev is on the hub.
D="$(with_spoke "$(mkcase kind-kro-ack main "$HUB")" oap-dev 203.0.113.9 1)"
printf 'oap\noap-dev\n' > "$D/apps"
seed_case 18i "spoke names that prefix each other are matched exactly" "$D" fail 1 \
  "still lacks: oap(not-on-hub-yet)"
D="$(mkcase kind-kro-ack main "albInboundCidrs: \"203.0.113.0/24'; echo INJECTED; '\"")"
seed_run "$D" >/dev/null
if grep -qx 'INJECTED' "$D/out.log"; then
  fail 17c "a quote in a value does not run in the seed task" "INJECTED printed" "$D/out.log"
else
  pass 17c "a quote in a value does not run in the seed task"
fi

# ------------------------------------------------------------ install wiring
for T in install upgrade; do
  LAST="$( (cd "$(mkcase kind-kro-ack main)" && task --summary "$T") | grep '^ - ' | tail -1)"
  if [ "$LAST" = " - Task: platform:seed-fleet-nat-egress" ]; then
    pass "$T" "$T runs platform:seed-fleet-nat-egress last"
  else
    fail "$T" "$T runs platform:seed-fleet-nat-egress last" "last command is \"$LAST\""
  fi
done

echo
[ "$FAILS" -eq 0 ] && echo "all cases passed" || echo "$FAILS case(s) failed"
exit "$FAILS"
