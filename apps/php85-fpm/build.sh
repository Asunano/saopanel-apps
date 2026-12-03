#!/bin/sh
# Build the PHP 8.5 FPM app package.
#
# Alpine 3.23 ships this series without php85-opcache (there is no such package
# in its community repo), so this package carries no opcache and its manifest
# does not advertise php85_opcache. Everything else matches php84-fpm.
#
# The packaging itself — rootfs, wrapper, php.ini, pool config, config test —
# lives in apps/lib/php-fpm-build.sh, shared with every other PHP series. This
# file only says which series and which pinned base.
set -eu

APP_ID=php85-fpm
PHP_SERIES=85
BUILD=${BUILD:-sao-r1}
TARGETARCH=${TARGETARCH:-$(uname -m)}
ALPINE_IMAGE=${ALPINE_IMAGE:-alpine:3.24@sha256:f59abe656b692d901e184be3445e084786602108599d2a51d229c0f5a48c71bf}

exec env APP_ID="$APP_ID" PHP_SERIES="$PHP_SERIES" BUILD="$BUILD" \
	TARGETARCH="$TARGETARCH" ALPINE_IMAGE="$ALPINE_IMAGE" \
	sh apps/lib/php-fpm-build.sh
