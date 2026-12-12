#!/usr/bin/env bash
# Generate <component path>/ATTRIBUTION.md for the components in oss/components.json.
# Interface modelled on oss/run.sh in aws-containers/retail-store-sample-app.

set -Eeuo pipefail
trap cleanup SIGINT SIGTERM ERR EXIT

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" &>/dev/null && pwd -P)
repo_root=$(cd "$script_dir/.." && pwd -P)

usage() {
  cat <<EOF
Usage: $(basename "${BASH_SOURCE[0]}") [-h] [-k] (-s <component> | -a)

Generate ATTRIBUTION.md for one component, or for all of them.

Options:
  -h, --help        Print this help and exit
  -s, --service     Component name from oss/components.json
  -a, --all         Every component in oss/components.json
  -k, --keep        Keep the work directory and print its path
EOF
  exit
}

work_root=""
keep=0
cleanup() {
  trap - SIGINT SIGTERM ERR EXIT
  if [[ -n "$work_root" && -d "$work_root" && "$keep" != "1" ]]; then
    rm -r -- "$work_root"
  fi
}

msg() { echo >&2 -e "${1-}"; }

die() {
  msg "$1"
  exit "${2-1}"
}

parse_params() {
  service=''
  all=0
  keep=0
  while :; do
    case "${1-}" in
    -h | --help) usage ;;
    -s | --service)
      service="${2-}"
      shift
      ;;
    -a | --all) all=1 ;;
    -k | --keep) keep=1 ;;
    -?*) die "Unknown option: $1" ;;
    *) break ;;
    esac
    shift
  done
  if [[ -z "$service" && "$all" == "0" ]]; then die "Missing -s <component> or -a"; fi
  if [[ -n "$service" && "$all" == "1" ]]; then die "Use either -s or -a, not both"; fi
  return 0
}

# Analyze step: writes analyzer-result.json, src/, extras.json and meta.json into $2.
# scan.py is not ORT: it writes a subset of the ORT file formats, and ORT has never
# been run with this renderer. Replacing it with ORT needs more than this function;
# see "Swapping in ORT" in oss/README.md.
analyze() {
  uv run --quiet --no-project --with pyyaml==6.0.2 \
    python3 "$script_dir/scan.py" "$repo_root" "$1" "$2"
}

render() {
  python3 "$script_dir/attribution/render.py" "$1" "$2"
}

generate() {
  local component="$1"
  local work="$work_root/$component"
  local path
  path=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))[sys.argv[2]]["path"])' \
    "$script_dir/components.json" "$component") || die "Unknown component: $component"
  msg "==> $component ($path)"
  analyze "$component" "$work"
  render "$work" "$repo_root/$path/ATTRIBUTION.md"
}

parse_params "$@"

for tool in python3 uv npm; do
  command -v "$tool" >/dev/null || die "Required tool not found on PATH: $tool"
done

work_root=$(mktemp -d "${TMPDIR:-/tmp}/oss-attribution.XXXXXX")
if [[ "$keep" == "1" ]]; then msg "Work directory: $work_root"; fi

if [[ "$all" == "1" ]]; then
  mapfile -t components < <(python3 -c 'import json,sys; print("\n".join(sorted(json.load(open(sys.argv[1])))))' "$script_dir/components.json")
else
  components=("$service")
fi

for component in "${components[@]}"; do
  generate "$component"
done
