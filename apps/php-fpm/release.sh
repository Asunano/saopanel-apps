#!/usr/bin/env bash
# Turn built PHP-FPM tarballs into a publishable manifest.
#
#   APP_ORG=Asunano apps/php-fpm/release.sh
#   APP_ORG=Asunano apps/php-fpm/release.sh --from-existing
#
# BUILD must match apps/php-fpm/build.sh. 8.3.37 is a new upstream version and
# therefore a new build series (sao-r1), not a rebuild of 8.3.36's r4.
# The version is the one the tarball reports (dist/php-fpm-version-<arch>.txt).
set -euo pipefail

BUILD=${BUILD:-sao-r2}
APP_VERSION_PATTERN='8.3.*'
APP_VERSION_EXPECT='a PHP 8.3 version'

# shellcheck source=apps/lib/release.sh
. "$(dirname "$0")/../lib/release.sh"
release_app php-fpm "$@"
