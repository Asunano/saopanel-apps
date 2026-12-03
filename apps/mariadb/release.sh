#!/usr/bin/env bash
# Turn built MariaDB tarballs into a publishable manifest.
#
#   APP_ORG=Asunano apps/mariadb/release.sh
#   APP_ORG=Asunano apps/mariadb/release.sh --from-existing
#
# BUILD must match apps/mariadb/build.sh. The version is the one the tarball
# reports (dist/mariadb-version-<arch>.txt), so the manifest cannot name a
# version the bytes are not. Everything else is apps/lib/release.sh.
set -euo pipefail

BUILD=${BUILD:-sao-r1}
APP_VERSION_PATTERN='[0-9]*.[0-9]*'
APP_VERSION_EXPECT='a MariaDB version'

# shellcheck source=apps/lib/release.sh
. "$(dirname "$0")/../lib/release.sh"
release_app mariadb "$@"
