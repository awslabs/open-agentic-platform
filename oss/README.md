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

Requirements: `python3`, `uv`, Node.js 26 with the `npm` it bundles, and network
access to PyPI and the npm registry. No JVM and no container runtime are needed.
Node 26 is the major of the `browser-mcp` base image and of the CI workflow, so the
`chrome-devtools-mcp` extra is resolved with the npm major the image ships and the
document matches the one CI checks.

`scan.py` and `render.py` have unit tests for licence parsing and mapping,
site-packages and npm tree reading, curations, the licence-file search, the OS-layer
note, package sections and ordering. Run them with
`uv run --no-project --with pytest pytest oss/tests`. The end-to-end generation is
not tested; it is checked by regenerating and reviewing the diff.

## How it works

`run.sh` runs two steps per component:

1. **Analyze** (`scan.py`). It resolves the application dependency tree and writes,
   in a temporary work directory:
   - `analyzer-result.json`, a subset of the result format of the
     [OSS Review Toolkit (ORT)](https://github.com/oss-review-toolkit/ort) analyzer;
   - `src/<type>/<namespace>/<name>/<version>/`, the licence files of each package,
     in a directory layout modelled on the ORT downloader's, without its
     percent-encoding of names;
   - `extras.json`, the components the image ships outside the package manager
     tree (see below).
2. **Render** (`attribution/render.py`). It turns those files into Markdown.

The analyzer per ecosystem:

| Ecosystem | Source of the dependency tree | Source of licence data |
|---|---|---|
| Python (`uv`) | `uv pip install --target` of the component's `pyproject.toml`, with the same flags as its Dockerfile | `*.dist-info/METADATA` and the licence files in each `*.dist-info` |
| npm | `package-lock.json`, runtime entries only (`dev` entries dropped) | `license` field of the lockfile, else of the installed `package.json`; licence files from `npm ci --omit=dev --ignore-scripts` |

The `strands-agent-base` Dockerfile installs from `pyproject.toml` with no lockfile,
so the Python tree is the one uv resolves on the generation date, not necessarily
the one in a given image build. uv resolves it for x86_64 Linux
(`--python-platform linux`); an arm64 build could pull different platform-specific
wheels or markers. The same holds for the `chrome-devtools-mcp` extra of
`browser-mcp`: the Dockerfile installs it with `npm install -g` and no lockfile, so
its dependency tree is the one npm resolves on the generation date.

Free-text licence names such as `Apache 2.0` are mapped to SPDX identifiers in
`scan.py`. When a package's metadata has no usable licence value, `scan.py` fails and names
the package; add a curation to `ort/curations.yml` (ORT package curation format)
with the file that supports it.
Curation ids are exact versions and exact names. When a component's tree has a
curated package but not at the curated version, `scan.py` fails and names the
curation, so the licence is checked again at the new version before the document is
regenerated. If the tree holds the curated version and another one, nothing fails and
the other version keeps its declared licence. A curation whose name no longer matches
(a typo, or an upstream spelling change: `-` against `_`, or a change of case) is
not detected and silently stops applying.

### Swapping in ORT

ORT is not used here. `scan.py` is a Python analyzer that writes a subset of the ORT
analyzer result format and of the ORT downloader layout, and `render.py` has only
ever read that output. ORT itself has not been run against this renderer (it needs a
JVM, which the generation host does not have), so the ORT path is untested.

Replacing `scan.py` with `ort analyze` and `ort download` would still require:

- a JVM and an ORT installation on the generation host and in the CI workflow;
- `meta.json` and `extras.json`, which ORT does not produce, still written by
  `scan.py` or by another step;
- the curations in `ort/curations.yml` passed to ORT, since `scan.py` currently
  applies them itself, and a replacement for its check that fails on a curation
  whose package is at another version;
- changes to `render.py`: ORT percent-encodes the directory names of its download
  layout (for example `@aws-sdk` becomes `%40aws-sdk`), which `render.py` does not do,
  and `ort download` writes the full source tree of each package, from which
  `render.py` collects every matching file at any depth, and every file when no
  `LICENSE`, `LICENCE` or `COPYING` file exists;
- regenerating the documents and reviewing the differences.

`run.sh` keeps the analyze step in one function, `analyze()`, which is where ORT
would be called.

## Scope of the documents

Each document covers the application dependency tree that the image installs from
PyPI or npm, plus the extra components listed in `oss/components.json` that the
Dockerfile copies or installs outside that tree (for example the `uv` binaries copied
from a builder stage, or a package installed with `npm install -g`).

It does not list the operating system packages installed by the distribution's
package manager: neither those of the base image nor those the Dockerfile installs
with it (for example `tini`, installed with `apt-get install` in the `browser-mcp`
Dockerfile). Both pilot images are Debian-based, and each of those packages ships
its notice in `/usr/share/doc/<package>/copyright` inside the image. Each document
names its base image and states this at the top. (`render.py` also has a note for
Alpine-based images, which no current component uses.)

## Updating

Run `bash oss/run.sh -s <component>` after changing a dependency and commit the
regenerated `ATTRIBUTION.md`. The `OSS attribution` workflow does the same on manual
dispatch and opens one pull request per component.

On every pull request that touches `oss/` or a pilot image's `Dockerfile`,
`pyproject.toml`, `package.json` or `package-lock.json`, the workflow also runs the
unit tests and regenerates `applications/browser-mcp/ATTRIBUTION.md`, and fails when
the committed document differs. `strands-agent-base` is not compared that way: it has
no lockfile, so its document changes with every matching PyPI release.
