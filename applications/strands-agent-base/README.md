# Strands Agent with A2A Protocol

Minimal Strands agent with FastAPI and the A2A protocol, deployed through the platform's OAM `agent` component.

## Quick Start

```bash
# Local development
uv sync
uv run python -m app.main

# Docker build (AMD64 for AWS)
./build.sh

# Docker run
docker run -p 8083:8083 \
  -e AWS_REGION=us-west-2 \
  -e AWS_ACCESS_KEY_ID=xxx \
  -e AWS_SECRET_ACCESS_KEY=xxx \
  strands-agent:latest

# Test
curl http://localhost:8083/health
```

## Project Structure

```
applications/strands/
├── app/                    # Application code
│   ├── main.py            # FastAPI + A2A endpoints
│   ├── agent.py           # Strands agent config
│   └── config.py          # Environment config
├── tests/                  # Tests and fixtures
│   ├── integration/       # Integration tests
│   └── fixtures/          # Test helpers, manifests
├── Dockerfile             # Multi-stage build (AMD64)
├── build.sh               # Docker build script
├── build-podman.sh        # Podman build script
└── requirements.txt       # Python dependencies
```

## Configuration

All configuration via environment variables:

| Variable | Default | Description |
|----------|---------|-------------|
| `AGENT_NAME` | `strands-agent` | Agent identifier |
| `SYSTEM_PROMPT` | Default prompt | Agent behavior |
| `MODEL_ID` | `claude-sonnet` | Model name for LLM Gateway |
| `MODEL_TEMPERATURE` | unset | Sampling temperature (0-1). Omitted when unset or `none`; newer models (e.g. Claude Sonnet 5) reject non-default values |
| `AWS_REGION` | `us-west-2` | AWS region |
| `LLM_GATEWAY_URL` | `http://litellm-proxy.agentgateway-system.svc.cluster.local:4000` | LiteLLM proxy URL |
| `LLM_GATEWAY_API_KEY` | `sk-1234` | Gateway API key (optional) |
| `MCP_SERVERS` | None | Comma-separated URLs |
| `PORT` | `8083` | Server port |
| `LOG_LEVEL` | `INFO` | Logging level |
| `PROPAGATE_CALLER_TOKEN` | `false` | `true` forwards the caller's token to MCP servers instead of the agent's own ServiceAccount token |
| `MEMORY_PROVIDER` / `MEMORY_CONFIG` | none | Memory backend; set by the OAM component. With `agentcore`, memory is per caller (gateway `X-Forwarded-User` header) and off when the header is missing |
| `MAX_CACHED_AGENTS` | `1000` | Per-session agents kept in memory (least recently used evicted) |
| `MAX_UNOWNED_TASKS` | `100` | A2A tasks kept for requests without a caller identity (no later request can read them; oldest evicted) |
| `MCP_MAX_POOLS` | `16` | MCP connection pools kept open, one per outbound credential (least recently used closed); an agent whose pool was closed is rebuilt on its next request |
| `MCP_CONNECT_TIMEOUT_SECONDS` | `8` | Longest one MCP connect attempt (session start plus the initial tool list) may take. Missing servers are tried in parallel, so one `/ready` call takes at most this plus about 1 s, however many servers are silent; a server that does not answer in time is reported as missing by `/ready` and retried on the next probe. Keep it below the readiness probe's `timeoutSeconds` (10) minus 1 s, so the probe receives the 503 and its reason instead of timing out. A server that needs longer than this on its first connect never becomes ready, and the pod stays out of the Service: raise this value, and the probe timeout with it. Also the start timeout of the 45-min in-place recycle of workload connections (was the strands default of 30 s): a backend slower than this to answer a reconnect fails that recycle, and its tools fail until the next one while `/ready` stays 200. Tool calls are not bounded by it. Non-integer values fall back to `8`; values below 1 become 1 |

## API Endpoints

### A2A Protocol (via Strands A2AServer)
- `GET /.well-known/agent.json` - Agent card
- `POST /message` - Send message to agent
- `POST /message/stream` - Streaming message

### Custom Endpoints
- `GET /health` - Health check
- `GET /info` - Agent information

## A2A Protocol Usage

The agent uses Strands' built-in A2AServer which handles all A2A protocol complexity automatically, including conversation history management.

Send messages via the `/message` endpoint:

```bash
# First message - server creates context and task
curl -X POST http://localhost:8083/message \
  -H 'Content-Type: application/json' \
  -d '{
    "message": {
      "role": "ROLE_USER",
      "parts": [{"text": "Hello, how can you help me?"}],
      "messageId": "msg-1"
    }
  }'

# Response includes contextId and taskId
# {
#   "task": {
#     "id": "task-123",
#     "contextId": "ctx-456",
#     "history": [...]
#   }
# }

# Follow-up message - maintains conversation context
curl -X POST http://localhost:8083/message \
  -H 'Content-Type: application/json' \
  -d '{
    "message": {
      "role": "ROLE_USER",
      "parts": [{"text": "Tell me more"}],
      "messageId": "msg-2",
      "contextId": "ctx-456"
    }
  }'
```

The A2A protocol manages sessions through:
- **contextId**: Groups related tasks in a conversation
- **taskId**: Unique identifier for each task
- **Task.history**: Server-maintained conversation history
- For streaming responses, use `/message/stream`

## Deployment

### Kubernetes (OAM `agent` component)

Deploy through the platform's OAM `agent` component; see `platform/oam/README.md` and
`platform/oam/examples/`. The component wires the gateway route, identity and memory.

Run **one replica** (the component's default). Per-session agents and A2A tasks
(`tasks/get`, `tasks/cancel`, `tasks/resubscribe`) live in pod memory, and the gateway
does not pin a conversation to a pod, so with more replicas a follow-up request can land
on a pod that never saw it and get "not found". With AgentCore memory the conversation
itself is restored on any pod, but A2A tasks still are not.

### ECR Push

```bash
# Build and push
./build.sh push

# Or manually
AWS_ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
aws ecr get-login-password --region us-west-2 | \
  docker login --username AWS --password-stdin \
  ${AWS_ACCOUNT_ID}.dkr.ecr.us-west-2.amazonaws.com

aws ecr create-repository --repository-name strands-agent --region us-west-2 || true

docker tag strands-agent:latest \
  ${AWS_ACCOUNT_ID}.dkr.ecr.us-west-2.amazonaws.com/strands-agent:latest

docker push ${AWS_ACCOUNT_ID}.dkr.ecr.us-west-2.amazonaws.com/strands-agent:latest
```

### Publishing a release image

The default agent image is `global.agentImage` in
`gitops/addons/charts/oam-agent-components/values.yaml`. Its tag is `v<version>` from
`pyproject.toml`, and a published tag is never overwritten. Agents with
`guardrails.enabled` need v1.8.0 or later: they send their ServiceAccount token on model
calls, and an older image does not, so guarded model calls get 401.

`build-podman.sh` has two release commands. Both build or copy every platform
(`linux/amd64` and `linux/arm64` by default) and stop with an error if the target tag
already exists.

```bash
REPO=public.ecr.aws/<alias>/strands-agent

# 1. Build from a clean checkout of main and push a release candidate.
IMAGE_REPO=$REPO RC=rc.1 ./build-podman.sh release      # pushes v<version>-rc.1

# 2. Test the candidate: on a branch, set global.agentImage to $REPO:v<version>-rc.1,
#    let Argo CD roll the agents, and run the live suite (tests/live):
#    test_identity.py, test_delegation.py, and test_guardrails.py where guardrails are on.

# 3. Promote the tested candidate. Same digest, no rebuild.
IMAGE_REPO=$REPO RC=rc.1 ./build-podman.sh promote      # v<version> and latest

# 4. Set global.agentImage to $REPO:v<version> in a pull request.
```

`IMAGE_REPO=$REPO ./build-podman.sh release` without `RC` pushes `v<version>` directly.
`./build-podman.sh push` still builds one platform for a private ECR, for development.

## Container Image

**Base:** `python:3.11-slim-bookworm`  
**Architecture:** `linux/amd64`  
**Size:** ~150 MB compressed  
**User:** Non-root (UID 1000)  
**Port:** 8083  
**Health:** `/health` endpoint

**What's inside:**
- FastAPI + Uvicorn
- Strands Agents SDK with A2A support
- LiteLLM for gateway integration

## Testing

```bash
# Start server locally
uv run python -m app.main

# Test health endpoint
curl http://localhost:8083/health

# Test agent info
curl http://localhost:8083/info

# Test A2A message endpoint
curl -X POST http://localhost:8083/message \
  -H "Content-Type: application/json" \
  -d '{
    "message": {
      "role": "ROLE_USER",
      "parts": [{"text": "Hello"}],
      "messageId": "msg-1"
    }
  }'
```

See `TESTING.md` for detailed testing documentation including integration tests.

## Scaling

See the replica guidance under Deployment. Multi-replica A2A would need a shared
TaskStore (a2a-sdk ships `DatabaseTaskStore`) scoped per caller like
`app/a2a_isolation.py`'s `CallerScopedTaskStore`; that is not implemented.
`CONSISTENT_HASHING.md` describes an earlier kgateway-based approach that this
platform no longer deploys.

## Podman Support

Use Podman instead of Docker:

```bash
# Build
./build-podman.sh

# Run
podman run -p 8083:8083 -e AWS_REGION=us-west-2 strands-agent:latest

# Push to ECR
./build-podman.sh push
```

## Progressive Delivery

Deploy with Argo Rollouts for canary or blue-green deployments:

```bash
# See platform/oam/ for examples
kubectl apply -f platform/oam/example-strands-agent.yaml
```

## Troubleshooting

**Container won't start:**
```bash
docker logs strands-agent
```

**AWS auth issues:**
```bash
# Verify credentials
aws sts get-caller-identity

# Check pod identity
aws eks list-pod-identity-associations --cluster-name your-cluster
```

**LLM Gateway connection:**
```bash
# Test LiteLLM proxy
kubectl port-forward -n agentgateway-system svc/litellm-proxy 4000:4000
curl http://localhost:4000/v1/chat/completions \
  -H "Content-Type: application/json" \
  -H "Authorization: Bearer sk-1234" \
  -d '{"model": "claude-sonnet", "messages": [{"role": "user", "content": "test"}]}'
```

## References

- [Strands Agents](https://strandsagents.com/)
- [A2A Protocol](https://a2a-protocol.org/)
- [kgateway Consistent Hashing](https://kgateway.dev/docs/envoy/main/traffic-management/session-affinity/consistent-hashing/)
- [AgentGateway](https://agentgateway.dev/)
- [EKS Pod Identity](https://docs.aws.amazon.com/eks/latest/userguide/pod-identities.html)

## Documentation

- `ARCHITECTURE.md` - System architecture and request flow
- `CONSISTENT_HASHING.md` - Earlier kgateway consistent-hashing approach (not deployed by this platform)
- `TESTING.md` - Testing guide and integration tests
