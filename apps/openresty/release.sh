#!/usr/bin/env bash
# Turn the built openresty tarballs into a publishable manifest.
#
#   APP_ORG=Asunano apps/openresty/release.sh
#   APP_ORG=Asunano apps/openresty/release.sh --from-existing
#
# BUILD must match apps/openresty/build.sh. The version is the one the tarball
# reports (dist/openresty-version-<arch>.txt). Everything else is apps/lib/release.sh.
set -euo pipefail

BUILD=${BUILD:-sao-r3}
APP_VERSION_PATTERN='[0-9]*.[0-9]*'
APP_VERSION_EXPECT='a openresty version'

# shellcheck source=apps/lib/release.sh
. "$(dirname "$0")/../lib/release.sh"
release_app openresty "$@"
