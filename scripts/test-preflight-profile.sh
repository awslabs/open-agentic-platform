#!/usr/bin/env bash
# platform:preflight (identityCenter) and platform:run (aws.profile, PLATFORM_TASK).
# PASS/FAIL per case; exit code = number of failed cases.
#
# Each case copies the Taskfile.yml next to this folder (scripts/..) into a fresh
# temp folder with its own config.local.yaml, points platform.repo at a local bare
# repo built here, and runs the real task targets. The fake platform's `install`
# task prints "platform installed" and the AWS_PROFILE / AWS_DEFAULT_PROFILE it
# sees. `curl` is stubbed to fail so the EC2 metadata probe in the Taskfile vars
# answers "not EC2", and `aws` and `kubectl` are stubbed with fixed fake answers.
# Fully offline: no real AWS, cluster or network call.
#
# Cases:
#   1  kind-kro-ack, empty instanceArn: refused, names instanceArn, nothing cloned
#   2  kind-kro-ack, empty region: refused, names region
#   3  no identityCenter block at all: refused
#   4  instanceArn and region set, adminGroupId empty: refused, names adminGroupId
#   5  kind-crossplane, empty identityCenter: refused
#   6  terraform, empty identityCenter: not checked here, platform installs
#   7  platform:upgrade, empty instanceArn: refused
#   8  named aws.profile, shell AWS_PROFILE set: the child sees the config profile
#   9  no aws.profile, shell AWS_PROFILE set: the child gets the shell value, also
#      as AWS_DEFAULT_PROFILE
#  10  no aws.profile, no shell AWS_PROFILE: the child sees none
#  11  aws.profile "default", no shell AWS_PROFILE: the child sees none
#  12  aws.profile "default", shell AWS_PROFILE set: the child gets the shell value
#  13  platform:upgrade, named aws.profile: the child sees it
#  14  kind-kro-ack, whitespace-only instanceArn: refused like an empty one
#  15  agentic:seed-observability, named aws.profile, shell AWS_PROFILE set: the
#      platform's seed task sees the config profile
#  16  agentic:seed-observability, no aws.profile: the seed task gets the shell value
#  17  platform:install with CMD and PLATFORM_TASK exported in the shell: the
#      platform install still runs
#  18  platform:upgrade, same shell variables: the platform install still runs
#  19  agentic:seed-observability, same shell variables: the seed task still runs
#  20  aws.profile " cfgprof " (padded): exported trimmed
#  21  aws.profile " default " (padded): treated as default, nothing exported
#  22  adminGroupId key missing: refused, names adminGroupId
#  23  adminGroupId whitespace-only: refused
#  24  aws.profile y, shell AWS_PROFILE x: every OAP aws call of platform:install and
#      agentic:seed-observability passes --profile y, the seed task sees y, and
#      .platform/config.local.yaml says y
#  25  aws.profile "default", shell x: OAP aws calls, the seed task and the .platform
#      config all use x
#  26  aws.profile "", shell x: same as 25, and no empty --profile
#  27  no aws.profile, no shell AWS_PROFILE: no OAP aws call passes --profile, the
#      seed task sees none, the .platform config says default
#  28  terraform, adminGroupId key missing: not checked here, and the .platform config
#      gets an empty adminGroupId, not the string "null"
#
# The fake platform does not model the real providers' own read of aws.profile from
# .platform/config.local.yaml; it shows only what OAP passes in the environment.
#
# usage: scripts/test-preflight-profile.sh
# Requires: task, yq, git.
set -uo pipefail

for t in task yq git; do
  command -v "$t" >/dev/null || { echo "missing: $t" >&2; exit 1; }
done

TASKFILE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/Taskfile.yml"
[ -f "$TASKFILE" ] || { echo "missing: $TASKFILE" >&2; exit 1; }

WORK="$(mktemp -d "${TMPDIR:-/tmp}/test-preflight-profile.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
FAILS=0

export GIT_CONFIG_GLOBAL=/dev/null
export GIT_CONFIG_NOSYSTEM=1
export GIT_ADVICE=0
export GIT_AUTHOR_NAME="test" GIT_AUTHOR_EMAIL="test@example.invalid"
export GIT_COMMITTER_NAME="test" GIT_COMMITTER_EMAIL="test@example.invalid"
# Start every case from a known environment; cases set AWS_PROFILE themselves.
unset AWS_PROFILE AWS_DEFAULT_PROFILE

mkdir -p "$WORK/bin"
printf '#!/bin/sh\nexit 7\n' > "$WORK/bin/curl"
# agentic:seed-observability makes its own aws and kubectl calls before it calls the
# platform; answer them with fixed fake values.
# Each call is logged to $AWS_CALL_LOG as "profile=<[value]|none> <service> <operation>".
cat > "$WORK/bin/aws" <<'EOF'
#!/bin/sh
PROF=none
SVC=""
OP=""
while [ $# -gt 0 ]; do
  case "$1" in
    --profile) PROF="[$2]"; shift 2; continue ;;
    --*) ;;
    *) if [ -z "$SVC" ]; then SVC=$1; elif [ -z "$OP" ]; then OP=$1; fi ;;
  esac
  shift
done
[ -n "${AWS_CALL_LOG:-}" ] && echo "profile=$PROF $SVC $OP" >> "$AWS_CALL_LOG"
case "$SVC $OP" in
  "grafana list-workspaces") echo "g-test.grafana-workspace.example.invalid" ;;
  "secretsmanager get-secret-value") echo '{"metadata":"{}"}' ;;
esac
exit 0
EOF
printf '#!/bin/sh\nexit 0\n' > "$WORK/bin/kubectl"
chmod +x "$WORK/bin/curl" "$WORK/bin/aws" "$WORK/bin/kubectl"
export PATH="$WORK/bin:$PATH"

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
      - 'if [ "${AWS_PROFILE+x}" = x ]; then echo "child AWS_PROFILE=[$AWS_PROFILE]"; else echo "child AWS_PROFILE unset"; fi'
      - 'if [ "${AWS_DEFAULT_PROFILE+x}" = x ]; then echo "child AWS_DEFAULT_PROFILE=[$AWS_DEFAULT_PROFILE]"; else echo "child AWS_DEFAULT_PROFILE unset"; fi'
  kind-kro-ack:secrets-manager:seed-observability:
    cmds:
      - echo platform seeded
      - 'if [ "${AWS_PROFILE+x}" = x ]; then echo "seed AWS_PROFILE=[$AWS_PROFILE]"; else echo "seed AWS_PROFILE unset"; fi'
      - 'if [ "${AWS_DEFAULT_PROFILE+x}" = x ]; then echo "seed AWS_DEFAULT_PROFILE=[$AWS_DEFAULT_PROFILE]"; else echo "seed AWS_DEFAULT_PROFILE unset"; fi'
EOF
# A real platform ref carries the S3BucketApp RGD; an install-time check of the
# platform revision may look for it, which is not what this test is about.
RGD=gitops/addons/charts/kro/resource-groups/manifests/rg-s3-bucket-app.yaml
mkdir -p "$SRC/$(dirname "$RGD")" && echo "kind: ResourceGraphDefinition" > "$SRC/$RGD"
git -C "$SRC" add -A
git -C "$SRC" commit --quiet -m one
git -C "$SRC" push --quiet "$UPSTREAM" refs/heads/main

ARN='arn:aws:sso:::instance/ssoins-0000000000000000'

# consumer <name> <provider> <instanceArn> <region> <profile|-> [noidc]
# "-" as profile leaves aws.profile out; "noidc" leaves identityCenter out.
# ADMIN_GROUP sets identityCenter.adminGroupId (default: a fake ID); "-" leaves it out.
GROUP='00000000-0000-0000-0000-000000000000'
consumer() {
  local dir="$WORK/$1"
  mkdir -p "$dir"
  cp "$TASKFILE" "$dir/Taskfile.yml"
  {
    printf 'platform:\n  repo: "file://%s"\n  ref: "main"\n  clusterProvider: "%s"\n' "$UPSTREAM" "$2"
    printf 'aws:\n  region: "us-west-2"\n'
    [ "$5" != "-" ] && printf '  profile: "%s"\n' "$5"
    if [ "${6:-}" != noidc ]; then
      printf 'identityCenter:\n  instanceArn: "%s"\n  region: "%s"\n' "$3" "$4"
      if [ "${ADMIN_GROUP-$GROUP}" != "-" ]; then
        printf '  adminGroupId: "%s"\n' "${ADMIN_GROUP-$GROUP}"
      fi
    fi
  } > "$dir/config.local.yaml"
  echo "$dir"
}
# run_task <dir> <log> <target> [AWS_PROFILE value for the caller]
# EXTRA_ENV (space-separated NAME=value words) is added to the caller's environment.
run_task() {
  (
    for kv in ${EXTRA_ENV:-}; do export "${kv?}"; done
    [ $# -ge 4 ] && export AWS_PROFILE="$4"
    export AWS_CALL_LOG="$1/aws-calls.log"
    cd "$1" && task --silent "$3"
  ) >"$2" 2>&1
}

# expect_refusal <id> <desc> <dir> <target> <grep pattern>
expect_refusal() {
  local L="$WORK/$1.log" rc
  run_task "$3" "$L" "$4"; rc=$?
  if [ "$rc" -eq 0 ]; then
    fail "$1" "$2" "exit 0, expected a refusal" "$L"
  elif ! grep -q -- "$5" "$L"; then
    fail "$1" "$2" "exit $rc but no '$5' in the output" "$L"
  elif grep -q 'platform installed' "$L"; then
    fail "$1" "$2" "the platform install ran" "$L"
  elif [ -d "$3/.platform" ]; then
    fail "$1" "$2" "refused only after .platform was cloned" "$L"
  else
    pass "$1" "$2"
  fi
}

# expect_install <id> <desc> <dir> <target> <expected AWS_PROFILE line> <expected AWS_DEFAULT_PROFILE line> [caller AWS_PROFILE]
expect_install() {
  local L="$WORK/$1.log" rc
  if [ $# -ge 7 ]; then run_task "$3" "$L" "$4" "$7"; else run_task "$3" "$L" "$4"; fi
  rc=$?
  if [ "$rc" -ne 0 ]; then
    fail "$1" "$2" "exit $rc" "$L"
  elif ! grep -q 'platform installed' "$L"; then
    fail "$1" "$2" "no 'platform installed' line" "$L"
  elif ! grep -qxF "$5" "$L"; then
    fail "$1" "$2" "expected '$5'" "$L"
  elif ! grep -qxF "$6" "$L"; then
    fail "$1" "$2" "expected '$6'" "$L"
  else
    pass "$1" "$2"
  fi
}

U='child AWS_PROFILE unset'
UD='child AWS_DEFAULT_PROFILE unset'

expect_refusal 1 "kind-kro-ack, empty instanceArn" \
  "$(consumer c1 kind-kro-ack "" us-east-1 -)" platform:install 'identityCenter.instanceArn'
expect_refusal 2 "kind-kro-ack, empty region" \
  "$(consumer c2 kind-kro-ack "$ARN" "" -)" platform:install 'identityCenter.region'
expect_refusal 3 "no identityCenter block" \
  "$(consumer c3 kind-kro-ack "" "" - noidc)" platform:install 'identityCenter.instanceArn identityCenter.region'
expect_refusal 4 "instanceArn and region set, adminGroupId empty" \
  "$(ADMIN_GROUP="" consumer c4 kind-kro-ack "$ARN" us-east-1 -)" platform:install 'identityCenter.adminGroupId'
expect_refusal 5 "kind-crossplane, empty identityCenter" \
  "$(consumer c5 kind-crossplane "" "" -)" platform:install 'identityCenter.instanceArn'
expect_install 6 "terraform, empty identityCenter is not checked" \
  "$(consumer c6 terraform "" "" -)" platform:install "$U" "$UD"
expect_refusal 7 "platform:upgrade, empty instanceArn" \
  "$(consumer c7 kind-kro-ack "" us-east-1 -)" platform:upgrade 'identityCenter.instanceArn'
expect_install 8 "named aws.profile wins over the shell AWS_PROFILE" \
  "$(consumer c8 kind-kro-ack "$ARN" us-east-1 cfgprof)" platform:install \
  'child AWS_PROFILE=[cfgprof]' 'child AWS_DEFAULT_PROFILE=[cfgprof]' shellprof
expect_install 9 "no aws.profile passes the shell AWS_PROFILE on" \
  "$(consumer c9 kind-kro-ack "$ARN" us-east-1 -)" platform:install \
  'child AWS_PROFILE=[shellprof]' 'child AWS_DEFAULT_PROFILE=[shellprof]' shellprof
expect_install 10 "no aws.profile, no shell AWS_PROFILE: none exported" \
  "$(consumer c10 kind-kro-ack "$ARN" us-east-1 -)" platform:install "$U" "$UD"
expect_install 11 "aws.profile default, no shell AWS_PROFILE: none exported" \
  "$(consumer c11 kind-kro-ack "$ARN" us-east-1 default)" platform:install "$U" "$UD"
expect_install 12 "aws.profile default passes the shell AWS_PROFILE on" \
  "$(consumer c12 kind-kro-ack "$ARN" us-east-1 default)" platform:install \
  'child AWS_PROFILE=[shellprof]' 'child AWS_DEFAULT_PROFILE=[shellprof]' shellprof
expect_install 13 "platform:upgrade passes a named aws.profile" \
  "$(consumer c13 kind-kro-ack "$ARN" us-east-1 cfgprof)" platform:upgrade \
  'child AWS_PROFILE=[cfgprof]' 'child AWS_DEFAULT_PROFILE=[cfgprof]'
expect_refusal 14 "kind-kro-ack, whitespace-only instanceArn" \
  "$(consumer c14 kind-kro-ack " " us-east-1 -)" platform:install 'identityCenter.instanceArn'

# expect_seed <id> <desc> <dir> <expected AWS_PROFILE line> <expected AWS_DEFAULT_PROFILE line> <caller AWS_PROFILE>
# platform:install first (it clones .platform), then agentic:seed-observability.
expect_seed() {
  local L="$WORK/$1.log" rc
  run_task "$3" "$L.install" platform:install; rc=$?
  if [ "$rc" -ne 0 ]; then fail "$1" "$2" "platform:install exit $rc" "$L.install"; return; fi
  run_task "$3" "$L" agentic:seed-observability "$6"; rc=$?
  if [ "$rc" -ne 0 ]; then
    fail "$1" "$2" "exit $rc" "$L"
  elif ! grep -q 'platform seeded' "$L"; then
    fail "$1" "$2" "no 'platform seeded' line" "$L"
  elif ! grep -qxF "$4" "$L"; then
    fail "$1" "$2" "expected '$4'" "$L"
  elif ! grep -qxF "$5" "$L"; then
    fail "$1" "$2" "expected '$5'" "$L"
  else
    pass "$1" "$2"
  fi
}
expect_seed 15 "seed-observability: named aws.profile wins over the shell AWS_PROFILE" \
  "$(consumer c15 kind-kro-ack "$ARN" us-east-1 cfgprof)" \
  'seed AWS_PROFILE=[cfgprof]' 'seed AWS_DEFAULT_PROFILE=[cfgprof]' shellprof
expect_seed 16 "seed-observability: no aws.profile passes the shell AWS_PROFILE on" \
  "$(consumer c16 kind-kro-ack "$ARN" us-east-1 -)" \
  'seed AWS_PROFILE=[shellprof]' 'seed AWS_DEFAULT_PROFILE=[shellprof]' shellprof

# A variable exported in the shell must not choose which platform task runs.
EXTRA_ENV="CMD=bogus-target PLATFORM_TASK=bogus-target"
expect_install 17 "platform:install ignores a shell CMD/PLATFORM_TASK" \
  "$(consumer c17 kind-kro-ack "$ARN" us-east-1 -)" platform:install "$U" "$UD"
expect_install 18 "platform:upgrade ignores a shell CMD/PLATFORM_TASK" \
  "$(consumer c18 kind-kro-ack "$ARN" us-east-1 -)" platform:upgrade "$U" "$UD"
expect_seed 19 "seed-observability ignores a shell CMD/PLATFORM_TASK" \
  "$(consumer c19 kind-kro-ack "$ARN" us-east-1 -)" \
  'seed AWS_PROFILE=[shellprof]' 'seed AWS_DEFAULT_PROFILE=[shellprof]' shellprof
EXTRA_ENV=""

expect_install 20 "padded aws.profile is exported trimmed" \
  "$(consumer c20 kind-kro-ack "$ARN" us-east-1 " cfgprof ")" platform:install \
  'child AWS_PROFILE=[cfgprof]' 'child AWS_DEFAULT_PROFILE=[cfgprof]'
expect_install 21 "padded default aws.profile exports nothing" \
  "$(consumer c21 kind-kro-ack "$ARN" us-east-1 " default ")" platform:install "$U" "$UD"

expect_refusal 22 "adminGroupId key missing" \
  "$(ADMIN_GROUP=- consumer c22 kind-kro-ack "$ARN" us-east-1 -)" platform:install 'identityCenter.adminGroupId'
expect_refusal 23 "adminGroupId whitespace-only" \
  "$(ADMIN_GROUP=" " consumer c23 kind-kro-ack "$ARN" us-east-1 -)" platform:install 'identityCenter.adminGroupId'

# expect_one_profile <id> <desc> <dir> <caller AWS_PROFILE|-> <expected>
# <expected> is a profile name, or "none". Runs platform:install, then
# agentic:seed-observability. Every OAP aws call (update-kubeconfig, grafana, two
# secretsmanager calls) must pass that profile and nothing else, the platform seed
# task must see it, and .platform/config.local.yaml must carry it ("default" for none).
expect_one_profile() {
  local L="$WORK/$1.log" rc want cfg n
  local caller=()
  [ "$4" != "-" ] && caller=("$4")
  run_task "$3" "$L.install" platform:install "${caller[@]}"; rc=$?
  if [ "$rc" -ne 0 ]; then fail "$1" "$2" "platform:install exit $rc" "$L.install"; return; fi
  run_task "$3" "$L" agentic:seed-observability "${caller[@]}"; rc=$?
  if [ "$5" = none ]; then want="profile=none"; else want="profile=[$5]"; fi
  cfg=$(yq -r '.aws.profile' "$3/.platform/config.local.yaml")
  n=$(grep -c . "$3/aws-calls.log" 2>/dev/null || echo 0)
  if [ "$rc" -ne 0 ]; then
    fail "$1" "$2" "exit $rc" "$L"
  elif [ "$n" -lt 4 ]; then
    fail "$1" "$2" "expected at least 4 OAP aws calls, got $n" "$3/aws-calls.log"
  elif grep -vF "$want " "$3/aws-calls.log" | grep -q .; then
    fail "$1" "$2" "an OAP aws call did not use $want" "$3/aws-calls.log"
  elif [ "$5" = none ] && ! grep -qxF 'seed AWS_PROFILE unset' "$L"; then
    fail "$1" "$2" "the seed task got a profile" "$L"
  elif [ "$5" != none ] && ! grep -qxF "seed AWS_PROFILE=[$5]" "$L"; then
    fail "$1" "$2" "the seed task did not get $5" "$L"
  elif [ "$cfg" != "$([ "$5" = none ] && echo default || echo "$5")" ]; then
    fail "$1" "$2" ".platform aws.profile is '$cfg'" "$L"
  else
    pass "$1" "$2"
  fi
}
expect_one_profile 24 "aws.profile y, shell x: y everywhere" \
  "$(consumer c24 kind-kro-ack "$ARN" us-east-1 cfgprof)" shellprof cfgprof
expect_one_profile 25 "aws.profile default, shell x: x everywhere" \
  "$(consumer c25 kind-kro-ack "$ARN" us-east-1 default)" shellprof shellprof
expect_one_profile 26 "aws.profile empty, shell x: x everywhere" \
  "$(consumer c26 kind-kro-ack "$ARN" us-east-1 "")" shellprof shellprof
expect_one_profile 27 "no aws.profile, no shell profile: no --profile anywhere" \
  "$(consumer c27 kind-kro-ack "$ARN" us-east-1 -)" - none

D28="$(ADMIN_GROUP=- consumer c28 terraform "" "" -)"
run_task "$D28" "$WORK/28.log" platform:install
G28=$(yq -r '.identityCenter.adminGroupId' "$D28/.platform/config.local.yaml" 2>/dev/null || echo missing)
if [ "$G28" = "" ]; then
  pass 28 "terraform, missing adminGroupId is written empty, not null"
else
  fail 28 "terraform, missing adminGroupId is written empty, not null" "got '$G28'" "$WORK/28.log"
fi

echo "failed: $FAILS"
exit "$FAILS"
