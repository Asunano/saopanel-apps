#!/usr/bin/env bash
# Turn the PHP 8.4 FPM tarballs into a publishable manifest.
#
#   APP_ORG=Asunano apps/php84-fpm/release.sh
#   APP_ORG=Asunano apps/php84-fpm/release.sh --from-existing
#
# BUILD must match apps/php84-fpm/build.sh. The version is the one the tarball
# reports (dist/php84-fpm-version-<arch>.txt). Everything else is
# apps/lib/release.sh.
set -euo pipefail

BUILD=${BUILD:-sao-r1}
APP_VERSION_PATTERN='8.4.*'
APP_VERSION_EXPECT='a PHP 8.4 version'

# shellcheck source=apps/lib/release.sh
. "$(dirname "$0")/../lib/release.sh"
release_app php84-fpm "$@"
