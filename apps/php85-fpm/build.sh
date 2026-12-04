#!/bin/sh
# Build the PHP 8.5 FPM app package.
#
# Alpine packages no php85-opcache at all (3.23 through 3.25), so this package
# installs none — and 8.5 needs none: opcache is compiled into the 8.5
# interpreter (`php85 -m` lists Zend OPcache, there is no opcache.so). What the
# missing package does cost is the tuned `opcache.*` lines in php.ini, which the
# shared builder only writes when it has a package to name. Everything else
# matches php84-fpm.
#
# The packaging itself — rootfs, wrapper, php.ini, pool config, config test —
# lives in apps/lib/php-fpm-build.sh, shared with every other PHP series. This
# file only says which series and which pinned base.
#
# sao-r2 adds the site extension set (docs/PHP-EXTENSIONS.md) to all series at
# once: same upstream version, different payload, so it is a new build series.
set -eu

APP_ID=php85-fpm
PHP_SERIES=85
BUILD=${BUILD:-sao-r2}
TARGETARCH=${TARGETARCH:-$(uname -m)}
ALPINE_IMAGE=${ALPINE_IMAGE:-alpine:3.24@sha256:f59abe656b692d901e184be3445e084786602108599d2a51d229c0f5a48c71bf}

exec env APP_ID="$APP_ID" PHP_SERIES="$PHP_SERIES" BUILD="$BUILD" \
	TARGETARCH="$TARGETARCH" ALPINE_IMAGE="$ALPINE_IMAGE" \
	sh apps/lib/php-fpm-build.sh
