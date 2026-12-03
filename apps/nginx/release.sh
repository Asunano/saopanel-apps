#!/usr/bin/env bash
# Turn built nginx tarballs into a publishable manifest.
#
#   APP_ORG=Asunano apps/nginx/release.sh
#   APP_ORG=Asunano apps/nginx/release.sh --from-existing
#
# BUILD must match apps/nginx/build.sh. The body — measuring, the version check,
# the refusals — is apps/lib/release.sh, shared with every other app.
set -euo pipefail

# sao-r6: same nginx version, rebuilt against newer OpenSSL and zlib (the
# dependencies are compiled into the static binary, so new bytes mean a new
# build number even when the upstream version is unchanged).
BUILD=${BUILD:-sao-r6}
# The version is read from dist/nginx-version-<arch>.txt, which build.sh writes
# from the binary it just built. APP_VERSION only overrides it, and then
# build.sh is told which version to compile instead of guessing.
APP_BUILD_VERSION_ENV=NGINX_VERSION
# `nginx -V`, verbatim, from the binary itself. Published with the release so
# "it has http_v2 and stream" is checkable by whoever installs it.
APP_EXTRA_ARCH_FILES="nginx-V-@arch@.txt"
APP_VERSION_PATTERN='[0-9]*.[0-9]*'
APP_VERSION_EXPECT='an nginx version'

# shellcheck source=apps/lib/release.sh
. "$(dirname "$0")/../lib/release.sh"
release_app nginx "$@"
