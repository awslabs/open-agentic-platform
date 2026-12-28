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
#   6  a ref without the S3BucketApp RGD: platform:install stops after the
#      clone (platform:check-revision), before the platform's own install
#   7  the same ref, fresh folder: agentic:install clones (no checkout yet),
#      then stops at the same check, before it calls aws or kubectl
#   8  branch, platform:install, then upstream moves: agentic:install does not
#      re-clone, so .platform HEAD is unchanged
#   8u the same folder, upstream moves again: agentic:upgrade does not re-clone
#   9  appmod-style config (.repo.url / .repo.revision) on a ref without the
#      RGD: agentic:install is refused, the message names repo.revision and
#      the SKIP_PLATFORM_REVISION_CHECK override
#   9b the same config with SKIP_PLATFORM_REVISION_CHECK=true (task var, then
#      env var): no refusal, no clone, the install goes on to kubeconfig
#   10 fresh folder, ref without the RGD: agentic:upgrade clones, then is
#      refused before any aws or kubectl call
#   11 fresh folder, ref without the RGD: platform:upgrade is refused before
#      the platform's own install
#   12 appmod-style config: agentic:install refused on v0.1.0 (it clones that
#      ref), then repo.revision set to main as the refusal says, and rerun:
#      the checkout moves to main and the check passes
#   13 two platform repos that both have a `main` branch, only the second with
#      the RGD: agentic:install refused on the first, then repo.url switched to
#      the second with the same ref, and rerun: the checkout is fetched from the
#      second repo (origin URL and HEAD) and the check passes
#   13u the same folder, repo.url switched back to the first repo:
#      agentic:upgrade fetches from it again and is refused, before any aws or
#      kubectl call
#   13a the forward switch through agentic:upgrade (the command in the review):
#      refused on the repo without the RGD, then repo.url switched, rerun passes
#   13f the switch fails (new repo unreachable): non-zero, origin still the old
#      repo; repo restored and rerun: HEAD and origin are the new repo
#   13r origin removed by hand: agentic:install re-adds it, a second run is quiet
#   13i repo.url matched by a url.<base>.insteadOf rule: after upstream moves,
#      a second agentic:install does not refetch or report a repo change, and
#      a second platform:clone does not report one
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
commit zero >/dev/null                               # C0: no RGD yet
git -C "$SRC" tag v0.1.0                            # lightweight tag -> C0
RGD=gitops/addons/charts/kro/resource-groups/manifests/rg-s3-bucket-app.yaml
mkdir -p "$SRC/$(dirname "$RGD")" && echo "kind: ResourceGraphDefinition" > "$SRC/$RGD"
C1="$(commit one)"
git -C "$SRC" tag -a v0.9.0 -m "annotated v0.9.0"   # annotated tag -> C1
git -C "$SRC" branch both                           # branch `both`  -> C1
C2="$(commit two)"
git -C "$SRC" tag v1.0.0                            # lightweight tag -> C2
git -C "$SRC" tag both                              # tag `both`     -> C2
C3="$(commit three)"                                # main           -> C3
git -C "$SRC" push --quiet "$UPSTREAM" refs/heads/main refs/heads/both \
  refs/tags/v0.9.0 refs/tags/v1.0.0 refs/tags/both refs/tags/v0.1.0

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

# ------------------------------------------------------------ 6: ref without the RGD
D6="$(consumer norgd v0.1.0)"
L="$WORK/6.log"
run_task "$D6" "$L" platform:install; rc=$?
if [ "$rc" -eq 0 ]; then
  fail 6 "ref without the S3BucketApp RGD, platform:install" "exit 0, expected a refusal" "$L"
elif ! grep -q "platform.ref v0.1.0 has no $RGD" "$L"; then
  fail 6 "ref without the S3BucketApp RGD, platform:install" "no refusal message" "$L"
elif grep -q 'platform installed' "$L"; then
  fail 6 "ref without the S3BucketApp RGD, platform:install" "the platform install ran" "$L"
else
  pass 6 "ref without the S3BucketApp RGD, platform:install"
fi

# ------------------------------------------------------------ stubs
# PATH holds stubs that record any aws/kubectl call and fail, so an agentic
# task stops at agentic:ensure-kubeconfig at the latest.
STUBS="$WORK/stubs"; mkdir -p "$STUBS"; CALLS="$WORK/calls"
for t in aws kubectl; do
  printf '#!/bin/sh\necho "%s $*" >>"%s"\nexit 1\n' "$t" "$CALLS" >"$STUBS/$t"; chmod +x "$STUBS/$t"
done
run_stubbed() { # run_stubbed <dir> <log> <task args...>; resets the call log
  local dir="$1" log="$2"; shift 2
  : >"$CALLS"
  (cd "$dir" && PATH="$STUBS:$PATH" task --silent "$@") >"$log" 2>&1
}

# ------------------------------------------------------------ 7: agentic:install, same ref
# A fresh folder, so the clone has to come from agentic:install itself.
D7="$(consumer norgd-agentic v0.1.0)"
L="$WORK/7.log"
run_stubbed "$D7" "$L" agentic:install; rc=$?
if [ "$rc" -eq 0 ]; then
  fail 7 "ref without the S3BucketApp RGD, agentic:install" "exit 0, expected a refusal" "$L"
elif [ "$(head_of "$D7")" != "$(git -C "$SRC" rev-parse v0.1.0)" ]; then
  fail 7 "ref without the S3BucketApp RGD, agentic:install" "no checkout of v0.1.0 (HEAD=$(head_of "$D7"))" "$L"
elif ! grep -q "platform.ref v0.1.0 has no $RGD" "$L"; then
  fail 7 "ref without the S3BucketApp RGD, agentic:install" "no refusal message" "$L"
elif [ -s "$CALLS" ]; then
  fail 7 "ref without the S3BucketApp RGD, agentic:install" "called $(head -1 "$CALLS") before refusing" "$L"
else
  pass 7 "ref without the S3BucketApp RGD, agentic:install"
fi

# ------------------------------------------------------------ 8: agentic:install keeps the checkout
D8="$(consumer keep main)"
L="$WORK/8.log"
run_task "$D8" "$L" platform:install; rc=$?
before="$(head_of "$D8")"
if [ "$rc" -ne 0 ] || [ "$before" = none ]; then
  fail 8 "agentic:install after platform:install keeps .platform" "platform:install exit $rc" "$L"
else
  moved="$(commit eight)"
  git -C "$SRC" push --quiet "$UPSTREAM" refs/heads/main
  run_stubbed "$D8" "$L" agentic:install
  after="$(head_of "$D8")"
  if [ "$after" != "$before" ]; then
    fail 8 "agentic:install after platform:install keeps .platform" "HEAD moved $before -> $after (upstream $moved)" "$L"
  elif grep -q 'has no ' "$L"; then
    fail 8 "agentic:install after platform:install keeps .platform" "refused a ref with the RGD" "$L"
  elif ! grep -q '^aws eks update-kubeconfig' "$CALLS"; then
    fail 8 "agentic:install after platform:install keeps .platform" "did not reach agentic:ensure-kubeconfig" "$L"
  else
    pass 8 "agentic:install after platform:install keeps .platform"
  fi
  # 8u: agentic:upgrade, same rule.
  L="$WORK/8u.log"
  moved="$(commit eight-u)"
  git -C "$SRC" push --quiet "$UPSTREAM" refs/heads/main
  run_stubbed "$D8" "$L" agentic:upgrade
  after="$(head_of "$D8")"
  if [ "$after" != "$before" ]; then
    fail 8u "agentic:upgrade keeps .platform" "HEAD moved $before -> $after (upstream $moved)" "$L"
  elif ! grep -q '^aws eks update-kubeconfig' "$CALLS"; then
    fail 8u "agentic:upgrade keeps .platform" "did not reach agentic:ensure-kubeconfig" "$L"
  else
    pass 8u "agentic:upgrade keeps .platform"
  fi
fi

# ------------------------------------------------------------ 9: appmod-style config
appmod_consumer() { # appmod_consumer <name> <ref>: config keys .repo.url / .repo.revision
  local dir="$WORK/$1"
  mkdir -p "$dir"
  cp "$TASKFILE" "$dir/Taskfile.yml"
  cat > "$dir/config.local.yaml" <<EOF
clusterProvider: "kind-kro-ack"
repo:
  url: "file://$UPSTREAM"
  revision: "$2"
  basepath: "gitops/"
EOF
  echo "$dir"
}
D9="$(appmod_consumer appmod v0.1.0)"
L="$WORK/9.log"
run_stubbed "$D9" "$L" agentic:install; rc=$?
if [ "$rc" -eq 0 ]; then
  fail 9 "appmod-style config, agentic:install refused" "exit 0, expected a refusal" "$L"
elif ! grep -q "repo.revision v0.1.0 has no $RGD" "$L"; then
  fail 9 "appmod-style config, agentic:install refused" "refusal does not name repo.revision" "$L"
elif grep -q 'platform\.ref' "$L"; then
  fail 9 "appmod-style config, agentic:install refused" "message names platform.ref, which this config lacks" "$L"
elif ! grep -q 'SKIP_PLATFORM_REVISION_CHECK=true' "$L"; then
  fail 9 "appmod-style config, agentic:install refused" "refusal does not name the override" "$L"
elif [ -s "$CALLS" ]; then
  fail 9 "appmod-style config, agentic:install refused" "called $(head -1 "$CALLS") before refusing" "$L"
else
  pass 9 "appmod-style config, agentic:install refused"
fi

# 9b: the override, as a task variable and as an environment variable. A fresh
# folder each time: with the override, agentic:install must not clone either.
for form in var env; do
  D="$(appmod_consumer "appmod-skip-$form" v0.1.0)"
  L="$WORK/9b-$form.log"
  if [ "$form" = var ]; then
    run_stubbed "$D" "$L" agentic:install SKIP_PLATFORM_REVISION_CHECK=true
  else
    SKIP_PLATFORM_REVISION_CHECK=true run_stubbed "$D" "$L" agentic:install
  fi
  name="appmod-style config, SKIP_PLATFORM_REVISION_CHECK=true ($form)"
  if grep -q 'has no ' "$L"; then
    fail 9b "$name" "refused despite the override" "$L"
  elif [ -e "$D/.platform" ]; then
    fail 9b "$name" "cloned the platform despite the override" "$L"
  elif ! grep -q '^aws eks update-kubeconfig' "$CALLS"; then
    fail 9b "$name" "did not reach agentic:ensure-kubeconfig" "$L"
  else
    pass 9b "$name"
  fi
done

# ------------------------------------------------------------ 10: agentic:upgrade, fresh
D10="$(consumer norgd-agentic-upgrade v0.1.0)"
L="$WORK/10.log"
run_stubbed "$D10" "$L" agentic:upgrade; rc=$?
if [ "$rc" -eq 0 ]; then
  fail 10 "ref without the S3BucketApp RGD, agentic:upgrade" "exit 0, expected a refusal" "$L"
elif [ "$(head_of "$D10")" != "$(git -C "$SRC" rev-parse v0.1.0)" ]; then
  fail 10 "ref without the S3BucketApp RGD, agentic:upgrade" "no checkout of v0.1.0 (HEAD=$(head_of "$D10"))" "$L"
elif ! grep -q "platform.ref v0.1.0 has no $RGD" "$L"; then
  fail 10 "ref without the S3BucketApp RGD, agentic:upgrade" "no refusal message" "$L"
elif [ -s "$CALLS" ]; then
  fail 10 "ref without the S3BucketApp RGD, agentic:upgrade" "called $(head -1 "$CALLS") before refusing" "$L"
else
  pass 10 "ref without the S3BucketApp RGD, agentic:upgrade"
fi

# ------------------------------------------------------------ 11: platform:upgrade, fresh
D11="$(consumer norgd-upgrade v0.1.0)"
L="$WORK/11.log"
run_task "$D11" "$L" platform:upgrade; rc=$?
if [ "$rc" -eq 0 ]; then
  fail 11 "ref without the S3BucketApp RGD, platform:upgrade" "exit 0, expected a refusal" "$L"
elif ! grep -q "platform.ref v0.1.0 has no $RGD" "$L"; then
  fail 11 "ref without the S3BucketApp RGD, platform:upgrade" "no refusal message" "$L"
elif grep -q 'platform installed' "$L"; then
  fail 11 "ref without the S3BucketApp RGD, platform:upgrade" "the platform install ran" "$L"
else
  pass 11 "ref without the S3BucketApp RGD, platform:upgrade"
fi

# ------------------------------------------------------------ 12: fix the ref after a refusal
# The refused run leaves a v0.1.0 checkout. After the config is changed to a
# ref with the RGD, as the refusal says, the rerun must move the checkout and
# not check the old one again.
D12="$(appmod_consumer appmod-fix v0.1.0)"
L="$WORK/12.log"
name="appmod-style config, ref fixed after a refusal, rerun"
run_stubbed "$D12" "$L" agentic:install; rc=$?
if [ "$rc" -eq 0 ] || ! grep -q "repo.revision v0.1.0 has no $RGD" "$L"; then
  fail 12 "$name" "first run (v0.1.0) was not refused (exit $rc)" "$L"
else
  yq -i '.repo.revision = "main"' "$D12/config.local.yaml"
  run_stubbed "$D12" "$L" agentic:install
  if grep -q 'has no ' "$L"; then
    fail 12 "$name" "rerun on main refused (checkout still at $(head_of "$D12"))" "$L"
  elif [ "$(head_of "$D12")" != "$(git -C "$UPSTREAM" rev-parse refs/heads/main)" ]; then
    fail 12 "$name" "checkout not moved to main (HEAD=$(head_of "$D12"))" "$L"
  elif ! grep -q '^aws eks update-kubeconfig' "$CALLS"; then
    fail 12 "$name" "did not reach agentic:ensure-kubeconfig" "$L"
  else
    pass 12 "$name"
  fi
fi

# ------------------------------------------------------------ 13: repo changed, same ref name
# A second platform repo whose `main` has no RGD, while UPSTREAM's `main` has
# it. Only the repo URL changes in the config, so a checkout matched on the ref
# name alone would be reused and checked again.
OTHER_SRC="$WORK/other-src"; OTHER="$WORK/other.git"
git init --quiet --bare "$OTHER"
git init --quiet -b main "$OTHER_SRC"
cp "$SRC/Taskfile.yml" "$OTHER_SRC/Taskfile.yml"
echo other > "$OTHER_SRC/marker.txt"
git -C "$OTHER_SRC" add -A && git -C "$OTHER_SRC" commit --quiet -m other
git -C "$OTHER_SRC" push --quiet "$OTHER" refs/heads/main
set_repo() { # set_repo <dir> <bare repo>: appmod-style repo.url
  yq -i ".repo.url = \"file://$2\"" "$1/config.local.yaml"
}
D13="$(appmod_consumer repo-switch main)"
set_repo "$D13" "$OTHER"
L="$WORK/13.log"
name="repo.url switched, same ref name, agentic:install rerun"
run_stubbed "$D13" "$L" agentic:install; rc=$?
if [ "$rc" -eq 0 ] || ! grep -q "repo.revision main has no $RGD" "$L"; then
  fail 13 "$name" "first run (repo without the RGD) was not refused (exit $rc)" "$L"
else
  set_repo "$D13" "$UPSTREAM"
  run_stubbed "$D13" "$L" agentic:install
  origin="$(git -C "$D13/.platform" remote get-url origin 2>/dev/null)"
  if grep -q 'has no ' "$L"; then
    fail 13 "$name" "rerun refused (checkout still at $(head_of "$D13"), origin $origin)" "$L"
  elif [ "$origin" != "file://$UPSTREAM" ]; then
    fail 13 "$name" "origin is $origin, expected file://$UPSTREAM" "$L"
  elif [ "$(head_of "$D13")" != "$(git -C "$UPSTREAM" rev-parse refs/heads/main)" ]; then
    fail 13 "$name" "checkout not moved to the new repo's main (HEAD=$(head_of "$D13"))" "$L"
  elif ! grep -q '^aws eks update-kubeconfig' "$CALLS"; then
    fail 13 "$name" "did not reach agentic:ensure-kubeconfig" "$L"
  else
    pass 13 "$name"
  fi
  # 13u: back to the repo without the RGD, through agentic:upgrade.
  L="$WORK/13u.log"
  name="repo.url switched back, agentic:upgrade refused"
  set_repo "$D13" "$OTHER"
  run_stubbed "$D13" "$L" agentic:upgrade; rc=$?
  if [ "$rc" -eq 0 ] || ! grep -q "repo.revision main has no $RGD" "$L"; then
    fail 13u "$name" "not refused (exit $rc, HEAD=$(head_of "$D13"))" "$L"
  elif [ "$(head_of "$D13")" != "$(git -C "$OTHER" rev-parse refs/heads/main)" ]; then
    fail 13u "$name" "checkout not moved back (HEAD=$(head_of "$D13"))" "$L"
  elif [ -s "$CALLS" ]; then
    fail 13u "$name" "called $(head -1 "$CALLS") before refusing" "$L"
  else
    pass 13u "$name"
  fi
fi

# ------------------------------------------------------------ 13a: forward switch, agentic:upgrade
D13A="$(appmod_consumer repo-switch-upgrade main)"
set_repo "$D13A" "$OTHER"
L="$WORK/13a.log"
name="repo.url switched, same ref name, agentic:upgrade rerun"
run_stubbed "$D13A" "$L" agentic:upgrade; rc=$?
if [ "$rc" -eq 0 ] || ! grep -q "repo.revision main has no $RGD" "$L"; then
  fail 13a "$name" "first run (repo without the RGD) was not refused (exit $rc)" "$L"
else
  set_repo "$D13A" "$UPSTREAM"
  run_stubbed "$D13A" "$L" agentic:upgrade
  if grep -q 'has no ' "$L"; then
    fail 13a "$name" "rerun refused (HEAD=$(head_of "$D13A"))" "$L"
  elif [ "$(head_of "$D13A")" != "$(git -C "$UPSTREAM" rev-parse refs/heads/main)" ]; then
    fail 13a "$name" "checkout not moved (HEAD=$(head_of "$D13A"))" "$L"
  elif ! grep -q '^aws eks update-kubeconfig' "$CALLS"; then
    fail 13a "$name" "did not reach agentic:ensure-kubeconfig" "$L"
  else
    pass 13a "$name"
  fi
fi

# ------------------------------------------------------------ 13f: the switch fails, then succeeds
# THIRD is a copy of UPSTREAM (it has the RGD) that is moved away for one run.
THIRD="$WORK/third.git"
git clone --quiet --bare "$UPSTREAM" "$THIRD"
stored_origin() { git -C "$1/.platform" config --get remote.origin.url 2>/dev/null || echo none; }
D13F="$(appmod_consumer repo-switch-fail main)"
set_repo "$D13F" "$OTHER"
L="$WORK/13f.log"
name="repo.url switch fails (unreachable), then rerun after restore"
run_stubbed "$D13F" "$L" agentic:install; rc=$?
if [ "$rc" -eq 0 ]; then
  fail 13f "$name" "first run (repo without the RGD) was not refused" "$L"
else
  set_repo "$D13F" "$THIRD"
  mv "$THIRD" "$THIRD.off"
  run_stubbed "$D13F" "$L" agentic:install; rc=$?
  origin="$(stored_origin "$D13F")"
  mv "$THIRD.off" "$THIRD"
  if [ "$rc" -eq 0 ]; then
    fail 13f "$name" "exit 0 with the new repo unreachable" "$L"
  elif [ "$origin" != "file://$OTHER" ]; then
    fail 13f "$name" "origin is $origin after the failed switch, expected the old file://$OTHER" "$L"
  else
    run_stubbed "$D13F" "$L" agentic:install
    origin="$(stored_origin "$D13F")"
    if grep -q 'has no ' "$L"; then
      fail 13f "$name" "rerun refused: old checkout reused (HEAD=$(head_of "$D13F"), origin $origin)" "$L"
    elif [ "$(head_of "$D13F")" != "$(git -C "$THIRD" rev-parse refs/heads/main)" ]; then
      fail 13f "$name" "checkout not moved to the new repo (HEAD=$(head_of "$D13F"))" "$L"
    elif [ "$origin" != "file://$THIRD" ]; then
      fail 13f "$name" "origin is $origin, expected file://$THIRD" "$L"
    elif ! grep -q '^aws eks update-kubeconfig' "$CALLS"; then
      fail 13f "$name" "did not reach agentic:ensure-kubeconfig" "$L"
    else
      pass 13f "$name"
    fi
  fi

  # ---------------------------------------------------------- 13r: origin removed by hand
  L="$WORK/13r.log"
  name="origin removed, agentic:install re-adds it, second run quiet"
  git -C "$D13F/.platform" remote remove origin
  run_stubbed "$D13F" "$L" agentic:install; rc=$?
  origin="$(stored_origin "$D13F")"
  if [ "$rc" -ne 0 ] && ! grep -q '^aws eks update-kubeconfig' "$CALLS"; then
    fail 13r "$name" "first run stopped before ensure-kubeconfig (exit $rc)" "$L"
  elif [ "$origin" != "file://$THIRD" ]; then
    fail 13r "$name" "origin is $origin, expected file://$THIRD" "$L"
  else
    run_stubbed "$D13F" "$L" agentic:install
    if grep -q 'repo changed' "$L"; then
      fail 13r "$name" "second run reported a repo change" "$L"
    else
      pass 13r "$name"
    fi
  fi
fi

# ------------------------------------------------------------ 13i: insteadOf rewrite
# `git remote get-url` applies insteadOf, the stored URL does not. The config
# names the alias, so a check on the rewritten URL would refetch every run.
GITCFG="$WORK/gitconfig-insteadof"
git config --file "$GITCFG" url."file://$UPSTREAM".insteadOf "alias:platform"
D13I="$(appmod_consumer insteadof main)"
yq -i '.repo.url = "alias:platform"' "$D13I/config.local.yaml"
L="$WORK/13i.log"
name="repo.url behind insteadOf, second agentic:install is a no-op"
GIT_CONFIG_GLOBAL="$GITCFG" run_task "$D13I" "$L" platform:clone; rc=$?
before="$(head_of "$D13I")"
if [ "$rc" -ne 0 ] || [ "$before" = none ]; then
  fail 13i "$name" "platform:clone through the alias failed (exit $rc)" "$L"
else
  moved="$(commit thirteen-i)"
  git -C "$SRC" push --quiet "$UPSTREAM" refs/heads/main
  GIT_CONFIG_GLOBAL="$GITCFG" run_stubbed "$D13I" "$L" agentic:install
  if grep -q 'repo changed' "$L"; then
    fail 13i "$name" "reported a repo change for an unchanged alias" "$L"
  elif [ "$(head_of "$D13I")" != "$before" ]; then
    fail 13i "$name" "HEAD moved $before -> $(head_of "$D13I") (upstream $moved)" "$L"
  elif ! grep -q '^aws eks update-kubeconfig' "$CALLS"; then
    fail 13i "$name" "did not reach agentic:ensure-kubeconfig" "$L"
  else
    # platform:clone itself (platform:install/upgrade) must not report a
    # change either: it compares the same stored URL.
    GIT_CONFIG_GLOBAL="$GITCFG" run_task "$D13I" "$L" platform:clone; rc=$?
    if [ "$rc" -ne 0 ]; then
      fail 13i "$name" "second platform:clone exit $rc" "$L"
    elif grep -q 'repo changed' "$L"; then
      fail 13i "$name" "platform:clone reported a repo change for an unchanged alias" "$L"
    else
      pass 13i "$name"
    fi
  fi
fi

echo "failed: $FAILS"
exit "$FAILS"
