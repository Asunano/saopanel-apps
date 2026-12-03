#!/bin/sh
# Validate every rendered manifest in a directory against schema/manifest.schema.json.
#
#   sh scripts/validate-manifests.sh [dir]      # default: dist/apps
#
# This runs before anything is built (and in CI on every pull request), so it
# must not need a build, a network, or a tag. An empty or missing directory is
# not an error: CI calls it before the first tarball exists.
#
# The schema checks shape, types and identifier syntax. The checks after it are
# the ones a JSON Schema cannot express, because they relate fields to each
# other: both architectures are covered exactly once, a URL names the tarball
# its arch implies, sizes are positive, mirrors are directories, an uninstall
# never keeps the app prefix, and no declared port is 0.
#
# Requires python3 with pyyaml and jsonschema. Install them with:
#
#   python3 -m pip install --user pyyaml jsonschema
#
# On a distribution that marks the system interpreter as externally managed
# (PEP 668) pip refuses --user; add --break-system-packages, or use a venv and
# run this script with that venv's python3 on PATH.
#
# Exit status: 0 every manifest valid (or nothing to validate), 1 the first
# manifest that fails, 2 the validator itself cannot run.
set -eu

LC_ALL=C
export LC_ALL

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$ROOT"

SCHEMA=$ROOT/schema/manifest.schema.json
DIR=${1:-dist/apps}

if [ ! -f "$SCHEMA" ]; then
	echo "validate-manifests.sh: $SCHEMA is missing; run from a checkout of saopanel-apps" >&2
	exit 2
fi

if ! command -v python3 >/dev/null 2>&1; then
	echo "validate-manifests.sh: python3 is required (with pyyaml and jsonschema); install python3" >&2
	exit 2
fi

# Checked here rather than inside the script body so the message can name the
# exact package to install instead of a bare ImportError.
if ! python3 -c 'import yaml' >/dev/null 2>&1; then
	echo "validate-manifests.sh: python3 has no pyyaml; run: python3 -m pip install --user pyyaml jsonschema" >&2
	exit 2
fi
if ! python3 -c 'import jsonschema' >/dev/null 2>&1; then
	echo "validate-manifests.sh: python3 has no jsonschema; run: python3 -m pip install --user pyyaml jsonschema" >&2
	exit 2
fi

# The directory is resolved before python starts: a missing dist/apps is the
# normal state of a fresh checkout and must not read as a failure.
if [ ! -d "$DIR" ]; then
	echo "validate-manifests.sh: $DIR does not exist; nothing to validate"
	exit 0
fi

have_files=0
for f in "$DIR"/*.yaml; do
	if [ -e "$f" ]; then
		have_files=1
		break
	fi
done
if [ "$have_files" -eq 0 ]; then
	echo "validate-manifests.sh: no *.yaml in $DIR; nothing to validate"
	exit 0
fi

exec python3 - "$SCHEMA" "$DIR" <<'PY'
import glob
import json
import os
import sys

import yaml
from jsonschema import Draft202012Validator
from jsonschema.exceptions import best_match

schema_path, directory = sys.argv[1], sys.argv[2]

with open(schema_path, encoding="utf-8") as fh:
    schema = json.load(fh)

validator = Draft202012Validator(schema)


def display(path):
    """Path as the caller will type it: relative when it is below the cwd."""
    rel = os.path.relpath(path)
    return path if rel.startswith("..") else rel


def field_path(parts):
    out = ""
    for part in parts:
        if isinstance(part, int):
            out += "[%d]" % part
        else:
            out += ("." if out else "") + part
    return out or "<document>"


def fail(rel, path, reason):
    # file:path:reason on one line: editors and CI annotations can both parse
    # it, and the reason names the field rather than "validation failed".
    # YAML parser messages carry line/column on several lines; collapse them so
    # the contract stays one record per failure.
    print("%s:%s:%s" % (rel, path, " ".join(reason.split())))
    sys.exit(1)


def check_relationships(doc, rel):
    install = doc["install"]
    artefacts = install["artefacts"]

    seen = {}
    for artefact in artefacts:
        seen[artefact["arch"]] = seen.get(artefact["arch"], 0) + 1

    # Both architectures, exactly once. A manifest that covers one of them is a
    # machine that fails at install time, months after the tag was cut; two
    # entries for one arch means one of the two tarballs is never downloaded.
    for arch in ("amd64", "arm64"):
        count = seen.get(arch, 0)
        if count != 1:
            fail(
                rel,
                "install.artefacts",
                "%s must appear exactly once, found %d" % (arch, count),
            )

    for i, artefact in enumerate(artefacts):
        # The tarball name is derived from id/version/build/arch by
        # apps/lib/release.sh; a URL that does not end in that name points at
        # some other build's bytes while carrying this build's checksum.
        expected = "%s-%s-%s-linux-%s.tar.gz" % (
            doc["id"],
            doc["version"],
            doc["build"],
            artefact["arch"],
        )
        if not artefact["url"].endswith("/" + expected):
            fail(
                rel,
                "install.artefacts[%d].url" % i,
                "must end with /%s (id, version, build and arch decide the "
                "filename), got %s" % (expected, artefact["url"]),
            )
        if artefact["size"] <= 0:
            fail(
                rel,
                "install.artefacts[%d].size" % i,
                "must be > 0, got %d: a zero-byte tarball is a failed "
                "measurement, not a package" % artefact["size"],
            )

    for i, mirror in enumerate(install["mirrors"]):
        # A mirror is a directory the panel appends an artefact name to. A file
        # URL here would serve one architecture and 404 for the other.
        if not mirror.endswith("/"):
            fail(
                rel,
                "install.mirrors[%d]" % i,
                "must be a release directory ending in /, got %s" % mirror,
            )

    for i, entry in enumerate(doc["uninstall"]["keep"]):
        # {prefix} is the installed app directory. Keeping it means a reinstall
        # inherits the previous build's files, which is exactly what an
        # uninstall exists to prevent.
        if "{prefix}" in entry:
            fail(
                rel,
                "uninstall.keep[%d]" % i,
                "must never contain {prefix} (the app prefix is always "
                "removed), got %s" % entry,
            )

    # Port 0 asks the kernel for an arbitrary port, so the installer's HTTP
    # probe cannot know where to connect and a working service looks broken.
    for i, port in enumerate(doc.get("ports", [])):
        if port == 0:
            fail(
                rel,
                "ports[%d]" % i,
                "must not be 0: 0 asks the kernel for any port and the probe "
                "cannot reach it",
            )
    for i, service in enumerate(doc.get("services", [])):
        for j, port in enumerate(service["ports"]):
            if port == 0:
                fail(
                    rel,
                    "services[%d].ports[%d]" % (i, j),
                    "must not be 0: 0 asks the kernel for any port and the "
                    "probe cannot reach it",
                )


files = sorted(glob.glob(os.path.join(directory, "*.yaml")))
for path in files:
    rel = display(path)
    try:
        with open(path, encoding="utf-8") as fh:
            doc = yaml.safe_load(fh)
    except yaml.YAMLError as exc:
        fail(rel, "<document>", "not valid YAML: %s" % exc)

    # A one-dot upstream version (PostgreSQL 17.6) is a float when the template
    # writes `version: <version>` unquoted. The schema would reject it as "not
    # of type string"; say why instead, because the fix is in the template.
    if isinstance(doc, dict) and isinstance(doc.get("version"), (int, float)):
        fail(
            rel,
            "version",
            "%s is read as a YAML number, not a string: quote the placeholder "
            "in the template as version: \"<version>\"" % doc["version"],
        )

    error = best_match(validator.iter_errors(doc))
    if error is not None:
        fail(rel, field_path(error.absolute_path), error.message)

    check_relationships(doc, rel)

print("ok - %d manifest(s) valid against %s" % (len(files), display(schema_path)))
PY
