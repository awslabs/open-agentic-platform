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
#   K_CR       number of labelled Bucket CRs (0, 1 or 2)
#   K_CR_NS    namespace of the (first) Bucket CR            (default langfuse)
#   K_POLICY   its services.k8s.aws/deletion-policy          (default delete)
#   K_DELETING its deletionTimestamp ("" = not being deleted)
#   K_REGION   its services.k8s.aws/region annotation        (default eu-west-1)
#   K_DEP      running | half-running | half | gone | error, in K_DEP_NS only
#   K_DEP_NS   the namespace where langfuse actually runs    (default langfuse)
#   K_PODS     langfuse pods left in K_DEP_NS                (default 0)
#   OBJECTS    number of object versions in the bucket at the start
#   STATE      file holding the live object count (the stub "bucket")
#   CALLS      file the aws stub appends one line per call to
BIN="$WORK/bin"
mkdir -p "$BIN"

cat >"$BIN/kubectl" <<'STUB'
#!/usr/bin/env bash
args=" $* "
ns=""; prev=""
for a in "$@"; do [ "$prev" = -n ] && ns="$a"; prev="$a"; done
depns="${K_DEP_NS:-langfuse}"
case "$args" in
  *" get buckets.s3.services.k8s.aws "*)
    n="${K_CR:-0}"
    row() { printf '%s\t%s\t%s\t%s\t%s\n' "$1" "$2" "${K_DELETING-2026-01-01T00:00:00Z}" "${K_POLICY:-delete}" "${K_REGION-eu-west-1}"; }
    [ "$n" -ge 1 ] && row "${K_CR_NS:-langfuse}" peeks-hub-langfuse-events
    [ "$n" -ge 2 ] && row other-ns other-hub-langfuse-events
    exit 0 ;;
  *" get pods "*)
    # No seq: BSD `seq 1 0` prints 1 and 0, so a zero pod count listed two pods on macOS.
    i=1; [ "$ns" = "$depns" ] && while [ "$i" -le "${K_PODS:-0}" ]; do printf 'langfuse-%s\n' "$i"; i=$((i+1)); done
    exit 0 ;;
  *" get deployment "*)
    ignore=0; case "$args" in *" --ignore-not-found "*) ignore=1 ;; esac
    notfound() { # what real kubectl does for each missing name without the flag
      for n in "$@"; do
        printf 'Error from server (NotFound): deployments.apps "%s" not found\n' "$n" >&2
      done
      exit 1
    }
    dep="${K_DEP:-}"
    [ "$ns" = "$depns" ] || { [ "$dep" = error ] || dep=gone; }
    case "$dep" in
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
prev=""; for a in "$@"; do [ "$prev" = --region ] && printf 'region=%s\n' "$a" >>"$CALLS"; prev="$a"; done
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

case_empties() { # case_empties <runner> <label>  (K_CR/K_DEP already exported)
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
  export K_CR=1 K_DEP_NS=langfuse K_CR_NS=langfuse K_PODS=0
  K_DEP=gone;         export K_DEP; case_empties "$r" 'deployments gone'
  K_DEP=half;         export K_DEP; case_empties "$r" 'one deployment left at 0'
  K_DEP=running;      export K_DEP; case_refuses "$r" 'deployments running' 'still running in langfuse (2 replica'
  K_DEP=half-running; export K_DEP; case_refuses "$r" 'one deployment left running' 'still running in langfuse (1 replica'
  K_DEP=error;        export K_DEP; case_refuses "$r" 'kubectl error stays visible' 'Unable to connect'
  # Pods outliving their Deployments still count as writers.
  K_DEP=gone K_PODS=1; export K_DEP K_PODS; case_refuses "$r" 'pod left, deployments gone' '1 pod(s)'
  export K_PODS=0

  # The namespace is the Bucket CR's own. langfuse runs in team-b, whose CR is the
  # only one; the writer check must look there, not at some other namespace.
  K_CR_NS=team-b K_DEP_NS=team-b K_DEP=running; export K_CR_NS K_DEP_NS K_DEP
  case_refuses "$r" 'writers checked in the CR namespace' 'still running in team-b'
  export K_CR_NS=langfuse K_DEP_NS=langfuse K_DEP=gone

  # Which CR: exactly one, delete policy, in deletion. Anything else refuses.
  K_CR=0;                export K_CR;      case_refuses "$r" 'no Bucket CR'           'found 0'
  K_CR=2;                export K_CR;      case_refuses "$r" 'two Bucket CRs'         'found 2'
  K_CR=1 K_POLICY=retain; export K_CR K_POLICY; case_refuses "$r" 'retain policy'     'not a delete-policy Bucket'
  export K_POLICY=delete
  K_DELETING=;           export K_DELETING; case_refuses "$r" 'CR not being deleted'  'not a delete-policy Bucket'
  unset K_DELETING
  K_REGION=;             export K_REGION;  case_refuses "$r" 'no region annotation'   'missing its namespace'
  unset K_REGION

  # The Region comes from the CR, not from the Taskfile's AWS_REGION (eu-west-1).
  K_REGION=us-east-2; export K_REGION
  run "$r" yes
  if [ "$RC" -eq 0 ] && grep -q '^region=us-east-2$' "$CALLS" && ! grep -q '^region=eu-west-1$' "$CALLS"; then
    pass "$r/region from the Bucket CR"
  else fail "$r/region from the Bucket CR" "rc=$RC; regions: $(grep '^region=' "$CALLS" | sort -u | tr '\n' ' ')"; fi
  unset K_REGION

  # The prompt, without CONFIRM: it must not claim the task scales anything.
  K_DEP=gone; export K_DEP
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

# $REGION is a shell variable this task reads from the Bucket CR. A task that
# does not assign REGION= itself must not read it: there it would expand to an
# empty string and the aws call would fall back to whatever region the profile
# carries. A global {{.AWS_REGION}} -> "$REGION" replace once did exactly that.
# Every spelling counts ($REGION, "$REGION", ${REGION}). Tasks that assign
# REGION= themselves (spokes:install) are exempt.
LEAKS=""
# shellcheck disable=SC2016  # the patterns match $REGION literally, on purpose
while IFS= read -r t; do
  [ "$t" = "langfuse:empty-blob-store" ] && continue
  BODY=$(yq ".tasks[\"$t\"]" "$TASKFILE")
  grep -qE '(^|[^A-Za-z0-9_])REGION=' <<<"$BODY" && continue
  if grep -qE '\$(REGION([^A-Za-z0-9_]|$)|\{REGION\})' <<<"$BODY"; then LEAKS="$LEAKS $t"; fi
done < <(yq -r '.tasks | keys | .[]' "$TASKFILE")
# shellcheck disable=SC2016
if [ -z "$LEAKS" ]; then pass 'Taskfile/$REGION read only by tasks that assign it'
else fail 'Taskfile/$REGION read only by tasks that assign it' "found in:$LEAKS"; fi

printf '\n%s failed check(s)\n' "$FAILED"
exit "$FAILED"
