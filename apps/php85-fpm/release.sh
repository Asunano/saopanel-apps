#!/usr/bin/env bash
# Turn the PHP 8.5 FPM tarballs into a publishable manifest.
#
#   APP_ORG=Asunano apps/php85-fpm/release.sh
#   APP_ORG=Asunano apps/php85-fpm/release.sh --from-existing
#
# BUILD must match apps/php85-fpm/build.sh. The version is the one the tarball
# reports (dist/php85-fpm-version-<arch>.txt). Everything else is
# apps/lib/release.sh.
set -euo pipefail

BUILD=${BUILD:-sao-r2}
APP_VERSION_PATTERN='8.5.*'
APP_VERSION_EXPECT='a PHP 8.5 version'

# shellcheck source=apps/lib/release.sh
. "$(dirname "$0")/../lib/release.sh"
release_app php85-fpm "$@"
