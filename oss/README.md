# Open source attribution

This directory generates one `ATTRIBUTION.md` per published container image,
next to the image's source, for example
`applications/strands-agent-base/ATTRIBUTION.md`.

The layout follows the `oss/` tooling of
[aws-containers/retail-store-sample-app](https://github.com/aws-containers/retail-store-sample-app/tree/main/oss):
a driver script (`run.sh`), a renderer (`attribution/`) and a CI workflow
(`.github/workflows/oss.yml`) that opens a pull request when a document changes.

Pilot scope: `applications/strands-agent-base` (Python, `pyproject.toml`, installed
with uv) and `applications/browser-mcp` (Node, `package-lock.json`).

## Usage

```
bash oss/run.sh -s strands-agent-base
bash oss/run.sh -s browser-mcp
bash oss/run.sh -a            # every component in oss/components.json
```

Requirements: `python3`, `uv`, `node` and `npm`, and network access to PyPI and the
npm registry. No JVM and no container runtime are needed.

## How it works

`run.sh` runs two steps per component:

1. **Analyze** (`scan.py`). It resolves the application dependency tree and writes,
   in a temporary work directory:
   - `analyzer-result.json`, a subset of the result format of the
     [OSS Review Toolkit (ORT)](https://github.com/oss-review-toolkit/ort) analyzer;
   - `src/<type>/<namespace>/<name>/<version>/`, the licence files of each package,
     in the directory layout of the ORT downloader;
   - `extras.json`, the components the image ships outside the package manager
     tree (see below).
2. **Render** (`attribution/render.py`). It turns those files into Markdown.

The analyzer per ecosystem:

| Ecosystem | Source of the dependency tree | Source of licence data |
|---|---|---|
| Python (`uv`) | `uv pip install --target` of the component's `pyproject.toml`, with the same flags as its Dockerfile | `*.dist-info/METADATA` and the licence files in each `*.dist-info` |
| npm | `package-lock.json`, runtime entries only (`dev` entries dropped) | `license` field of the lockfile, licence files from `npm ci --omit=dev --ignore-scripts` |

Free-text licence names such as `Apache 2.0` are mapped to SPDX identifiers in
`scan.py`. When a package's metadata has no usable licence value, add a curation to
`ort/curations.yml` (ORT package curation format) with the file that supports it.

### Swapping in ORT

The renderer reads the ORT analyzer format and the ORT downloader layout, so ORT can
replace `scan.py` without touching the renderer: run `ort analyze` and
`ort download` into the same work directory and keep the `extras` step.
`run.sh` isolates the analyze step in one function, `analyze()`.

## Scope of the documents

Each document covers the application dependency tree that the image installs from
PyPI or npm, plus the extra components listed in `oss/components.json` that the
Dockerfile copies or installs outside that tree (for example the `uv` binaries copied
from a builder stage, or a package installed with `npm install -g`).

It does not list the operating system packages of the base image. Those packages
ship their own licence notices inside the image. On Debian-based images they are in
`/usr/share/doc/<package>/copyright`. Each document names its base image and states
this at the top.

## Updating

Run `bash oss/run.sh -s <component>` after changing a dependency and commit the
regenerated `ATTRIBUTION.md`. The `OSS attribution` workflow does the same on manual
dispatch and opens one pull request per component.
