#!/bin/sh
# Build the PHP 8.4 FPM app package.
#
# A separate id from php-fpm (8.3) on purpose: the installer puts one prefix and
# one systemd unit per id, so 8.3 and 8.4 can only coexist as different apps.
#
# The packaging itself — rootfs, wrapper, php.ini, pool config, config test —
# lives in apps/lib/php-fpm-build.sh, shared with every other PHP series. This
# file only says which series and which pinned base.
set -eu

APP_ID=php84-fpm
PHP_SERIES=84
BUILD=${BUILD:-sao-r1}
TARGETARCH=${TARGETARCH:-$(uname -m)}
ALPINE_IMAGE=${ALPINE_IMAGE:-alpine:3.24@sha256:f59abe656b692d901e184be3445e084786602108599d2a51d229c0f5a48c71bf}

exec env APP_ID="$APP_ID" PHP_SERIES="$PHP_SERIES" BUILD="$BUILD" \
	TARGETARCH="$TARGETARCH" ALPINE_IMAGE="$ALPINE_IMAGE" \
	sh apps/lib/php-fpm-build.sh
