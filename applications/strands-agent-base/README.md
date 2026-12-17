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

### Publishing a release image (agent guardrails e2e)

The default agent image, `global.agentImage` in
`gitops/addons/charts/oam-agent-components/values.yaml`, stays at `v1.7.0` until the public
v1.8.0 image is published from main. A follow-up pull request then bumps the default. A tag is
built from `version` in `pyproject.toml` (`IMAGE_TAG` defaults to `v<version>`) and is
never overwritten, so the tag must be pushed once before any cluster uses it. Agents with
`guardrails.enabled` need v1.8.0 or later; they send their ServiceAccount token on model
calls and an older image does not. Until the default is bumped, set `global.agentImage` per
cluster (or the agent's own image) to a v1.8.0 build, otherwise guarded model calls get 401.

```bash
# Build and push to the registry your cluster pulls from (ECR). AWS_ACCOUNT_ID and
# AWS_REGION default to your current credentials and AWS_DEFAULT_REGION.
./build.sh push                    # or ./build-podman.sh push

# The scripts build one platform per run (PLATFORM, default linux/amd64). If the
# cluster mixes amd64 and arm64 nodes, publish one multi-platform tag instead:
docker buildx build --platform linux/amd64,linux/arm64 --push \
  -t "<account>.dkr.ecr.<region>.amazonaws.com/strands-agent:v1.8.0" .
```

Then set `global.agentImage` for that cluster to the pushed reference
(`<account>.dkr.ecr.<region>.amazonaws.com/strands-agent:v1.8.0`) in the cluster's
oam-agent-components values. Bump the chart default to the new tag in a follow-up
once it is pushed, so it matches `version` here (the "image version line" in `build.sh`). Build and push are not part of any automated check in this repo.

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
