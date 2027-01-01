#!/usr/bin/env bash
# platform:clone: ref resolution. PASS/FAIL per case; exit code = number of
# failed cases.
#
# config.yaml says platform.ref is a "branch or tag" and advises pinning a tag
# for reproducibility. platform:clone has two paths: a first `git clone
# --branch <ref>`, and an update path once .platform/.git exists. A first
# `task platform:install` takes BOTH, because platform:clone runs as a cmd and
# again as the dep of platform:configure. So the update path must resolve every
# ref the first clone accepts, and resolve it to the same commit.
#
# Each case copies the Taskfile.yml next to this folder (scripts/..) into a
# fresh temp folder with its own config.local.yaml, points platform.repo at a
# local bare repo built here, and runs the real task targets. The fake platform
# repo has a Taskfile whose `install` task only prints "platform installed".
# Fully offline. Never touches the repo's own .platform/.
#
# Cases:
#   1  lightweight tag, first `task platform:install`; HEAD is the tag commit
#   2  the same clone, `task platform:clone` again; HEAD is still the tag commit
#   3  annotated tag, first install; HEAD is the peeled commit
#   4  a name that is both a branch and a tag; re-run keeps the commit that
#      `git clone --branch` picked (the branch)
#   5  branch, first install, then upstream moves; re-run follows the new tip
#
# usage: scripts/test-platform-clone.sh
# Requires: task, yq, git.
set -uo pipefail

for t in task yq git; do
  command -v "$t" >/dev/null || { echo "missing: $t" >&2; exit 1; }
done

TASKFILE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/Taskfile.yml"
[ -f "$TASKFILE" ] || { echo "missing: $TASKFILE" >&2; exit 1; }

WORK="$(mktemp -d "${TMPDIR:-/tmp}/test-platform-clone.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
FAILS=0

# Keep git independent of the caller's config, and give it a test identity.
export GIT_CONFIG_GLOBAL=/dev/null
export GIT_CONFIG_NOSYSTEM=1
export GIT_ADVICE=0   # no detached-HEAD hint in the task output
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
git init --quiet -b main "$SRC"
cat > "$SRC/Taskfile.yml" <<'EOF'
version: '3'
tasks:
  install:
    cmds:
      - echo platform installed
EOF
commit() { # commit <label> -> prints the new commit id
  echo "$1" > "$SRC/marker.txt"
  git -C "$SRC" add -A
  git -C "$SRC" commit --quiet -m "$1"
  git -C "$SRC" rev-parse HEAD
}
C1="$(commit one)"
git -C "$SRC" tag -a v0.9.0 -m "annotated v0.9.0"   # annotated tag -> C1
git -C "$SRC" branch both                           # branch `both`  -> C1
C2="$(commit two)"
git -C "$SRC" tag v1.0.0                            # lightweight tag -> C2
git -C "$SRC" tag both                              # tag `both`     -> C2
C3="$(commit three)"                                # main           -> C3
git -C "$SRC" push --quiet "$UPSTREAM" refs/heads/main refs/heads/both \
  refs/tags/v0.9.0 refs/tags/v1.0.0 refs/tags/both

# ------------------------------------------------------------ helpers
consumer() { # consumer <name> <ref> -> prints a fresh folder with Taskfile + config
  local dir="$WORK/$1"
  mkdir -p "$dir"
  cp "$TASKFILE" "$dir/Taskfile.yml"
  set_ref "$dir" "$2"
  echo "$dir"
}
set_ref() { # set_ref <dir> <ref>
  cat > "$1/config.local.yaml" <<EOF
platform:
  repo: "file://$UPSTREAM"
  ref: "$2"
# platform:preflight refuses an empty Identity Center (fake values, never used).
identityCenter:
  instanceArn: "arn:aws:sso:::instance/ssoins-0000000000000000"
  region: "us-east-1"
  adminGroupId: "00000000-0000-0000-0000-000000000000"
EOF
}
run_task() { # run_task <dir> <log> <target>; --silent drops the command echo
  (cd "$1" && task --silent "$3") >"$2" 2>&1
}
head_of() { git -C "$1/.platform" rev-parse HEAD 2>/dev/null || echo none; }

# ------------------------------------------------------------ 1: tag, first install
D1="$(consumer tag v1.0.0)"
L="$WORK/1.log"
run_task "$D1" "$L" platform:install; rc=$?
if [ "$rc" -ne 0 ]; then
  fail 1 "tag v1.0.0, first platform:install" "exit $rc" "$L"
elif ! grep -q 'platform installed' "$L"; then
  fail 1 "tag v1.0.0, first platform:install" "no 'platform installed' line" "$L"
elif [ "$(head_of "$D1")" != "$C2" ]; then
  fail 1 "tag v1.0.0, first platform:install" "HEAD=$(head_of "$D1") expected=$C2" "$L"
else
  pass 1 "tag v1.0.0, first platform:install"
fi

# ------------------------------------------------------------ 2: tag, re-run
L="$WORK/2.log"
if [ ! -d "$D1/.platform/.git" ]; then
  fail 2 "tag v1.0.0, platform:clone re-run" "case 1 left no .platform clone"
else
  run_task "$D1" "$L" platform:clone; rc=$?
  if [ "$rc" -ne 0 ]; then
    fail 2 "tag v1.0.0, platform:clone re-run" "exit $rc" "$L"
  elif [ "$(head_of "$D1")" != "$C2" ]; then
    fail 2 "tag v1.0.0, platform:clone re-run" "HEAD=$(head_of "$D1") expected=$C2" "$L"
  else
    pass 2 "tag v1.0.0, platform:clone re-run"
  fi
fi

# ------------------------------------------------------------ 3: annotated tag
D3="$(consumer annotated v0.9.0)"
L="$WORK/3.log"
run_task "$D3" "$L" platform:install; rc=$?
if [ "$rc" -ne 0 ]; then
  fail 3 "annotated tag v0.9.0, first platform:install" "exit $rc" "$L"
elif [ "$(head_of "$D3")" != "$C1" ]; then
  fail 3 "annotated tag v0.9.0, first platform:install" "HEAD=$(head_of "$D3") expected=$C1" "$L"
else
  pass 3 "annotated tag v0.9.0, first platform:install"
fi

# ------------------------------------------------------------ 4: branch and tag share a name
# Runs before case 5, which moves upstream main.
D4="$(consumer both both)"
L="$WORK/4.log"
run_task "$D4" "$L" platform:install; rc=$?
first="$(head_of "$D4")"
if [ "$rc" -ne 0 ]; then
  fail 4 "'both' is a branch and a tag, re-run" "first install exit $rc" "$L"
else
  run_task "$D4" "$L" platform:clone; rc=$?
  again="$(head_of "$D4")"
  if [ "$rc" -ne 0 ]; then
    fail 4 "'both' is a branch and a tag, re-run" "re-run exit $rc" "$L"
  elif [ "$again" != "$first" ] || [ "$again" != "$C1" ]; then
    fail 4 "'both' is a branch and a tag, re-run" "first=$first re-run=$again expected=$C1 (branch)" "$L"
  else
    pass 4 "'both' is a branch and a tag, re-run"
  fi
fi

# ------------------------------------------------------------ 5: branch tracks upstream
D5="$(consumer branch main)"
L="$WORK/5.log"
run_task "$D5" "$L" platform:install; rc=$?
if [ "$rc" -ne 0 ]; then
  fail 5 "branch main, re-run follows new upstream tip" "first install exit $rc" "$L"
elif [ "$(head_of "$D5")" != "$C3" ]; then
  fail 5 "branch main, re-run follows new upstream tip" "first HEAD=$(head_of "$D5") expected=$C3" "$L"
else
  C5="$(commit five)"
  git -C "$SRC" push --quiet "$UPSTREAM" refs/heads/main
  run_task "$D5" "$L" platform:clone; rc=$?
  if [ "$rc" -ne 0 ]; then
    fail 5 "branch main, re-run follows new upstream tip" "re-run exit $rc" "$L"
  elif [ "$(head_of "$D5")" != "$C5" ]; then
    fail 5 "branch main, re-run follows new upstream tip" "HEAD=$(head_of "$D5") expected=$C5" "$L"
  else
    pass 5 "branch main, re-run follows new upstream tip"
  fi
fi

echo "failed: $FAILS"
exit "$FAILS"
