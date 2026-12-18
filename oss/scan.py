#!/usr/bin/env python3
"""Analyze step of the attribution pipeline.

Resolves the application dependency tree of one component and writes, in a work
directory:

  analyzer-result.json  subset of the ORT analyzer result format
  src/<type>/<namespace>/<name>/<version>/  licence files, in a layout modelled on
                        the ORT downloader's, without its percent-encoding
  extras.json           components the image ships outside that tree
  meta.json             base image of the final stage, read from the Dockerfile

This script is not ORT and does not run it. It writes a subset of the ORT analyzer
result format and of the ORT downloader layout, and applies oss/ort/curations.yml
itself. The renderer (attribution/render.py) reads only these files, but it has
only ever read this script's output: replacing this script with ORT needs the
changes listed under "Swapping in ORT" in oss/README.md.

Usage: scan.py <repo_root> <component> <work_dir>
"""

from __future__ import annotations

import json
import re
import shutil
import subprocess
import sys
from email.parser import Parser
from pathlib import Path

LICENSE_FILE_RE = re.compile(r"^(LICEN[CS]E|COPYING|NOTICE)([.\-_].*)?$", re.IGNORECASE)
THIRD_PARTY_RE = re.compile(r"^THIRD[_-]?PARTY[_-]?NOTICES?(\..*)?$", re.IGNORECASE)

# Trove classifiers seen in Python metadata, mapped to SPDX identifiers. Used only
# when a package declares neither License-Expression nor a short License field.
# Only classifiers that name one SPDX licence are mapped: "BSD License" covers
# several BSD variants. A package with any unmapped licence classifier is left
# without a declared licence and needs a curation in oss/ort/curations.yml.
CLASSIFIER_SPDX = {
    "License :: OSI Approved :: Apache Software License": "Apache-2.0",
    "License :: OSI Approved :: MIT License": "MIT",
    "License :: OSI Approved :: ISC License (ISCL)": "ISC",
    "License :: OSI Approved :: Python Software Foundation License": "PSF-2.0",
    "License :: OSI Approved :: Mozilla Public License 2.0 (MPL 2.0)": "MPL-2.0",
    "License :: OSI Approved :: GNU Lesser General Public License v2 or later (LGPLv2+)": "LGPL-2.0-or-later",
    "License :: OSI Approved :: GNU Lesser General Public License v3 (LGPLv3)": "LGPL-3.0-only",
    "License :: Public Domain": "LicenseRef-Public-Domain",
    "License :: OSI Approved :: The Unlicense (Unlicense)": "Unlicense",
}


# Free-text licence names seen in package metadata, mapped to SPDX identifiers.
# This is a small subset of the declared-licence mapping that the ORT analyzer applies.
DECLARED_SPDX = {
    "Apache 2.0": "Apache-2.0",
    "Apache License 2.0": "Apache-2.0",
    "Apache License, Version 2.0": "Apache-2.0",
    "Apache Software License": "Apache-2.0",
    "MIT License": "MIT",
    "3-Clause BSD License": "BSD-3-Clause",
    "BSD 3-Clause License": "BSD-3-Clause",
}


def die(msg: str) -> None:
    print(f"scan.py: {msg}", file=sys.stderr)
    sys.exit(1)


def run(cmd: list[str], cwd: Path | None = None) -> None:
    print("+ " + " ".join(cmd), file=sys.stderr)
    result = subprocess.run(cmd, cwd=cwd)
    if result.returncode != 0:
        die(f"command failed with exit code {result.returncode}: {' '.join(cmd)}")


def normalize_pypi(name: str) -> str:
    return re.sub(r"[-_.]+", "-", name).lower()


# --------------------------------------------------------------------------- Dockerfile


def dockerfile_stages(dockerfile: Path) -> list[str]:
    """Return the image reference of every FROM line, in order."""
    images = []
    for line in dockerfile.read_text().splitlines():
        m = re.match(r"^\s*FROM\s+(?:--platform=\S+\s+)?(\S+)", line, re.IGNORECASE)
        if m:
            images.append(m.group(1))
    if not images:
        die(f"no FROM line in {dockerfile}")
    return images


def dockerfile_arg(dockerfile: Path, name: str) -> str:
    m = re.search(rf"^\s*ARG\s+{re.escape(name)}=(\S+)", dockerfile.read_text(), re.MULTILINE)
    if not m:
        die(f"ARG {name} with a default value not found in {dockerfile}")
    return m.group(1).strip("\"'")


def builder_uv_version(dockerfile: Path) -> str:
    for image in dockerfile_stages(dockerfile):
        m = re.match(r"^ghcr\.io/astral-sh/uv:(\d+\.\d+\.\d+)", image)
        if m:
            return m.group(1)
    die(f"no ghcr.io/astral-sh/uv:<version> stage in {dockerfile}")
    return ""  # unreachable


# --------------------------------------------------------------------------- helpers


def copy_license_files(files: list[tuple[Path, str]], dest: Path) -> None:
    """Copy (source, relative name) pairs into dest, creating it only if needed."""
    for src, rel in files:
        target = dest / rel
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(src, target)


def ort_package(pkg_type: str, namespace: str, name: str, version: str,
                license_expr: str | None, homepage: str, vcs: str) -> dict:
    if license_expr:
        license_expr = DECLARED_SPDX.get(license_expr, license_expr)
    return {
        "id": f"{pkg_type}:{namespace}:{name}:{version}",
        "homepage_url": homepage or "",
        "source_artifact": {"url": ""},
        "vcs_processed": {"url": vcs or ""},
        "declared_licenses_processed": (
            {"spdx_expression": license_expr} if license_expr else {}
        ),
    }


def static_extra(extra: dict) -> dict:
    """A component described in components.json, with a link to its licence text."""
    return {k: extra[k] for k in ("name", "version", "license", "url", "note")}


# --------------------------------------------------------------------------- Python


def python_license(meta) -> str | None:
    expr = meta.get("License-Expression")
    if expr:
        return expr.strip()
    lic = (meta.get("License") or "").strip()
    if lic and "\n" not in lic and len(lic) <= 60 and lic.upper() != "UNKNOWN":
        return lic
    classifiers = [c for c in meta.get_all("Classifier") or []
                   if c.startswith("License ::") and c != "License :: OSI Approved"]
    if any(c not in CLASSIFIER_SPDX for c in classifiers):
        # An unmapped licence classifier: guessing from the others would drop it.
        return None
    spdx = sorted({CLASSIFIER_SPDX[c] for c in classifiers})
    if spdx:
        return " OR ".join(spdx) if len(spdx) > 1 else spdx[0]
    return None


def python_urls(meta) -> tuple[str, str]:
    homepage = meta.get("Home-page") or ""
    vcs = ""
    for entry in meta.get_all("Project-URL") or []:
        label, _, url = entry.partition(",")
        label = label.strip().lower()
        url = url.strip()
        if not homepage and label in ("homepage", "home", "documentation"):
            homepage = url
        if not vcs and label in ("source", "source code", "repository", "code", "github"):
            vcs = url
    return homepage, vcs


def scan_site_packages(site: Path, work: Path, skip: set[str]) -> list[dict]:
    packages = []
    for dist_info in sorted(site.glob("*.dist-info")):
        meta = Parser().parsestr((dist_info / "METADATA").read_text(encoding="utf-8"))
        name, version = meta["Name"], meta["Version"]
        if normalize_pypi(name) in skip:
            continue
        files = []
        for path in sorted(dist_info.rglob("*")):
            if path.is_file() and (
                "licenses" in path.relative_to(dist_info).parts
                or LICENSE_FILE_RE.match(path.name)
            ):
                files.append((path, str(path.relative_to(dist_info))))
        copy_license_files(files, work / "src" / "PyPI" / "unknown" / name / version)
        homepage, vcs = python_urls(meta)
        packages.append(ort_package("PyPI", "", name, version, python_license(meta),
                                    homepage, vcs))
    return packages


def uv_install(target: Path, python_version: str, extra_args: list[str],
               requirement: str) -> None:
    run(["uv", "pip", "install", "--quiet", "--target", str(target),
         "--python", python_version, "--python-platform", "linux",
         *extra_args, requirement])


def analyze_python_uv(repo: Path, comp: dict, work: Path) -> tuple[list[dict], list[dict]]:
    app = repo / comp["path"]
    pyproject = (app / "pyproject.toml").read_text()
    m = re.search(r'^name\s*=\s*"([^"]+)"', pyproject, re.MULTILINE)
    if not m:
        die(f"project name not found in {app / 'pyproject.toml'}")
    own_name = normalize_pypi(m.group(1))

    site = work / "site-packages"
    uv_install(site, comp["python_version"], comp.get("uv_install_args", []), str(app))
    packages = scan_site_packages(site, work, {own_name})

    extras = []
    for extra in comp.get("extras", []):
        if extra["kind"] == "pypi":
            if extra["version_from"] != "builder-image-tag":
                die(f"unsupported version_from: {extra['version_from']}")
            version = builder_uv_version(app / "Dockerfile")
            extra_site = work / f"extra-{extra['name']}"
            uv_install(extra_site, comp["python_version"], [],
                       f"{extra['name']}=={version}")
            pkgs = [p for p in scan_site_packages(extra_site, work, set())
                    if normalize_pypi(p["id"].split(":")[2]) == normalize_pypi(extra["name"])]
            extras.append({"name": extra["name"], "note": extra["note"], "packages": pkgs})
        elif extra["kind"] == "static":
            extras.append(static_extra(extra))
        else:
            die(f"unsupported extra kind for python-uv: {extra['kind']}")
    return packages, extras


# --------------------------------------------------------------------------- npm


def npm_name_from_key(key: str) -> str:
    return key.rsplit("node_modules/", 1)[-1]


def npm_split(name: str) -> tuple[str, str]:
    if name.startswith("@"):
        scope, _, base = name.partition("/")
        return scope, base
    return "", name


def npm_urls(pkg_json: dict) -> tuple[str, str]:
    homepage = pkg_json.get("homepage") or ""
    repo = pkg_json.get("repository") or ""
    if isinstance(repo, dict):
        repo = repo.get("url") or ""
    return homepage, repo


def npm_license(entry: dict, pkg_json: dict) -> str | None:
    """The `license` field of the lockfile entry, else of the installed package.json.

    npm copies `license` into the lockfile from the registry, and not every npm
    version does it for every package: npm 10.5 (Node 18) leaves it out for
    chrome-devtools-mcp@1.6.0, whose package.json declares Apache-2.0. A package.json
    may still use the deprecated object form {"type": ..., "url": ...}. The
    deprecated `licenses` array is not read: such a package needs a curation.
    """
    lic = entry.get("license") or pkg_json.get("license")
    if isinstance(lic, dict):
        lic = lic.get("type")
    if isinstance(lic, str) and lic.strip():
        return lic.strip()
    return None


def scan_npm_tree(project: Path, work: Path) -> list[dict]:
    """Read the lockfile of an installed project; licence data and files from node_modules."""
    lock = json.loads((project / "package-lock.json").read_text())
    if lock.get("lockfileVersion", 0) < 2:
        die(f"{project / 'package-lock.json'}: lockfileVersion 2 or later is required")
    seen = {}
    for key, entry in sorted(lock["packages"].items()):
        if not key or entry.get("dev") or entry.get("link"):
            continue
        name = entry.get("name") or npm_name_from_key(key)
        version = entry["version"]
        if (name, version) in seen:
            continue
        pkg_dir = project / key
        pkg_json = {}
        if (pkg_dir / "package.json").is_file():
            pkg_json = json.loads((pkg_dir / "package.json").read_text())
        files = []
        if pkg_dir.is_dir():
            files = [(p, p.name) for p in sorted(pkg_dir.iterdir())
                     if p.is_file() and LICENSE_FILE_RE.match(p.name)]
            # Notices for third-party code bundled into the package's own build
            # output, outside its own nested node_modules.
            files += [(p, str(p.relative_to(pkg_dir))) for p in sorted(pkg_dir.rglob("*"))
                      if p.is_file() and THIRD_PARTY_RE.match(p.name)
                      and "node_modules" not in p.relative_to(pkg_dir).parts]
        namespace, base = npm_split(name)
        copy_license_files(files, work / "src" / "NPM" / (namespace or "unknown") / base / version)
        homepage, vcs = npm_urls(pkg_json)
        seen[(name, version)] = ort_package("NPM", namespace, base, version,
                                            npm_license(entry, pkg_json), homepage, vcs)
    return [seen[k] for k in sorted(seen)]


def analyze_npm(repo: Path, comp: dict, work: Path) -> tuple[list[dict], list[dict]]:
    app = repo / comp["path"]
    project = work / "npm-app"
    project.mkdir(parents=True)
    for name in ("package.json", "package-lock.json"):
        shutil.copyfile(app / name, project / name)
    run(["npm", "ci", "--omit=dev", "--ignore-scripts", "--no-audit", "--no-fund",
         "--loglevel=error"], cwd=project)
    packages = scan_npm_tree(project, work)

    extras = []
    for extra in comp.get("extras", []):
        if extra["kind"] == "static":
            extras.append(static_extra(extra))
            continue
        if extra["kind"] != "npm-global":
            die(f"unsupported extra kind for npm: {extra['kind']}")
        prefix, _, arg = extra["version_from"].partition(":")
        if prefix != "dockerfile-arg":
            die(f"unsupported version_from: {extra['version_from']}")
        version = dockerfile_arg(app / "Dockerfile", arg)
        gproj = work / f"extra-{extra['name']}"
        gproj.mkdir(parents=True)
        (gproj / "package.json").write_text(json.dumps(
            {"name": "attribution-extra", "private": True,
             "dependencies": {extra["name"]: version}}))
        run(["npm", "install", "--omit=dev", "--ignore-scripts", "--no-audit", "--no-fund",
             "--loglevel=error"], cwd=gproj)
        extras.append({"name": f"{extra['name']}@{version}", "note": extra["note"],
                       "packages": scan_npm_tree(gproj, work)})
    return packages, extras


# --------------------------------------------------------------------------- curations


def load_curations(path: Path) -> dict[str, dict]:
    """Read oss/ort/curations.yml (ORT package curation format)."""
    if not path.is_file():
        return {}
    import yaml  # provided by run.sh through `uv run --with pyyaml`
    entries = yaml.safe_load(path.read_text()) or []
    return {e["id"]: e["curations"] for e in entries}


def apply_curations(packages: list[dict], curations: dict[str, dict]) -> set[str]:
    used = set()
    for pkg in packages:
        cur = curations.get(pkg["id"])
        if cur and cur.get("concluded_license"):
            pkg["concluded_license"] = cur["concluded_license"]
            used.add(pkg["id"])
    return used


def stale_curations(packages: list[dict], curations: dict[str, dict]) -> list[str]:
    """Curations for a package of this tree that name a version the tree does not have.

    Curation ids are exact versions, so after a version bump the curation stops
    applying and the package shows its declared licence again. That is reported
    here so the curation is reviewed. A curation whose package is absent from the
    tree is not reported: curations.yml is shared by every component, so most of
    its entries are absent from any one tree, and a typo in the name cannot be told
    apart from that.
    """
    ids = {pkg["id"] for pkg in packages}
    versions: dict[str, set[str]] = {}
    for pkg_id in ids:
        coords, _, version = pkg_id.rpartition(":")
        versions.setdefault(coords, set()).add(version)
    stale = []
    for cur_id in sorted(curations):
        coords, _, version = cur_id.rpartition(":")
        if cur_id not in ids and coords in versions:
            stale.append(f"{cur_id} (the tree has version "
                         f"{', '.join(sorted(versions[coords]))})")
    return stale


def undeclared(packages: list[dict]) -> list[str]:
    """Ids of the packages with neither a declared licence nor a curation.

    render.py would write `not declared` for them, which is not an acceptable
    statement in a published attribution document.
    """
    return sorted(p["id"] for p in packages
                  if not p["declared_licenses_processed"] and not p.get("concluded_license"))


# --------------------------------------------------------------------------- main

ANALYZERS = {"python-uv": analyze_python_uv, "npm": analyze_npm}


def main() -> None:
    if len(sys.argv) != 4:
        die("usage: scan.py <repo_root> <component> <work_dir>")
    repo, component, work = Path(sys.argv[1]).resolve(), sys.argv[2], Path(sys.argv[3])
    components = json.loads((repo / "oss" / "components.json").read_text())
    if component not in components:
        die(f"unknown component '{component}'; known: {', '.join(sorted(components))}")
    comp = components[component]
    if comp["ecosystem"] not in ANALYZERS:
        die(f"unsupported ecosystem: {comp['ecosystem']}")
    if work.exists() and any(work.iterdir()):
        die(f"work directory {work} is not empty")
    work.mkdir(parents=True, exist_ok=True)

    packages, extras = ANALYZERS[comp["ecosystem"]](repo, comp, work)
    curations = load_curations(repo / "oss" / "ort" / "curations.yml")
    every_package = packages + [p for e in extras for p in e.get("packages", [])]
    apply_curations(every_package, curations)
    stale = stale_curations(every_package, curations)
    if stale:
        die("curation for a version this tree does not have; check the package's "
            "licence at the new version and update the id in oss/ort/curations.yml: "
            + "; ".join(stale))
    missing = undeclared(every_package)
    if missing:
        die("no licence in the package metadata and no curation; check the package's "
            "licence file and add a curation to oss/ort/curations.yml: "
            + "; ".join(missing))

    stages = dockerfile_stages(repo / comp["path"] / "Dockerfile")
    (work / "analyzer-result.json").write_text(json.dumps(
        {"analyzer": {"result": {"packages": packages}}}, indent=2, sort_keys=True))
    (work / "extras.json").write_text(json.dumps(extras, indent=2, sort_keys=True))
    (work / "meta.json").write_text(json.dumps(
        {"component": component, "path": comp["path"], "base_image": stages[-1],
         "ecosystem": comp["ecosystem"]}, indent=2, sort_keys=True))
    print(f"scan.py: {len(packages)} packages, {len(extras)} extra components", file=sys.stderr)


if __name__ == "__main__":
    main()
