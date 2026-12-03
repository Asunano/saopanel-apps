#!/usr/bin/env bash
# Turn the built node24 tarballs into a publishable manifest.
#
#   APP_ORG=Asunano apps/node24/release.sh
#   APP_ORG=Asunano apps/node24/release.sh --from-existing
#
# BUILD must match apps/node24/build.sh. The version is the one the tarball
# reports (dist/node24-version-<arch>.txt). Everything else is apps/lib/release.sh.
set -euo pipefail

BUILD=${BUILD:-sao-r1}
APP_VERSION_PATTERN='[0-9]*.[0-9]*'
APP_VERSION_EXPECT='a node24 version'

# shellcheck source=apps/lib/release.sh
. "$(dirname "$0")/../lib/release.sh"
release_app node24 "$@"
