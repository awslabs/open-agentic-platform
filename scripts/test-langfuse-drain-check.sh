#!/usr/bin/env bash
# gitops/DEPLOYMENT.md, "Events in flight at the switch": the queue-drain check
# an operator runs in the Redis pod before switching blob storage. Tested
# against a stubbed redis-cli. PASS/FAIL per check; exit code = number of
# failed checks.
#
# WHY THIS EXISTS. The check reports `pending=0`, which is the operator's signal
# that switching loses no event. An earlier text summed the counters with shell
# arithmetic, where an empty value counts as 0: when key discovery worked but
# every counter read failed (redis-cli printing nothing, or an error), it printed
# `pending=0` and exited 0. A drain must be reported only from a numeric result
# for every read. Likewise a key scan that printed one queue and then failed
# was piped into cut/sort with its exit status lost, so the check counted only
# the queues found before the failure and could print `pending=0`.
#
# The snippet is taken verbatim from DEPLOYMENT.md (the body of its `sh -c '...'`),
# so this tests the shipped text, not a copy. It runs under `sh`.
#
# Fully offline: no cluster and no Redis.
#
# usage: scripts/test-langfuse-drain-check.sh
#        DOC=<path> scripts/test-langfuse-drain-check.sh   # test another revision
# Requires: python3.
set -uo pipefail

command -v python3 >/dev/null || { printf 'missing: python3\n' >&2; exit 127; }

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DOC="${DOC:-$ROOT/gitops/DEPLOYMENT.md}"
[ -f "$DOC" ] || { printf 'doc not found: %s\n' "$DOC" >&2; exit 127; }

WORK=$(mktemp -d)
trap 'rm -rf -- "$WORK"' EXIT

# The body of the one `sh -c '...'` that scans bull:*ingestion-queue*.
python3 - "$DOC" >"$WORK/check.sh" <<'PY' || { printf 'drain snippet not found in %s\n' "$DOC" >&2; exit 127; }
import re, sys
text = open(sys.argv[1]).read()
m = [b for b in re.findall(r"sh -c '(.*?)'\n", text, re.S) if "ingestion-queue" in b]
if len(m) != 1:
    sys.exit(1)
sys.stdout.write(m[0])
PY

# Stub redis-cli. R_SCAN: keys (one per line) printed for --scan, or empty.
# R_MODE for every llen/zcard: ok (R_VAL), empty (exit 0, no output),
# fail (stderr + exit 1, as on a refused connection), werr (an error reply on
# stdout, exit 0), and one-fail (only bull:q2:delayed fails).
mkdir -p "$WORK/bin"
cat >"$WORK/bin/redis-cli" <<'STUB'
#!/bin/sh
if [ "$1" = "--scan" ]; then
  printf '%s' "${R_SCAN:-}"
  # R_SCAN_FAIL=1: the scan prints what it found so far, then fails (a dropped
  # connection mid-scan), so discovery is partial.
  if [ -n "${R_SCAN_FAIL:-}" ]; then echo "Error: Connection reset by peer" >&2; exit 1; fi
  exit 0
fi
case "${R_MODE:-ok}" in
  ok)       printf '%s\n' "${R_VAL:-0}" ;;
  empty)    : ;;
  fail)     echo "Could not connect to Redis at 127.0.0.1:6379: Connection refused" >&2; exit 1 ;;
  werr)     echo "WRONGTYPE Operation against a key holding the wrong kind of value" ;;
  one-fail) if [ "$2" = "bull:q2:delayed" ]; then echo "Could not connect" >&2; exit 1; fi
            printf '%s\n' "${R_VAL:-0}" ;;
esac
STUB
chmod +x "$WORK/bin/redis-cli"

KEYS='bull:q1:wait
bull:q1:meta
bull:q2:delayed
'
FAILS=0
pass() { printf 'PASS  %s\n' "$1"; }
fail() { printf 'FAIL  %s\n      %s\n' "$1" "$2"; FAILS=$((FAILS+1)); }

# run <label> <want-exit: 0|nonzero> <want-pending: N|none> [want-text]  (env: R_*)
run() {
  local out rc got
  out=$(PATH="$WORK/bin:$PATH" sh -c "$(cat "$WORK/check.sh")" 2>&1); rc=$?
  got=$(printf '%s\n' "$out" | sed -n 's/^pending=//p')
  if [ "$2" = 0 ] && [ "$rc" -ne 0 ]; then fail "$1" "exit $rc, want 0: $out"; return; fi
  if [ "$2" = nonzero ] && [ "$rc" -eq 0 ]; then fail "$1" "exit 0, want non-zero: $out"; return; fi
  if [ "$3" = none ]; then
    [ -z "$got" ] || { fail "$1" "reported pending=$got, want no pending line"; return; }
  else
    [ "$got" = "$3" ] || { fail "$1" "pending=$got, want $3"; return; }
  fi
  if [ -n "${4:-}" ]; then
    case "$out" in *"$4"*) ;; *) fail "$1" "output lacks '$4': $out"; return ;; esac
  fi
  pass "$1"
}

R_SCAN="$KEYS" R_MODE=ok R_VAL=0  run 'every counter reads 0'        0 0
R_SCAN="$KEYS" R_MODE=ok R_VAL=2  run 'every counter reads 2'        0 20
R_SCAN=''      R_MODE=ok R_VAL=0  run 'no queue keys found'          nonzero none 'no ingestion queue keys found'
R_SCAN="$KEYS" R_MODE=empty       run 'every read prints nothing'    nonzero none 'NOT drained'
R_SCAN="$KEYS" R_MODE=fail        run 'every read fails'             nonzero none 'NOT drained'
R_SCAN="$KEYS" R_MODE=werr        run 'every read is an error reply' nonzero none 'NOT drained'
R_SCAN="$KEYS" R_MODE=one-fail R_VAL=0 run 'one read fails, rest 0'  nonzero none 'NOT drained'
R_SCAN='bull:q1:wait
' R_SCAN_FAIL=1 R_MODE=ok R_VAL=0 run 'scan finds one queue, then fails' nonzero none 'key scan failed'
R_SCAN='' R_SCAN_FAIL=1 R_MODE=ok R_VAL=0 run 'scan fails, finds nothing' nonzero none 'key scan failed'

printf '\n%d failed\n' "$FAILS"
exit "$FAILS"
