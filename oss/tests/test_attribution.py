"""Unit tests of oss/scan.py and oss/attribution/render.py: licence parsing and
mapping, site-packages and npm tree reading, curations, the licence-file search,
the OS-layer note, package sections and ordering.

Run with: uv run --no-project --with pytest pytest oss/tests
"""

import importlib.util
import json
from email.parser import Parser
from pathlib import Path

import pytest

OSS = Path(__file__).resolve().parents[1]


def _load(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


scan = _load("scan", OSS / "scan.py")
render = _load("render", OSS / "attribution" / "render.py")


def _meta(*headers):
    return Parser().parsestr("".join(f"{k}: {v}\n" for k, v in headers) + "\n")


# --------------------------------------------------------------------------- scan.py


@pytest.mark.parametrize("headers, expected", [
    ([("License-Expression", " MIT "), ("License", "BSD")], "MIT"),
    ([("License", "Apache 2.0")], "Apache 2.0"),
    ([("License", "UNKNOWN"), ("Classifier", "License :: OSI Approved :: MIT License")], "MIT"),
    ([("License", "x" * 61), ("Classifier", "License :: OSI Approved :: ISC License (ISCL)")], "ISC"),
    ([("Classifier", "License :: OSI Approved :: MIT License"),
      ("Classifier", "License :: OSI Approved :: Apache Software License")], "Apache-2.0 OR MIT"),
    ([("Classifier", "License :: OSI Approved"),
      ("Classifier", "License :: OSI Approved :: MIT License")], "MIT"),
    ([("Classifier", "Programming Language :: Python")], None),
    ([], None),
])
def test_python_license(headers, expected):
    assert scan.python_license(_meta(*headers)) == expected


@pytest.mark.parametrize("classifiers", [
    ["License :: OSI Approved :: BSD License"],
    ["License :: OSI Approved :: BSD License", "License :: OSI Approved :: MIT License"],
    ["License :: Other/Proprietary License"],
])
def test_python_license_unmapped_classifier_needs_a_curation(classifiers):
    meta = _meta(*[("Classifier", c) for c in classifiers])
    assert scan.python_license(meta) is None


def test_classifier_mapping_values_are_not_bare_family_names():
    assert "BSD" not in scan.CLASSIFIER_SPDX.values()


@pytest.mark.parametrize("declared, expected", [
    ("Apache 2.0", "Apache-2.0"),
    ("Apache License, Version 2.0", "Apache-2.0"),
    ("3-Clause BSD License", "BSD-3-Clause"),
    ("MIT", "MIT"),
    ("Some Custom Licence", "Some Custom Licence"),
])
def test_declared_spdx_mapping(declared, expected):
    pkg = scan.ort_package("PyPI", "", "p", "1.0", declared, "", "")
    assert pkg["declared_licenses_processed"] == {"spdx_expression": expected}


def test_no_declared_licence_gives_empty_processed_block():
    assert scan.ort_package("PyPI", "", "p", "1.0", None, "", "")["declared_licenses_processed"] == {}


def test_scan_site_packages_reads_a_dist_info(tmp_path):
    site = tmp_path / "site"
    dist = site / "demo_pkg-1.2.dist-info"
    (dist / "licenses").mkdir(parents=True)
    (dist / "METADATA").write_text(
        "Name: demo_pkg\nVersion: 1.2\nLicense: Apache License 2.0\n"
        "Project-URL: Source, https://example.com/src\n\n")
    (dist / "LICENSE.txt").write_text("licence text")
    (dist / "licenses" / "AUTHORS").write_text("authors")
    (dist / "RECORD").write_text("not a licence")
    work = tmp_path / "work"

    (pkg,) = scan.scan_site_packages(site, work, set())

    assert pkg["id"] == "PyPI::demo_pkg:1.2"
    assert pkg["declared_licenses_processed"] == {"spdx_expression": "Apache-2.0"}
    assert pkg["vcs_processed"] == {"url": "https://example.com/src"}
    copied = work / "src" / "PyPI" / "unknown" / "demo_pkg" / "1.2"
    assert sorted(str(p.relative_to(copied)) for p in copied.rglob("*") if p.is_file()) == \
        ["LICENSE.txt", "licenses/AUTHORS"]


def test_scan_site_packages_skips_the_application_itself(tmp_path):
    dist = tmp_path / "site" / "My_App-0.1.dist-info"
    dist.mkdir(parents=True)
    (dist / "METADATA").write_text("Name: My_App\nVersion: 0.1\n\n")
    assert scan.scan_site_packages(tmp_path / "site", tmp_path / "work", {"my-app"}) == []


def test_apply_curations():
    packages = [{"id": "PyPI::a:1"}, {"id": "PyPI::b:1"}, {"id": "PyPI::c:1"}]
    curations = {"PyPI::a:1": {"concluded_license": "MIT"},
                 "PyPI::b:1": {"comment": "no licence change"}}

    used = scan.apply_curations(packages, curations)

    assert used == {"PyPI::a:1"}
    assert packages[0]["concluded_license"] == "MIT"
    assert "concluded_license" not in packages[1]
    assert "concluded_license" not in packages[2]


def _npm_project(root, packages, files=()):
    """A project directory holding a package-lock.json and the given files."""
    root.mkdir(parents=True, exist_ok=True)
    (root / "package-lock.json").write_text(json.dumps(
        {"lockfileVersion": 3, "packages": {"": {"name": "app"}, **packages}}))
    for rel, text in files:
        path = root / rel
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)
    return root


def _copied(work, *parts):
    root = work.joinpath("src", "NPM", *parts)
    return sorted(str(p.relative_to(root)) for p in root.rglob("*") if p.is_file())


def test_scan_npm_tree_selects_the_production_tree(tmp_path):
    project = _npm_project(tmp_path / "app", {
        "node_modules/@scope/kept": {"version": "1.0.0", "license": "MIT"},
        "node_modules/dev-only": {"version": "2.0.0", "license": "MIT", "dev": True},
        # npm writes a link entry without a version: reading it would raise.
        "node_modules/linked": {"resolved": "../linked", "link": True},
    })

    ids = [p["id"] for p in scan.scan_npm_tree(project, tmp_path / "work")]

    assert ids == ["NPM:@scope:kept:1.0.0"]


def test_scan_npm_tree_keeps_the_first_copy_of_a_duplicate(tmp_path):
    # The first copy in sorted lockfile key order is kept. For this fixture that is
    # the hoisted one, because "node_modules/dup" sorts before "node_modules/other/...";
    # a nested copy under a parent that sorts first (node_modules/aaa/...) would win.
    project = _npm_project(tmp_path / "app", {
        "node_modules/dup": {"version": "1.0.0", "license": "MIT"},
        "node_modules/other": {"version": "3.0.0", "license": "ISC"},
        "node_modules/other/node_modules/dup": {"version": "1.0.0", "license": "Apache-2.0"},
    }, files=[
        ("node_modules/dup/package.json", json.dumps({"homepage": "https://hoisted"})),
        ("node_modules/dup/LICENSE", "hoisted"),
        ("node_modules/other/node_modules/dup/package.json",
         json.dumps({"homepage": "https://nested"})),
        ("node_modules/other/node_modules/dup/LICENSE-NESTED", "nested"),
    ])
    work = tmp_path / "work"

    packages = scan.scan_npm_tree(project, work)

    assert [p["id"] for p in packages] == ["NPM::dup:1.0.0", "NPM::other:3.0.0"]
    assert packages[0]["homepage_url"] == "https://hoisted"
    assert packages[0]["declared_licenses_processed"] == {"spdx_expression": "MIT"}
    assert _copied(work, "unknown", "dup", "1.0.0") == ["LICENSE"]


def test_scan_npm_tree_collects_bundled_third_party_notices(tmp_path):
    project = _npm_project(tmp_path / "app", {
        "node_modules/bundler": {"version": "1.0.0", "license": "MIT"},
    }, files=[
        ("node_modules/bundler/LICENSE", "own licence"),
        ("node_modules/bundler/README.md", "not a licence"),
        ("node_modules/bundler/dist/THIRD_PARTY_NOTICES.txt", "bundled code"),
        # A nested dependency is a package of its own, not part of this one.
        ("node_modules/bundler/node_modules/x/THIRD_PARTY_NOTICES", "not this package"),
    ])
    work = tmp_path / "work"

    scan.scan_npm_tree(project, work)

    assert _copied(work, "unknown", "bundler", "1.0.0") == \
        ["LICENSE", "dist/THIRD_PARTY_NOTICES.txt"]


@pytest.mark.parametrize("pkg_json, expected", [
    ({"license": "Apache-2.0"}, {"spdx_expression": "Apache-2.0"}),
    ({"license": {"type": "MIT", "url": "https://example.com"}}, {"spdx_expression": "MIT"}),
    ({"licenses": [{"type": "MIT"}]}, {}),
    ({}, {}),
])
def test_scan_npm_tree_falls_back_to_package_json_licence(tmp_path, pkg_json, expected):
    # Some npm versions leave `license` out of the lockfile entry.
    project = _npm_project(tmp_path / "app", {
        "node_modules/nolock": {"version": "1.6.0"},
    }, files=[("node_modules/nolock/package.json", json.dumps(pkg_json))])

    (pkg,) = scan.scan_npm_tree(project, tmp_path / "work")

    assert pkg["declared_licenses_processed"] == expected


def test_scan_npm_tree_prefers_the_lockfile_licence(tmp_path):
    project = _npm_project(tmp_path / "app", {
        "node_modules/both": {"version": "1.0.0", "license": "ISC"},
    }, files=[("node_modules/both/package.json", json.dumps({"license": "MIT"}))])

    (pkg,) = scan.scan_npm_tree(project, tmp_path / "work")

    assert pkg["declared_licenses_processed"] == {"spdx_expression": "ISC"}


def test_undeclared_lists_packages_without_licence_or_curation():
    packages = [
        scan.ort_package("NPM", "", "declared", "1", "MIT", "", ""),
        {**scan.ort_package("PyPI", "", "curated", "1", None, "", ""),
         "concluded_license": "BSD-2-Clause"},
        scan.ort_package("NPM", "@s", "bare", "1", None, "", ""),
    ]

    assert scan.undeclared(packages) == ["NPM:@s:bare:1"]


def test_stale_curations_reports_only_a_version_mismatch():
    packages = [{"id": "PyPI::a:2"}, {"id": "PyPI::b:1"}, {"id": "NPM:@s:c:1.0"}]
    curations = {"PyPI::a:1": {"concluded_license": "MIT"},      # bumped: reported
                 "PyPI::b:1": {"concluded_license": "MIT"},      # matches
                 "NPM:@s:c:0.9": {"concluded_license": "ISC"},   # bumped: reported
                 "PyPI::absent:1": {"concluded_license": "MIT"}}  # another tree's

    assert scan.stale_curations(packages, curations) == [
        "NPM:@s:c:0.9 (the tree has version 1.0)",
        "PyPI::a:1 (the tree has version 2)",
    ]

# --------------------------------------------------------------------------- render.py


def _files(root, *names):
    for name in names:
        path = root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(name)
    return root


def test_find_license_files_keeps_every_licence_file_then_notices(tmp_path):
    pkg = _files(tmp_path, "LICENSE-MIT", "LICENSE-APACHE", "sub/COPYING", "NOTICE",
                 "build/THIRD_PARTY_NOTICES", "index.js")
    names = [str(p.relative_to(pkg)) for p in render.find_license_files(pkg)]
    assert names == ["LICENSE-APACHE", "LICENSE-MIT", "sub/COPYING",
                     "NOTICE", "build/THIRD_PARTY_NOTICES"]


def test_find_license_files_falls_back_to_every_file(tmp_path):
    pkg = _files(tmp_path, "licenses/AUTHORS", "licenses/terms.txt", "NOTICE")
    names = [str(p.relative_to(pkg)) for p in render.find_license_files(pkg)]
    assert names == ["licenses/AUTHORS", "licenses/terms.txt", "NOTICE"]


def test_find_license_files_missing_directory(tmp_path):
    assert render.find_license_files(tmp_path / "absent") == []


EXCLUDES_DOCKERFILE_PACKAGES = "those the Dockerfile installs with it"


@pytest.mark.parametrize("image", [
    "public.ecr.aws/docker/library/node:20-bookworm-slim@sha256:00",
    "python:3.13-slim-bookworm",
])
def test_os_layer_note_debian(image):
    note = render.os_layer_note(image)
    assert f"`{image}`" in note
    assert EXCLUDES_DOCKERFILE_PACKAGES in note
    assert "/usr/share/doc/<package>/copyright" in note
    assert "Alpine" not in note


def test_os_layer_note_alpine():
    note = render.os_layer_note("node:20-alpine@sha256:00")
    assert EXCLUDES_DOCKERFILE_PACKAGES in note
    assert "/lib/apk/db/installed" in note
    assert "Debian" not in note


def test_os_layer_note_other_distribution():
    note = render.os_layer_note("example.com/distroless:1")
    assert EXCLUDES_DOCKERFILE_PACKAGES in note
    assert "Debian" not in note and "Alpine" not in note


@pytest.mark.parametrize("licence, link", [
    ("MIT", "https://spdx.org/licenses/MIT.html"),
    ("LicenseRef-Public-Domain", None),
    ("Apache-2.0 OR MIT", None),
])
def test_package_without_licence_file_links_only_spdx_list_ids(tmp_path, licence, link):
    pkg = scan.ort_package("PyPI", "", "p", "1.0", licence, "", "")
    _, section = render.package_section(pkg, tmp_path)
    if link:
        assert f"Licence text: {link}" in section
    else:
        assert "spdx.org" not in section


def test_sort_key_orders_names_case_insensitively():
    packages = [{"id": i} for i in ("NPM::Zeta:1.0", "NPM::alpha:2.0", "NPM:@b:c:1.0")]
    assert [p["id"] for p in sorted(packages, key=render.sort_key)] == \
        ["NPM:@b:c:1.0", "NPM::alpha:2.0", "NPM::Zeta:1.0"]


def test_sort_key_orders_versions_numerically():
    packages = [{"id": i} for i in ("NPM::a:1.10.0", "NPM::a:1.9.0", "NPM::a:1.9.0-rc.1")]
    assert [p["id"] for p in sorted(packages, key=render.sort_key)] == \
        ["NPM::a:1.9.0", "NPM::a:1.9.0-rc.1", "NPM::a:1.10.0"]


# --------------------------------------------------------------------------- committed documents

COMPONENTS = json.loads((OSS / "components.json").read_text())


@pytest.mark.parametrize("component", sorted(COMPONENTS))
def test_committed_attribution_names_the_current_base_image(component):
    """A Dockerfile base-image change must come with a regenerated ATTRIBUTION.md.

    This only checks the base image line; it does not regenerate the document.
    """
    app = OSS.parent / COMPONENTS[component]["path"]
    base = scan.dockerfile_stages(app / "Dockerfile")[-1]
    assert f"The final stage of the Dockerfile is based on `{base}`." in \
        (app / "ATTRIBUTION.md").read_text()
