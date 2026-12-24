#!/usr/bin/env python3
# Render step of the attribution pipeline: turns an ORT-format analyzer result and
# the downloaded licence files into ATTRIBUTION.md.
#
# Ported from oss/attribution/src/main.ts in aws-containers/retail-store-sample-app
# (https://github.com/aws-containers/retail-store-sample-app), licensed MIT-0.
# Kept from that file: the analyzer-result.json input and the fields read from it,
# the <type>:<namespace>:<name>:<version> package id, the "unknown" directory for an
# empty namespace, concluded licence before declared licence, the homepage-or-VCS
# and source-or-VCS URL choice, a recursive search of the package directory for
# licence files, the two introductory lines of the licence list, and the "----" /
# "### <name> @<version> - <url>" / "[Source code]" frame of each package section.
# Changed here:
# - Python standard library instead of TypeScript and npm packages.
# - The src/<type>/<namespace>/<name>/<version>/ path is built without the
#   percent-encoding that upstream applies to the namespace and name (scan.py writes
#   plain names), so it does not match the layout that `ort download` writes.
# - npm packages are shown as <namespace>/<name>, other types as <namespace>:<name>.
# - Every LICENSE, LICENCE or COPYING file found is included, each with its path, plus
#   every NOTICE and THIRD_PARTY_NOTICES file; when none of the first three exists,
#   every file in the directory tree except notices is included. Upstream includes
#   only the first matching LICENSE or LICENCE file it finds.
# - Each section states the declared licence and, when curated, the concluded one,
#   and licence texts are in fenced code blocks.
# - No licence text is fetched over the network, so the output depends only on the
#   input files. A package without a licence file is still listed, with a link to
#   its SPDX licence page when its licence is a single SPDX identifier and with no
#   link otherwise; upstream fetches a generic text or drops the package.
# - Packages are sorted by name (case-insensitive), then version (digit runs compared
#   as numbers).
# - A component name in the title, a scope section, a summary table and a section
#   for components shipped outside the package manager tree.
#
# Usage: render.py <work_dir> <output_file>

from __future__ import annotations

import json
import re
import sys
from pathlib import Path

LICENSE_RE = re.compile(r"^(LICENSE|LICENCE|COPYING)([.\-_].*)?$", re.IGNORECASE)
NOTICE_RE = re.compile(r"^(NOTICE|THIRD[_-]?PARTY[_-]?NOTICES?)($|\..*)", re.IGNORECASE)
ECOSYSTEM_LABEL = {"python-uv": "PyPI", "npm": "npm"}


def parse_id(pkg_id: str) -> tuple[str, str, str, str]:
    pkg_type, namespace, name, version = pkg_id.split(":", 3)
    return pkg_type, namespace, name, version


def display_name(namespace: str, name: str, pkg_type: str) -> str:
    if not namespace:
        return name
    return f"{namespace}/{name}" if pkg_type == "NPM" else f"{namespace}:{name}"


def license_name(pkg: dict) -> str | None:
    return pkg.get("concluded_license") or \
        pkg.get("declared_licenses_processed", {}).get("spdx_expression")


def read_text(path: Path) -> str:
    text = path.read_text(encoding="utf-8", errors="replace").replace("\r\n", "\n")
    return "\n".join(line.rstrip() for line in text.split("\n")).strip("\n")


def find_license_files(pkg_dir: Path) -> list[Path]:
    """Every licence file of the package (LICENSE, LICENSE-MIT, ...), then NOTICE.

    Upstream includes only the first matching LICENSE or LICENCE file it finds. A
    package with LICENSE-APACHE and LICENSE-MIT is listed here with both texts.
    """
    if not pkg_dir.is_dir():
        return []
    files = sorted(p for p in pkg_dir.rglob("*") if p.is_file())
    chosen = [p for p in files if LICENSE_RE.match(p.name)]
    if not chosen:
        # Files recorded under a dist-info licenses/ directory, or COPYING etc.
        chosen = [p for p in files if not NOTICE_RE.match(p.name)]
    chosen += [p for p in files if NOTICE_RE.match(p.name) and p not in chosen]
    return chosen


def fence(text: str) -> str:
    longest = max((len(m) for m in re.findall(r"`+", text)), default=0)
    marker = "`" * max(3, longest + 1)
    return f"{marker}text\n{text}\n{marker}"


def md_cell(value: str) -> str:
    return value.replace("|", "\\|")


def package_section(pkg: dict, src: Path) -> tuple[dict, str]:
    pkg_type, namespace, name, version = parse_id(pkg["id"])
    shown = display_name(namespace, name, pkg_type)
    lic = license_name(pkg)
    url = pkg.get("homepage_url") or pkg.get("vcs_processed", {}).get("url") or ""
    pkg_dir = src / pkg_type / (namespace or "unknown") / name / version
    files = find_license_files(pkg_dir)

    out = ["----", "", f"### {shown} @{version}" + (f" - {url}" if url else ""), ""]
    declared = pkg.get("declared_licenses_processed", {}).get("spdx_expression")
    out.append(f"Declared licence: `{declared or 'not declared'}`")
    if pkg.get("concluded_license"):
        out.append("")
        out.append(f"Concluded licence: `{pkg['concluded_license']}` "
                   "(curated in `oss/ort/curations.yml`)")
    out.append("")
    if files:
        for path in files:
            out.append(f"`{path.relative_to(pkg_dir)}`:")
            out.append("")
            out.append(fence(read_text(path)))
            out.append("")
    else:
        msg = "The package does not include a licence file."
        # Link only a single SPDX list identifier: a LicenseRef- has no SPDX page.
        if lic and re.fullmatch(r"[A-Za-z0-9.\-+]+", lic) and not lic.startswith("LicenseRef-"):
            msg += f" Licence text: https://spdx.org/licenses/{lic}.html"
        print(f"render.py: warning: no licence file for {pkg['id']}", file=sys.stderr)
        out.append(msg)
        out.append("")
    source = pkg.get("source_artifact", {}).get("url") or pkg.get("vcs_processed", {}).get("url")
    if source:
        out.append(f"[Source code]({source})")
        out.append("")
    row = {"name": shown, "version": version, "license": lic or "not declared"}
    return row, "\n".join(out)


def version_key(version: str) -> tuple:
    """Compare runs of digits as numbers, so 1.9.0 sorts before 1.10.0."""
    return tuple((0, int(t)) if t.isdigit() else (1, t)
                 for t in re.split(r"(\d+)", version) if t)


def sort_key(pkg: dict) -> tuple:
    pkg_type, namespace, name, version = parse_id(pkg["id"])
    return (display_name(namespace, name, pkg_type).lower(), version_key(version))


def summary_table(rows: list[dict]) -> str:
    lines = ["| Package | Version | Licence |", "|---|---|---|"]
    lines += [f"| {md_cell(r['name'])} | {md_cell(r['version'])} | {md_cell(r['license'])} |"
              for r in rows]
    return "\n".join(lines)


def os_layer_note(base_image: str) -> str:
    note = (f"The final stage of the Dockerfile is based on `{base_image}`. The operating "
            "system packages installed by the distribution's package manager, both those of "
            "that base image and those the Dockerfile installs with it (`apt-get install`, "
            "`apk add`), are not listed in this document.")
    if re.search(r"bookworm|bullseye|trixie|debian", base_image):
        note += (" This is a Debian-based image: each of those packages ships its licence "
                 "notice inside the image, in `/usr/share/doc/<package>/copyright`.")
    # No current component uses an Alpine base image; this branch is kept for one
    # that does, and is covered by oss/tests/test_attribution.py.
    elif "alpine" in base_image:
        note += (" This is an Alpine-based image: the apk database, "
                 "`/lib/apk/db/installed`, records a licence identifier for each of those "
                 "packages (the `L:` field of each entry), not the licence text. Alpine "
                 "packages put their licence files in separate `-doc` subpackages, which "
                 "the image does not install, so those texts are not present in the image.")
    note += (" Runtimes that the base image installs outside the package manager are "
             "listed under Additional components.")
    return note


def main() -> None:
    if len(sys.argv) != 3:
        print("Usage: render.py <work_dir> <output_file>", file=sys.stderr)
        sys.exit(1)
    work, output = Path(sys.argv[1]), Path(sys.argv[2])
    analyzer_path = work / "analyzer-result.json"
    if not analyzer_path.is_file():
        print("Failed to find results file", file=sys.stderr)
        sys.exit(1)
    packages = json.loads(analyzer_path.read_text())["analyzer"]["result"]["packages"]
    extras = json.loads((work / "extras.json").read_text())
    meta = json.loads((work / "meta.json").read_text())
    src = work / "src"

    rows, sections = [], []
    for pkg in sorted(packages, key=sort_key):
        row, section = package_section(pkg, src)
        rows.append(row)
        sections.append(section)

    eco = ECOSYSTEM_LABEL.get(meta["ecosystem"], meta["ecosystem"])
    doc = [
        f"# Open Source Software Attribution: {meta['component']}",
        "",
        f"Generated by `bash oss/run.sh -s {meta['component']}`. Do not edit by hand.",
        "",
        "## Scope",
        "",
        f"This document lists the {len(rows)} packages that the image installs from "
        f"{eco} for the application in `{meta['path']}`, and the components listed under "
        "[Additional components](#additional-components) that the Dockerfile adds outside "
        "that package tree.",
        "",
        os_layer_note(meta["base_image"]),
        "",
        "## Summary",
        "",
        summary_table(rows),
        "",
        "## Licences",
        "",
        "This software depends on external packages and source code.",
        "The applicable license information is listed below:",
        "",
        *sections,
        "## Additional components",
        "",
    ]
    if not extras:
        doc += ["None.", ""]
    for extra in sorted(extras, key=lambda e: e["name"].lower()):
        doc += [f"### {extra['name']}", "", extra["note"], ""]
        if "packages" in extra:
            extra_pkgs = sorted(extra["packages"], key=sort_key)
            extra_rows, extra_sections = [], []
            for pkg in extra_pkgs:
                row, section = package_section(pkg, src)
                extra_rows.append(row)
                extra_sections.append(section)
            doc += [summary_table(extra_rows), "", *extra_sections]
        else:
            doc += [f"- Version: {extra['version']}",
                    f"- Licence: `{extra['license']}`",
                    f"- Licence text: {extra['url']}", ""]

    output.write_text("\n".join(doc).rstrip("\n") + "\n", encoding="utf-8")
    print(f"render.py: wrote {output} ({output.stat().st_size} bytes)", file=sys.stderr)


if __name__ == "__main__":
    main()
