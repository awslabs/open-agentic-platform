# Use uv's Python base image for fast dependency installation
FROM ghcr.io/astral-sh/uv:0.9.30-python3.13-bookworm-slim AS builder

WORKDIR /app

# Copy dependency files
COPY pyproject.toml ./

# Install dependencies using uv (much faster than pip)
RUN uv pip install --system --no-cache --prerelease=allow .

# Final stage.
#
# Same image, same digest, from the ECR Public mirror of the Docker official
# images instead of docker.io. The bits are identical, so this is a provenance
# change only: the mirror is served by AWS, so anonymous pulls are not subject
# to Docker Hub's anonymous pull limit. The base stays Debian bookworm, which
# carries the per-package notice texts under /usr/share/doc/*/copyright that
# this published image redistributes.
#
# The builder stage above still pulls from ghcr.io. Its layers do not ship, but
# the COPY --from=builder lines below carry /usr/local/bin and site-packages
# into this image. From the builder, what ships is uv (about 50 MB), uvx, the
# python3.13 launcher and the pip/pydoc/idle wrapper scripts, plus the
# builder's site-packages (its pip included) laid over the base's. The Python
# runtime itself does not come from the builder: the launcher loads
# libpython3.13.so.1.0 from this base, so the interpreter version is the one
# pinned here. Narrowing that copy is a behaviour change and belongs in its
# own commit.
FROM public.ecr.aws/docker/library/python:3.13-slim-bookworm@sha256:9d7f287598e1a5a978c015ee176d8216435aaf335ed69ac3c38dd1bbb10e8d64

# Patch CVEs in base image system packages
RUN apt-get -o APT::Update::Error-Mode=any update && \
    apt-get upgrade -y && \
    rm -rf /var/lib/apt/lists/*

WORKDIR /app

# Copy installed packages from builder
COPY --from=builder /usr/local/lib/python3.13/site-packages /usr/local/lib/python3.13/site-packages
COPY --from=builder /usr/local/bin /usr/local/bin

# Copy application code
COPY app/ ./app/

# Create non-root user
RUN useradd -m -u 1000 appuser && \
    chown -R appuser:appuser /app

USER appuser

# Expose port
EXPOSE 8083

# Health check
HEALTHCHECK --interval=30s --timeout=10s --start-period=5s --retries=3 \
    CMD python -c "import urllib.request; urllib.request.urlopen('http://localhost:8083/ping')"

# Run application
CMD ["python", "-m", "app.main"]
