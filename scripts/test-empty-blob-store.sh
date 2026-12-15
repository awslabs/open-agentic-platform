#!/usr/bin/env bash
# Taskfile langfuse:empty-blob-store: its refusal logic and its emptying loop,
# against stubbed kubectl and aws.
# PASS/FAIL per check; exit code = number of failed checks.
#
# WHY THIS EXISTS. Every defect this task has shipped was in shell semantics that
# reading the diff did not reveal, and each was found only by running it:
#   - a JMESPath applied to the response ROOT, so the loop broke on its first
#     pass and the task reported success having deleted nothing;
#   - `length(a) + length(b)`, which JMESPath rejects, so every run that deleted
#     anything exited 252 after the objects were gone;
#   - a writer check that died silently under `set -euo pipefail` once the
#     Deployments had been deleted by hand (the preserveResourcesOnDeletion: true
#     path): `kubectl get deployment a b` exits 1 on NotFound, and its stderr was
#     redirected away.
# The stubs model real kubectl on that last point: without --ignore-not-found a
# missing Deployment prints NotFound on stderr and exits 1, exactly as observed
# against a live API server.
#
# The task script is taken verbatim from Taskfile.yml, so this tests the shipped
# text, not a copy. It runs under bash and, when go-task is installed, under
# go-task too, whose shell interpreter (mvdan/sh) is not bash.
#
# Fully offline: no cluster and no AWS call.
#
# usage: scripts/test-empty-blob-store.sh
#        TASKFILE=<path> scripts/test-empty-blob-store.sh   # test another revision
# Requires: yq (mikefarah v4), python3.
set -uo pipefail

for t in yq python3; do
  command -v "$t" >/dev/null || { printf 'missing: %s\n' "$t" >&2; exit 127; }
done

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TASKFILE="${TASKFILE:-$ROOT/Taskfile.yml}"
[ -f "$TASKFILE" ] || { printf 'Taskfile not found: %s\n' "$TASKFILE" >&2; exit 127; }

WORK=$(mktemp -d)
trap 'rm -rf -- "$WORK"' EXIT

SCRIPT=$(yq -r '.tasks["langfuse:empty-blob-store"].cmds[0]' "$TASKFILE")
if [ -z "$SCRIPT" ] || [ "$SCRIPT" = null ]; then
  printf 'task langfuse:empty-blob-store not found in %s\n' "$TASKFILE" >&2; exit 127
fi

FAILED=0
pass() { printf '  PASS  %s\n' "$1"; }
fail() { printf '  FAIL  %s\n' "$1"; printf '        %s\n' "$2"; FAILED=$(( FAILED + 1 )); }

# --- stubs --------------------------------------------------------------------
# Driven by environment variables so each case states its world explicitly:
#   K_CR       non-empty = the ACK Bucket CR is present
#   K_NS       namespace holding langfuse-config ("" = already pruned)
#   K_DEP      running | half-running | half | gone | error
#   OBJECTS    number of object versions in the bucket at the start
#   STATE      file holding the live object count (the stub "bucket")
#   CALLS      file the aws stub appends one line per call to
BIN="$WORK/bin"
mkdir -p "$BIN"

cat >"$BIN/kubectl" <<'STUB'
#!/usr/bin/env bash
args=" $* "
case "$args" in
  *" get buckets.s3.services.k8s.aws "*)
    # K_CR=1: the CR is stuck in deletion (the cascade path). Otherwise it is
    # absent and the task falls back to langfuse-config.
    [ -n "${K_CR:-}" ] && printf 'peeks-hub-langfuse-events\n'; exit 0 ;;
  *" get configmap langfuse-config "*)
    printf 'peeks-hub-langfuse-events' ; exit 0 ;;
  *" get configmap "*)
    [ -n "${K_NS:-}" ] && printf '%s\n' "$K_NS"; exit 0 ;;
  *" get deployment "*)
    ignore=0; case "$args" in *" --ignore-not-found "*) ignore=1 ;; esac
    notfound() { # what real kubectl does for each missing name without the flag
      for n in "$@"; do
        printf 'Error from server (NotFound): deployments.apps "%s" not found\n' "$n" >&2
      done
      exit 1
    }
    case "${K_DEP:-}" in
      running)      printf '1\n1\n' ;;
      half-running) [ "$ignore" = 1 ] || { printf '1\n'; notfound langfuse-worker; }; printf '1\n' ;;
      half)         [ "$ignore" = 1 ] || { printf '0\n'; notfound langfuse-worker; }; printf '0\n' ;;
      gone)         [ "$ignore" = 1 ] || notfound langfuse langfuse-worker ;;
      error)        printf 'Unable to connect to the server: dial tcp: i/o timeout\n' >&2; exit 1 ;;
      *)            printf 'stub: unknown K_DEP=%s\n' "${K_DEP:-}" >&2; exit 99 ;;
    esac
    exit 0 ;;
esac
printf 'stub kubectl: unhandled: %s\n' "$*" >&2
exit 98
STUB

cat >"$BIN/aws" <<'STUB'
#!/usr/bin/env bash
op="$2"
printf '%s\n' "$op" >>"$CALLS"
n=$(cat "$STATE")
query=""
prev=""
for a in "$@"; do [ "$prev" = --query ] && query="$a"; prev="$a"; done
case "$op" in
  list-object-versions)
    case "$query" in
      *"versions:"*) printf '{"versions": %s, "markers": 0, "bytes": %s}\n' "$n" "$(( n * 10 ))" ;;
      *Objects*)     python3 -c 'import json,sys; n=min(int(sys.argv[1]),1000); print(json.dumps({"Objects":[{"Key":"k%d"%i,"VersionId":"v%d"%i} for i in range(n)]}))' "$n" ;;
      *length*)      printf '%s\n' "$n" ;;
      *)             printf 'stub aws: unknown query %s\n' "$query" >&2; exit 98 ;;
    esac ;;
  delete-objects)
    got=$(python3 -c 'import json,sys; print(len(json.load(sys.stdin)["Objects"]))')
    printf '%s' "$(( n - got ))" >"$STATE"
    printf '{"Deleted": []}\n' ;;
  *) printf 'stub aws: unhandled: %s\n' "$*" >&2; exit 98 ;;
esac
STUB
chmod +x "$BIN/kubectl" "$BIN/aws"

# --- runners ------------------------------------------------------------------
# bash: render the four go-task variables the way go-task would.
render() { # render <confirm>
  printf '%s' "$SCRIPT" | sed \
    -e 's/{{\.HUB_CLUSTER_NAME}}/test-hub/g' \
    -e 's/{{\.AWS_REGION}}/eu-west-1/g' \
    -e 's/{{\.AWS_PROFILE}}/test/g' \
    -e "s/{{\.CONFIRM}}/$1/g"
}
render CONFIRM >"$WORK/probe.sh"
if grep -q '{{' "$WORK/probe.sh"; then
  printf 'the task uses a template variable this test does not render:\n' >&2
  grep -o '{{[^}]*}}' "$WORK/probe.sh" | sort -u >&2
  exit 127
fi

# go-task: the same cmd, in a Taskfile of its own (the real task's deps would
# need a cluster). Values are passed as CLI vars, as an operator would.
GOTASK=$(command -v task || true)
if [ -n "$GOTASK" ]; then
  SCRIPT="$SCRIPT" yq -n '.version = "3" | .tasks.e.cmds = [strenv(SCRIPT)]' >"$WORK/Taskfile.yml"
fi

run() { # run <runner> <confirm> -> sets RC, OUT (stdout+stderr)
  local runner="$1" confirm="$2"
  printf '%s' "$OBJECTS" >"$STATE"; : >"$CALLS"
  if [ "$runner" = bash ]; then
    render "$confirm" >"$WORK/run.sh"
    OUT=$(PATH="$BIN:$PATH" bash "$WORK/run.sh" 2>&1); RC=$?
  else
    OUT=$(cd "$WORK" && PATH="$BIN:$PATH" "$GOTASK" e HUB_CLUSTER_NAME=test-hub \
      AWS_REGION=eu-west-1 AWS_PROFILE=test CONFIRM="$confirm" 2>&1); RC=$?
  fi
}

deletes() { grep -c '^delete-objects$' "$CALLS" || true; }

export STATE="$WORK/state" CALLS="$WORK/calls"

case_empties() { # case_empties <runner> <label>  (K_NS/K_DEP already exported)
  local r="$1" label="$2"
  run "$r" yes
  if [ "$RC" -ne 0 ]; then fail "$r/$label: exits 0" "rc=$RC; last: $(printf '%s' "$OUT" | tail -1)"; return; fi
  pass "$r/$label: exits 0"
  if [ "$(cat "$STATE")" = 0 ]; then pass "$r/$label: bucket emptied"
  else fail "$r/$label: bucket emptied" "$(cat "$STATE") object(s) left"; fi
  if grep -q 'is empty (verified)' <<<"$OUT"; then pass "$r/$label: reports verified empty"
  else fail "$r/$label: reports verified empty" "$(printf '%s' "$OUT" | tail -1)"; fi
}

case_refuses() { # case_refuses <runner> <label> <expected-message>
  local r="$1" label="$2" msg="$3"
  run "$r" yes
  if [ "$RC" -ne 0 ]; then pass "$r/$label: exits non-zero"
  else fail "$r/$label: exits non-zero" "rc=0"; fi
  if grep -q -- "$msg" <<<"$OUT"; then pass "$r/$label: says why"
  else fail "$r/$label: says why" "missing: $msg; last: $(printf '%s' "$OUT" | tail -1)"; fi
  if [ "$(deletes)" = 0 ] && [ "$(cat "$STATE")" = "$OBJECTS" ]; then pass "$r/$label: deletes nothing"
  else fail "$r/$label: deletes nothing" "$(deletes) delete call(s), $(cat "$STATE") left"; fi
}

RUNNERS="bash"
[ -n "$GOTASK" ] && RUNNERS="bash go-task"
[ -z "$GOTASK" ] && printf '(go-task not installed: bash runs only)\n'

for r in $RUNNERS; do
  printf '%s\n' "$r"
  export OBJECTS=2500

  # Writer check: the three states of the Deployments, plus a real kubectl error.
  K_NS=langfuse K_DEP=gone;         export K_NS K_DEP; case_empties "$r" 'deployments gone'
  K_NS=langfuse K_DEP=half;         export K_NS K_DEP; case_empties "$r" 'one deployment left at 0'
  K_NS=langfuse K_DEP=running;      export K_NS K_DEP; case_refuses "$r" 'deployments running' 'still running in langfuse (2 replica'
  K_NS=langfuse K_DEP=half-running; export K_NS K_DEP; case_refuses "$r" 'one deployment left running' 'still running in langfuse (1 replica'
  K_NS=langfuse K_DEP=error;        export K_NS K_DEP; case_refuses "$r" 'kubectl error stays visible' 'Unable to connect'
  K_NS='' K_DEP=error K_CR=1; export K_NS K_DEP K_CR; case_empties "$r" 'cascade: only the Bucket CR left'
  K_CR=; export K_CR

  # The prompt, without CONFIRM: it must not claim the task scales anything.
  K_NS=langfuse K_DEP=gone; export K_NS K_DEP
  run "$r" no
  if [ "$RC" -ne 0 ] && grep -q 'refuses to run' <<<"$OUT" && ! grep -qi 'scales' <<<"$OUT" \
     && [ "$(deletes)" = 0 ]; then pass "$r/no CONFIRM: honest prompt, nothing deleted"
  else fail "$r/no CONFIRM: honest prompt, nothing deleted" "rc=$RC; $(printf '%s' "$OUT" | grep -i 'This ' | head -1)"; fi

  # Already empty: succeeds before even asking.
  export OBJECTS=0
  run "$r" no
  if [ "$RC" -eq 0 ] && grep -q 'already empty' <<<"$OUT"; then pass "$r/already empty: exits 0"
  else fail "$r/already empty: exits 0" "rc=$RC; $(printf '%s' "$OUT" | tail -1)"; fi
done

printf '\n%s failed check(s)\n' "$FAILED"
exit "$FAILED"
