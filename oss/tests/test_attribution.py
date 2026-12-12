"""Licence parsing and mapping of oss/scan.py and oss/attribution/render.py.

Run with: uv run --no-project --with pytest pytest oss/tests
"""

import importlib.util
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
