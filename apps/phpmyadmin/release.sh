#!/usr/bin/env bash
# Turn the phpMyAdmin payload into a publishable Web App manifest.
#
#   APP_ORG=Asunano apps/phpmyadmin/release.sh
#   APP_ORG=Asunano apps/phpmyadmin/release.sh --from-existing
#
# BUILD must match apps/phpmyadmin/build.sh. phpMyAdmin has no compiled version
# of its own, but the payload is still checked for the file that makes it a Web
# App at all, and its version is the one upstream shipped (payload/index.php's
# package, reported in dist/phpmyadmin-version-<arch>.txt).
set -euo pipefail

BUILD=${BUILD:-sao-r1}
APP_BUILD_VERSION_ENV=VERSION
# phpmyadmin/build.sh is the one build that does not run in a container, so it
# takes its output directory from the caller instead of writing to /w/dist.
APP_BUILD_DIST_DIR_ENV=DIST_DIR
APP_TARBALL_MUST_CONTAIN='payload/index.php'
APP_VERSION_PATTERN='[0-9]*.[0-9]*'
APP_VERSION_EXPECT='a phpMyAdmin version'

# shellcheck source=apps/lib/release.sh
. "$(dirname "$0")/../lib/release.sh"
release_app phpmyadmin "$@"
