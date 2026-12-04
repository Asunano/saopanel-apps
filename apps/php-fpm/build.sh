#!/bin/sh
# Build the PHP 8.3 FPM app package.
#
# This is the 8.3 package under its original id, `php-fpm`. It was published
# before the versioned ids existed (php84-fpm, php85-fpm); renaming it now would
# move the prefix and the unit of every machine that already has it installed,
# so the id stays and the version is what the tag says.
#
# Until 8.3.36 this file was a standalone recipe. 8.3.37 is a new upstream
# version and therefore a new build series (sao-r1), which is exactly when a
# rebuild is allowed to change shape: the old tags keep the old recipe, so their
# checksums stay re-derivable, and this one joins the shared builder.
#
# sao-r2 is the same upstream 8.3.37 with the site extension set (see
# docs/PHP-EXTENSIONS.md). It is a new series rather than a re-tag of r1 because
# the payload changed wholesale; re-tagging would leave two different tarballs
# claiming the same sao-r1 name and the same checksums.
#
# The packaging itself — rootfs, wrapper, php.ini, pool config, config test —
# lives in apps/lib/php-fpm-build.sh, shared with every other PHP series. This
# file only says which series and which pinned base.
set -eu

APP_ID=php-fpm
PHP_SERIES=83
BUILD=${BUILD:-sao-r2}
TARGETARCH=${TARGETARCH:-$(uname -m)}
ALPINE_IMAGE=${ALPINE_IMAGE:-alpine:3.24@sha256:f59abe656b692d901e184be3445e084786602108599d2a51d229c0f5a48c71bf}

exec env APP_ID="$APP_ID" PHP_SERIES="$PHP_SERIES" BUILD="$BUILD" \
	TARGETARCH="$TARGETARCH" ALPINE_IMAGE="$ALPINE_IMAGE" \
	sh apps/lib/php-fpm-build.sh
