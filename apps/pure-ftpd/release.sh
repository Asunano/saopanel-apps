#!/usr/bin/env bash
# Turn built Pure-FTPd tarballs into a publishable manifest.
#
#   APP_ORG=Asunano apps/pure-ftpd/release.sh
#   APP_ORG=Asunano apps/pure-ftpd/release.sh --from-existing
#
# BUILD must match apps/pure-ftpd/build.sh. The version is the one the tarball
# reports (dist/pure-ftpd-version-<arch>.txt). Everything else is
# apps/lib/release.sh.
set -euo pipefail

BUILD=${BUILD:-sao-r3}
APP_VERSION_PATTERN='[0-9]*.[0-9]*'
APP_VERSION_EXPECT='a Pure-FTPd version'

# shellcheck source=apps/lib/release.sh
. "$(dirname "$0")/../lib/release.sh"
release_app pure-ftpd "$@"
