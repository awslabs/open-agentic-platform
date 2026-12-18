#!/bin/bash
set -e

# Build script for Strands agent using Podman
# Builds for AMD64 platform (compatible with AWS EKS, ECS, etc.)

IMAGE_NAME="${IMAGE_NAME:-strands-agent}"
# THE IMAGE VERSION LINE. The default tag is v<version> from this package's
# pyproject.toml, and it must stay in step with exactly two other places:
#   - version in applications/strands-agent-base/pyproject.toml (the source read here)
#   - global.agentImage in gitops/addons/charts/oam-agent-components/values.yaml,
#     the platform's default agent image
# A published strands-agent image is built only from an OAP release tag, its tag
# matches pyproject.toml, and it is never overwritten. IMAGE_TAG overrides the
# default for local or test builds.
PYPROJECT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/pyproject.toml"
VERSION="$(sed -n 's/^version = "\(.*\)"$/\1/p' "$PYPROJECT" | head -n 1)"
if [ -z "$VERSION" ]; then
    echo "ERROR: no version found in $PYPROJECT" >&2
    exit 1
fi
IMAGE_TAG="${IMAGE_TAG:-v${VERSION}}"
PLATFORM="${PLATFORM:-linux/amd64}"
COMMAND="${1:-build}"
NO_CACHE=""

# Check for clean flag
if [ "$1" = "clean" ] || [ "$2" = "clean" ]; then
    NO_CACHE="--no-cache"
    echo "🧹 Clean build enabled (no cache)"
    if [ "$1" = "clean" ]; then
        COMMAND="${2:-build}"
    fi
fi

echo "========================================="
echo "Building Strands Agent with Podman"
echo "========================================="
echo "Image: ${IMAGE_NAME}:${IMAGE_TAG}"
echo "Platform: ${PLATFORM}"
echo "Command: ${COMMAND}"
echo "========================================="

# Check if podman is installed
if ! command -v podman &> /dev/null; then
    echo "ERROR: podman is not installed"
    echo "Install podman: https://podman.io/getting-started/installation"
    exit 1
fi

# Publish a release image: multi-arch, never overwritten.
#
#   IMAGE_REPO=public.ecr.aws/<alias>/strands-agent RC=rc.1 ./build-podman.sh release
#       builds linux/amd64 + linux/arm64 from a clean checkout and pushes v<version>-rc.1
#   IMAGE_REPO=... RC=rc.1 ./build-podman.sh promote
#       after the rc passed the live tests: copies it, same digest, to v<version> and latest
#
# Without RC, release pushes v<version> directly. Either command stops with an error if
# the target tag already exists, so a published tag is never replaced. PLATFORMS
# overrides the platform list.
if [ "$COMMAND" = "release" ] || [ "$COMMAND" = "promote" ]; then
    if [ -z "$IMAGE_REPO" ]; then
        echo "ERROR: set IMAGE_REPO, for example public.ecr.aws/<alias>/strands-agent" >&2
        exit 1
    fi
    for tool in podman skopeo; do
        command -v "$tool" >/dev/null || { echo "ERROR: $tool is not installed" >&2; exit 1; }
    done
    RELEASE_TAG="v${VERSION}${RC:+-${RC}}"
    tag_exists() { skopeo inspect --raw "docker://${IMAGE_REPO}:$1" >/dev/null 2>&1; }
    REGISTRY="${IMAGE_REPO%%/*}"
    if [ "$REGISTRY" = "public.ecr.aws" ]; then
        aws ecr-public get-login-password --region us-east-1 | \
            podman login --username AWS --password-stdin public.ecr.aws
    fi
fi

if [ "$COMMAND" = "release" ]; then
    SRC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
    if [ -n "$(git -C "$SRC_DIR" status --porcelain -- .)" ]; then
        echo "ERROR: uncommitted changes under $SRC_DIR; a release is built from a commit" >&2
        exit 1
    fi
    if tag_exists "$RELEASE_TAG"; then
        echo "ERROR: ${IMAGE_REPO}:${RELEASE_TAG} already exists; published tags are never overwritten" >&2
        exit 1
    fi
    REVISION="$(git -C "$SRC_DIR" rev-parse HEAD)"
    PLATFORMS="${PLATFORMS:-linux/amd64,linux/arm64}"
    # A unique local name: a short name can resolve to a pulled remote image.
    LOCAL="localhost/strands-agent-release:${RELEASE_TAG}"
    echo "Releasing ${IMAGE_REPO}:${RELEASE_TAG} for ${PLATFORMS} from ${REVISION}"
    podman manifest rm "$LOCAL" >/dev/null 2>&1 || true
    # --format docker keeps the Dockerfile HEALTHCHECK, which the OCI format drops.
    podman build ${NO_CACHE} --format docker --platform "$PLATFORMS" --manifest "$LOCAL" \
        --label "org.opencontainers.image.revision=${REVISION}" \
        --label "org.opencontainers.image.version=${RELEASE_TAG}" \
        -f Dockerfile "$SRC_DIR"
    podman manifest push --all --format v2s2 "$LOCAL" "docker://${IMAGE_REPO}:${RELEASE_TAG}"
    echo "Pushed ${IMAGE_REPO}:${RELEASE_TAG}:"
    skopeo inspect --raw "docker://${IMAGE_REPO}:${RELEASE_TAG}" | \
        python3 -c 'import json,sys; [print(" ", m["platform"]["os"]+"/"+m["platform"]["architecture"], m["digest"]) for m in json.load(sys.stdin)["manifests"]]'
    exit 0
fi

if [ "$COMMAND" = "promote" ]; then
    if [ -z "$RC" ]; then
        echo "ERROR: set RC to the tested candidate, for example RC=rc.1" >&2
        exit 1
    fi
    FINAL_TAG="v${VERSION}"
    tag_exists "$RELEASE_TAG" || { echo "ERROR: ${IMAGE_REPO}:${RELEASE_TAG} does not exist" >&2; exit 1; }
    if tag_exists "$FINAL_TAG"; then
        echo "ERROR: ${IMAGE_REPO}:${FINAL_TAG} already exists; published tags are never overwritten" >&2
        exit 1
    fi
    skopeo copy --all "docker://${IMAGE_REPO}:${RELEASE_TAG}" "docker://${IMAGE_REPO}:${FINAL_TAG}"
    skopeo copy --all "docker://${IMAGE_REPO}:${FINAL_TAG}" "docker://${IMAGE_REPO}:latest"
    echo "Promoted ${IMAGE_REPO}:${RELEASE_TAG} to ${FINAL_TAG} and latest."
    echo "Next: set global.agentImage in gitops/addons/charts/oam-agent-components/values.yaml to ${IMAGE_REPO}:${FINAL_TAG}."
    exit 0
fi

# Build the image
if [ "$COMMAND" = "build" ] || [ "$COMMAND" = "push" ]; then
    # Check podman version
    PODMAN_VERSION=$(podman --version | awk '{print $3}')
    echo "Podman version: ${PODMAN_VERSION}"
    
    echo ""
    echo "Building image for ${PLATFORM}..."
    podman build \
        --platform "${PLATFORM}" \
        --format docker \
        ${NO_CACHE} \
        -t "${IMAGE_NAME}:${IMAGE_TAG}" \
        -f Dockerfile \
        .
    
    # Verify the built image
    echo ""
    echo "Verifying image architecture..."
    ARCH=$(podman inspect "${IMAGE_NAME}:${IMAGE_TAG}" --format '{{.Architecture}}')
    OS=$(podman inspect "${IMAGE_NAME}:${IMAGE_TAG}" --format '{{.Os}}')
    echo "Built image architecture: ${OS}/${ARCH}"
    
    if [ "${ARCH}" != "amd64" ]; then
        echo "WARNING: Image was built for ${ARCH}, expected amd64"
        echo "This may cause issues when deploying to AWS (x86_64 instances)"
    fi
    
    echo ""
    echo "Build completed successfully!"
fi

# Push to ECR
if [ "$COMMAND" = "push" ]; then
    echo ""
    echo "========================================="
    echo "Pushing to Amazon ECR"
    echo "========================================="
    
    # Check for required environment variables
    if [ -z "$AWS_ACCOUNT_ID" ]; then
        echo "Getting AWS Account ID..."
        AWS_ACCOUNT_ID=$(aws sts get-caller-identity --query 'Account' --output text)
    fi
    
    if [ -z "$AWS_REGION" ]; then
        AWS_REGION="${AWS_DEFAULT_REGION:-us-west-2}"
        echo "Using AWS Region: ${AWS_REGION}"
    fi
    
    ECR_REPO="${AWS_ACCOUNT_ID}.dkr.ecr.${AWS_REGION}.amazonaws.com/${IMAGE_NAME}"
    
    echo "ECR Repository: ${ECR_REPO}"
    echo ""
    
    # Authenticate to ECR with Podman
    echo "Authenticating to ECR..."
    aws ecr get-login-password --region "${AWS_REGION}" | \
        podman login --username AWS --password-stdin \
        "${AWS_ACCOUNT_ID}.dkr.ecr.${AWS_REGION}.amazonaws.com"
    
    # Tag the image
    echo ""
    echo "Tagging image..."
    podman tag "${IMAGE_NAME}:${IMAGE_TAG}" "${ECR_REPO}:${IMAGE_TAG}"
    
    # Push the image
    echo ""
    echo "Pushing image to ECR..."
    
    # Try to create repository first (fallback for accounts without auto-creation)
    echo "Ensuring ECR repository exists..."
    if aws ecr describe-repositories --repository-names "${IMAGE_NAME}" --region "${AWS_REGION}" >/dev/null 2>&1; then
        echo "Repository '${IMAGE_NAME}' already exists"
    else
        echo "Creating repository '${IMAGE_NAME}'..."
        aws ecr create-repository \
            --repository-name "${IMAGE_NAME}" \
            --region "${AWS_REGION}" \
            --image-scanning-configuration scanOnPush=true \
            --encryption-configuration encryptionType=AES256 || {
            echo "Note: Repository creation failed, but will try push anyway (ECR may auto-create)"
        }
    fi
    
    echo ""
    echo "Pushing image..."
    podman push "${ECR_REPO}:${IMAGE_TAG}"
    
    echo ""
    echo "========================================="
    echo "Push completed successfully!"
    echo "========================================="
    echo "Image: ${ECR_REPO}:${IMAGE_TAG}"
    echo "Architecture: ${OS}/${ARCH}"
    echo ""
    echo "To use in Kubernetes:"
    echo "  image: ${ECR_REPO}:${IMAGE_TAG}"
    echo "========================================="
    exit 0
fi

# Show usage instructions
echo ""
echo "========================================="
echo "Build completed successfully!"
echo "========================================="
echo "Image: ${IMAGE_NAME}:${IMAGE_TAG}"
echo "Architecture: ${OS}/${ARCH}"
echo ""
echo "To run locally with podman:"
echo "  podman run -p 8083:8083 \\"
echo "    -e AWS_REGION=us-west-2 \\"
echo "    -e AWS_ACCESS_KEY_ID=\$AWS_ACCESS_KEY_ID \\"
echo "    -e AWS_SECRET_ACCESS_KEY=\$AWS_SECRET_ACCESS_KEY \\"
echo "    ${IMAGE_NAME}:${IMAGE_TAG}"
echo ""
echo "To test the container:"
echo "  podman run -d --name strands-test -p 8083:8083 \\"
echo "    -e AWS_REGION=us-west-2 ${IMAGE_NAME}:${IMAGE_TAG}"
echo "  curl http://localhost:8083/health"
echo "  podman stop strands-test && podman rm strands-test"
echo ""
echo "To push to ECR (auto-creates repository):"
echo "  ./build-podman.sh push"
echo ""
echo "To do a clean build (no cache):"
echo "  ./build-podman.sh clean"
echo "  ./build-podman.sh clean push"
echo ""
echo "Or with custom settings:"
echo "  IMAGE_NAME=my-agent IMAGE_TAG=v1.0.0 AWS_REGION=us-east-1 ./build-podman.sh push"
echo ""
echo "To save image as tar (for transfer):"
echo "  podman save -o ${IMAGE_NAME}.tar ${IMAGE_NAME}:${IMAGE_TAG}"
echo "========================================="
