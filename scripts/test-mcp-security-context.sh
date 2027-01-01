#!/usr/bin/env bash
# Render the shipped MCP example without a cluster. Requires helm, vela and PyYAML.
set -euo pipefail
cd "$(dirname "$0")/.."
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

# Even offline, vela requires a parseable kubeconfig.
umask 077
export KUBECONFIG="$work/kubeconfig"
cat > "$KUBECONFIG" <<'EOF'
apiVersion: v1
kind: Config
clusters: [{name: none, cluster: {server: "https://127.0.0.1:1"}}]
users: [{name: none, user: {}}]
contexts: [{name: none, context: {cluster: none, user: none}}]
current-context: none
EOF

mkdir "$work/defs"
helm template oap gitops/addons/charts/oam-agent-components \
  --set global.clusterName=matrix-cluster --show-only templates/mcp-server.yaml > "$work/defs/mcp-server.yaml"

python3 - "$work" <<'PY'
from pathlib import Path
import subprocess
import sys

import yaml

work = Path(sys.argv[1])
example = Path("platform/oam/examples/example-mcp-local.yaml")
pod = {"runAsNonRoot": True, "runAsUser": 1000, "seccompProfile": {"type": "RuntimeDefault"}}
container = {"allowPrivilegeEscalation": False, "capabilities": {"drop": ["ALL"]},
             "runAsNonRoot": True, "readOnlyRootFilesystem": True,
             "seccompProfile": {"type": "RuntimeDefault"}}

def render(properties, *, reject=None):
    app = yaml.safe_load(example.read_text())
    app["spec"]["components"][0]["properties"].update(properties)
    path = work / "app.yaml"
    path.write_text(yaml.safe_dump(app))
    result = subprocess.run(["vela", "dry-run", "--offline", "-d", work / "defs", "-f", path],
                            text=True, capture_output=True)
    if reject:
        # An unrelated failure (e.g. a missing kubeconfig) must not count as a rejection.
        if not result.returncode or f"parameter.{reject}:" not in result.stderr:
            sys.exit(f"expected a schema rejection for {reject}, got: {result.stderr}")
        print("PASS rejected", reject)
        return
    if result.returncode:
        sys.exit(result.stderr)
    rollout, = [d for d in yaml.safe_load_all(result.stdout) if d and d["kind"] == "Rollout"]
    return rollout["spec"]["template"]["spec"]

missing = object()
for props in ({}, {"podSecurityContext": pod}, {"containerSecurityContext": container},
              {"podSecurityContext": pod, "containerSecurityContext": container}):
    spec = render(props)
    server, = spec["containers"]
    if spec.get("securityContext", missing) != props.get("podSecurityContext", missing):
        sys.exit(f"unexpected pod securityContext for {props}")
    if server.get("securityContext", missing) != props.get("containerSecurityContext", missing):
        sys.exit(f"unexpected container securityContext for {props}")
    print("PASS", ", ".join(props) or "defaults")

render({"containerSecurityContext": {"privileged": True}},
       reject="containerSecurityContext.privileged")
render({"containerSecurityContext": {"capabilities": {"add": ["NET_ADMIN"]}}},
       reject="containerSecurityContext.capabilities.add")
for context in ("podSecurityContext", "containerSecurityContext"):
    render({context: {"runAsNonRoot": False}}, reject=f"{context}.runAsNonRoot")
PY
