#!/usr/bin/env bash
# Turn built PostgreSQL tarballs into a publishable manifest.
#
#   APP_ORG=Asunano apps/postgresql/release.sh
#   APP_ORG=Asunano apps/postgresql/release.sh --from-existing
#
# BUILD must match apps/postgresql/build.sh. The version is the one the tarball
# reports (dist/postgresql-version-<arch>.txt). Everything else is
# apps/lib/release.sh.
set -euo pipefail

BUILD=${BUILD:-sao-r1}
APP_VERSION_PATTERN='[0-9]*.[0-9]*'
APP_VERSION_EXPECT='a PostgreSQL version'

# shellcheck source=apps/lib/release.sh
. "$(dirname "$0")/../lib/release.sh"
release_app postgresql "$@"
