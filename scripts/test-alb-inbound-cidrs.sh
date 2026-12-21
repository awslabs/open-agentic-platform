#!/usr/bin/env bash
# albInboundCidrs / spokeAlbInboundCidrs: fail fast and spoke NAT seed. PASS/FAIL
# per case; exit code = number of failed cases.
#
# A source-IP allowlist is a security setting, so platform:configure must stop
# with an error, before it writes the platform config, on every combination the
# platform would ignore. platform:seed-fleet-nat-egress (run at the end of
# install and upgrade) must call the platform's seed only when albInboundCidrs is
# set, and must not stop the install when that seed fails.
#
# Each case copies the Taskfile.yml next to this folder (scripts/..) into a
# fresh temp folder with its own config.local.yaml, points platform.repo at a
# local bare repo built here, and runs the real task targets. The fake platform
# has a config.schema.json (branch main has both keys, branch old has neither)
# and a Taskfile whose seed task prints a marker and a fleet_nat_egress_cidrs
# line like the real one (<none> when the case's folder holds seed-none), or
# fails when the folder holds seed-fails. Fully offline. Never touches the repo's
# own .platform/.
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
      - V=203.0.113.9/32; [ ! -f ../seed-none ] || V='<none>'; echo "[seed-fleet-nat-egress] fleet_nat_egress_cidrs=$V"
      # echoed as command text (this fake is not silent): only the result line may count
      - "true 'fleet_nat_egress_cidrs=<none>'"
  kind-crossplane:secrets-manager:seed-fleet-nat-egress:
    cmds:
      - '[ ! -f ../seed-fails ] || exit 3'
      - echo SEED-RAN kind-crossplane
EOF
echo '{"properties":{"domain":{"type":"string"}}}' > "$SRC/config.schema.json"
git -C "$SRC" add -A && git -C "$SRC" commit --quiet -m old
git -C "$SRC" checkout --quiet -b main
echo '{"properties":{"domain":{"type":"string"},"albInboundCidrs":{},"spokeAlbInboundCidrs":{}}}' \
  > "$SRC/config.schema.json"
git -C "$SRC" commit --quiet -am main
git -C "$SRC" push --quiet "$UPSTREAM" old main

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
# seed_case <id> <desc> <dir> <want: ran|skipped> [seed-fails]
seed_case() {
  local id="$1" desc="$2" d="$3" want="$4"
  case "${5:-}" in seed-fails|seed-none) touch "$d/$5" ;; esac
  if ! run "$d" platform:clone >/dev/null; then
    fail "$id" "$desc" "platform:clone failed" "$d/out.log"
    return
  fi
  if ! run "$d" platform:seed-fleet-nat-egress; then
    fail "$id" "$desc" "rc != 0 (must never stop the install)" "$d/out.log"
  elif [ "$want" = ran ] && ! grep -q '^SEED-RAN' "$d/out.log"; then
    fail "$id" "$desc" "platform seed not called" "$d/out.log"
  elif [ "$want" = ran ] && ! grep -q "^${6:-✓ Platform spoke NAT seed ran}" "$d/out.log"; then
    fail "$id" "$desc" "no line \"${6:-✓ Platform spoke NAT seed ran}\"" "$d/out.log"
  elif [ "$want" = ran ] && [ -z "${6:-}" ] && grep -q '^⚠' "$d/out.log"; then
    fail "$id" "$desc" "warning printed after a seed that found a NAT" "$d/out.log"
  elif [ "$want" = skipped ] && grep -q 'SEED-RAN\|exit status 3' "$d/out.log"; then
    fail "$id" "$desc" "platform seed called" "$d/out.log"
  elif [ "${5:-}" = seed-fails ] && ! grep -q 'exit status 3' "$d/out.log"; then
    fail "$id" "$desc" "platform seed not called" "$d/out.log"
  elif [ "${5:-}" = seed-fails ] && ! grep -qx '  Re-run: task platform:seed-fleet-nat-egress' "$d/out.log"; then
    fail "$id" "$desc" "no re-run hint after a failed seed" "$d/out.log"
  else
    pass "$id" "$desc"
  fi
}
seed_case 14 "seed runs on kind-kro-ack with albInboundCidrs" \
  "$(mkcase kind-kro-ack main 'albInboundCidrs: "203.0.113.0/24"')" ran
seed_case 15 "seed runs on kind-crossplane with albInboundCidrs" \
  "$(mkcase kind-crossplane main 'albInboundCidrs: "203.0.113.0/24"')" ran
seed_case 16 "seed is skipped without albInboundCidrs" \
  "$(mkcase kind-kro-ack main 'spokeAlbInboundCidrs: "203.0.113.0/24"')" skipped
seed_case 17 "a failing seed warns and does not stop the install" \
  "$(mkcase kind-kro-ack main 'albInboundCidrs: "203.0.113.0/24"')" failed seed-fails
seed_case 17b "a seed that finds no spoke NAT says so instead of 'added'" \
  "$(mkcase kind-kro-ack main 'albInboundCidrs: "203.0.113.0/24"')" ran seed-none "⚠ The platform found no spoke NAT egress IP"
D="$(mkcase kind-kro-ack main "albInboundCidrs: \"203.0.113.0/24'; echo INJECTED; '\"")"
if run "$D" platform:seed-fleet-nat-egress && grep -qx 'INJECTED' "$D/out.log"; then
  fail 17c "a quote in a value does not run in the seed task" "INJECTED printed" "$D/out.log"
elif grep -qx 'INJECTED' "$D/out.log"; then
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
