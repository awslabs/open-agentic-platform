# browser-mcp: fronts AgentCore Browser as a StreamableHTTP MCP server.
#
# Browser-LESS by design: chrome-devtools-mcp attaches to the REMOTE AgentCore
# browser over CDP, so no Chromium is bundled. Node-only: the server, the AWS
# SigV4 signing and the MCP plumbing are all one Node app, and the only child
# process is the pinned chrome-devtools-mcp (which is a CLI, not a library).
#
# Pinned base by digest for supply-chain immutability.
#
# Debian bookworm rather than Alpine: we publish this image, so we redistribute
# every package in it, and Debian ships the full per-package notice texts under
# /usr/share/doc/*/copyright, which documents the licensing of its OS packages.
# Alpine's apk database records only a licence identifier per package and no
# notice texts. (Neither covers the Node binary, which the official image
# unpacks into /usr/local, nor anything under node_modules.)
#
# From the ECR Public mirror of the Docker official images rather than docker.io:
# same content, served by AWS, so anonymous pulls are not subject to Docker Hub's
# anonymous pull limit, which matters for repeated and CI builds. What makes the
# base reproducible is the @sha256 pin, not the registry.
#
# Node 26 (Active LTS from 2026-10-28, security support to 2029-04-30) rather
# than 20, which left Maintenance LTS on 2026-04-30: the digest that pin
# resolved to was built 2026-04-22 and upstream no longer rebuilds the tag, so
# it only accumulates unpatched advisories, in the Debian packages and in the
# JavaScript libraries npm bundles alike. OpenSSL is linked into the Node
# binary, so it is not visible to an image scanner either way. Pinning is what
# makes the base reproducible; it is not what keeps it patched, so the major
# still has to be one upstream maintains.
FROM public.ecr.aws/docker/library/node:26-bookworm-slim@sha256:4a5807762790d6e489c993634938788d597859e636be4c5219f4f3690119ba2f

# We attach to a REMOTE browser over CDP, so puppeteer must NOT download a local
# Chromium (that would be the bulk of the image and is never used in connect mode).
ENV PUPPETEER_SKIP_DOWNLOAD=1 \
    PUPPETEER_SKIP_CHROMIUM_DOWNLOAD=true \
    NPM_CONFIG_UPDATE_NOTIFIER=false \
    NODE_ENV=production

# tini becomes PID 1 so orphaned grandchildren are reaped. Each chrome-devtools-mcp
# child spawns its own telemetry watchdog; when the child exits, that watchdog is
# re-parented to PID 1. Node does not wait() on processes it did not spawn, so as
# PID 1 it left one zombie per session (12 observed after ~11 sessions) which
# accumulate against the container's PID limit until nothing can fork. tini exists
# to do exactly this reaping, and also forwards signals so graceful shutdown is
# unaffected.
#
# apt-get upgrade patches CVEs in the base image's Debian packages, as the
# Python images do: the digest pin freezes them at the date it was built.
RUN apt-get -o APT::Update::Error-Mode=any update \
    && apt-get upgrade -y \
    && apt-get install -y --no-install-recommends tini \
    && rm -rf /var/lib/apt/lists/*

# Pinned chrome-devtools-mcp installed at build time: no npm fetch at runtime.
ARG CDP_MCP_VERSION=1.6.0
RUN npm install -g "chrome-devtools-mcp@${CDP_MCP_VERSION}" \
    && npm cache clean --force

WORKDIR /app

# Install deps from the lockfile for reproducibility, then drop npm's cache.
COPY package.json package-lock.json ./
RUN npm ci --omit=dev --no-audit --no-fund \
    && npm cache clean --force

COPY src ./src

# Non-root. groupadd/useradd rather than busybox addgroup/adduser, which took
# different flags; -r is the system-account equivalent of busybox -S.
#
# -m matters. busybox adduser created /home/app; useradd -r writes the path into
# passwd but never creates the directory, whatever login.defs says, so -m is
# required. The chrome-devtools-mcp child is spawned over stdio and inherits
# HOME, so a missing /home/app would turn any write under ~ into a runtime
# failure.
RUN groupadd -r -g 10001 app \
    && useradd -r -m -u 10001 -g app -s /usr/sbin/nologin app
USER 10001

ENV MCP_PORT=8000 \
    MCP_PATH=/mcp \
    CDP_MCP_VERSION=${CDP_MCP_VERSION}
EXPOSE 8000

# tini as PID 1, Node as its child: tini reaps the orphaned watchdogs.
# Debian's tini package installs to /usr/bin, where Alpine's installed to /sbin.
ENTRYPOINT ["/usr/bin/tini", "--"]
CMD ["node", "src/server.js"]
