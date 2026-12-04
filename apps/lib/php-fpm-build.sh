#!/bin/sh
# apps/lib/php-fpm-build.sh — build one PHP-FPM series into an app package.
#
# Executed, not sourced: from a host without Alpine this is the process that
# enters the pinned image. Each series' apps/php*-fpm/build.sh sets five
# variables and execs this file, so the packaging logic exists once instead of
# once per version.
#
# Inputs (environment, all required):
#   APP_ID       package id and artefact prefix: php-fpm, php84-fpm, php85-fpm
#   PHP_SERIES   two digits as Alpine spells them: 83, 84, 85
#   ALPINE_IMAGE digest-pinned base image for that series
#   BUILD        sao-r<n>; must match the app's release.sh
#   TARGETARCH   amd64 or arm64
#
# What lands in the tarball (same shape as every other rootfs package here):
#   sbin/php-fpm         wrapper: bundled musl loader, bundled extension dir
#   sbin/php             the same wrapper around the CLI, for composer and cron
#   rootfs/              loader, PHP libraries and extensions; no shell, no apk
#   etc/php<series>/     php.ini, conf.d, php-fpm.conf, ImageMagick/policy.xml
#   manifest.json        id/version/build/arch of this build
#
# The extension set is the site set, not the minimum: see
# docs/PHP-EXTENSIONS.md for what is in it and why each entry is there.
#
# The package is not chrooted: the php-fpm executable is run through the
# bundled musl interpreter, and the wrapper gives it the bundled library path.
# The unit runs as the host's `www-php` account (manifest runtime.user), not as
# `saopanel`: this process executes site code, and the panel's account owns the
# panel database, the AI master key and the node token. The socket is owned by
# whoever runs the master; nginx (saopanel) connects through its www-php group
# membership.
set -eu

for var in APP_ID PHP_SERIES ALPINE_IMAGE BUILD TARGETARCH; do
	eval "value=\${$var:-}"
	[ -n "$value" ] || {
		echo "build.sh: ${var} is not set; run apps/<app>/build.sh, not this file" >&2
		exit 2
	}
done

ARCH=$TARGETARCH

if [ ! -f /etc/alpine-release ]; then
	command -v docker >/dev/null || {
		echo "build.sh: docker is required outside Alpine" >&2
		exit 2
	}
	exec docker run --rm --platform "linux/${ARCH}" \
		-e APP_ID="$APP_ID" -e PHP_SERIES="$PHP_SERIES" \
		-e BUILD="$BUILD" -e TARGETARCH="$ARCH" -e ALPINE_IMAGE="$ALPINE_IMAGE" \
		-v "$PWD:/w" -w /w "$ALPINE_IMAGE" /bin/sh ./apps/lib/php-fpm-build.sh
fi

case "$ARCH" in
amd64) MUSL=ld-musl-x86_64.so.1 ;;
arm64) MUSL=ld-musl-aarch64.so.1 ;;
*)
	echo "build.sh: unsupported architecture $ARCH" >&2
	exit 2
	;;
esac

# The series as Alpine names things: 83 -> php83, /etc/php83, php-fpm83.
SERIES=$PHP_SERIES
FPM_BIN="php-fpm${SERIES}"
CLI_BIN="php${SERIES}"
ETC="/etc/php${SERIES}"
LIB="/usr/lib/php${SERIES}"
SOCKET="php-fpm${SERIES}.sock"
EXPECT="${SERIES%?}.${SERIES#?}."

# opcache is a separate package up to 8.4. Alpine ships no php85-opcache on any
# base checked (3.23, 3.24, 3.25) — but 8.5 compiles opcache into the interpreter
# (`php85 -m` lists Zend OPcache with no opcache.so in the modules directory), so
# 8.5 does have opcache; what it does not get is a package to install and
# therefore the tuned ini below. Measured in sao-r2; see docs/PHP-EXTENSIONS.md,
# "The 8.5 opcache question".
case "$SERIES" in
85) OPCACHE_PKG= ;;
*) OPCACHE_PKG="php${SERIES}-opcache" ;;
esac

echo ">> Alpine $(cat /etc/alpine-release), ${APP_ID} (PHP ${SERIES}), ${ARCH}"
# Two groups. The first is the frame every site needs before any application
# code runs: the pool, the unicode/XML stack, mysql, gd. The second is the site
# set, and each entry is here because something people actually deploy asks for
# it by name — phpspreadsheet and PHPUnit require ext-xmlreader/ext-xmlwriter,
# Nextcloud's system requirements add both plus exif and bcmath, WordPress wants
# exif for its image handling, and every framework's cache layer wants redis or
# apcu. Two entries exist because the rest of this repo would otherwise be
# unusable: postgresql and redis/memcached are packaged here as services, and a
# PHP build with no pgsql, pdo_pgsql or phpredis cannot talk to any of them.
#
# All of it is compiled in at build time on purpose. The .so and every library
# under it come from one signed tarball, so the ABI is the one this PHP was
# built against; installing an extension on the target instead would mean that
# host runs a package manager (which this design forbids) and that a .so whose
# bytes no checksum covers lands in the web process.
# shellcheck disable=SC2086
apk add --no-cache \
	"php${SERIES}" "php${SERIES}-fpm" $OPCACHE_PKG "php${SERIES}-curl" \
	"php${SERIES}-mbstring" "php${SERIES}-xml" \
	"php${SERIES}-sqlite3" "php${SERIES}-zip" "php${SERIES}-gd" "php${SERIES}-intl" \
	"php${SERIES}-mysqli" "php${SERIES}-pdo_mysql" "php${SERIES}-sodium" \
	"php${SERIES}-session" "php${SERIES}-ctype" "php${SERIES}-iconv" \
	"php${SERIES}-openssl" "php${SERIES}-simplexml" "php${SERIES}-dom" \
	"php${SERIES}-fileinfo" "php${SERIES}-tokenizer" \
	"php${SERIES}-xmlreader" "php${SERIES}-xmlwriter" \
	"php${SERIES}-exif" "php${SERIES}-bcmath" "php${SERIES}-phar" \
	"php${SERIES}-pdo_sqlite" "php${SERIES}-pgsql" "php${SERIES}-pdo_pgsql" \
	"php${SERIES}-pecl-redis" "php${SERIES}-pecl-memcached" \
	"php${SERIES}-pecl-igbinary" "php${SERIES}-pecl-apcu" \
	"php${SERIES}-pecl-imagick" "imagemagick-jpeg" "imagemagick-webp" \
	"php${SERIES}-pcntl" "php${SERIES}-posix" "php${SERIES}-sockets" \
	"php${SERIES}-gettext" "php${SERIES}-xsl" "php${SERIES}-soap" >/dev/null

VERSION=$("$CLI_BIN" -r 'echo PHP_VERSION;')
case "$VERSION" in
"$EXPECT"*) ;;
*)
	echo "build.sh: expected PHP ${EXPECT}*, got $VERSION" >&2
	exit 3
	;;
esac
echo ">> ${APP_ID} ${VERSION}"

# ImageMagick loads its coders from a compiled-in absolute path
# (/usr/lib/ImageMagick-7.1.2/modules-Q16HDRI/coders), which does not exist on
# the target: this package is not a chroot, it is a tree under a prefix. Point
# the module paths at the copy inside rootfs instead, and refuse to build
# without it — an imagick with no coders loads, lists itself in `php -m` and
# then fails every JPEG the first user uploads.
MAGICK_MODULES=$(cd /usr/lib && ls -d ImageMagick-*/modules-Q16HDRI 2>/dev/null | head -1)
[ -n "$MAGICK_MODULES" ] || {
	echo "build.sh: no ImageMagick coder modules in the image" >&2
	exit 3
}
MAGICK_REL="usr/lib/${MAGICK_MODULES}"
echo ">> ImageMagick modules: ${MAGICK_MODULES}"

# Every extension the manifest will advertise has to be loaded by the PHP being
# packaged. A capability the store promises and the binary cannot deliver is a
# site that fails at request time instead of at install time — and an extension
# that is installed but not loaded fails the same way, with no warning at all.
# Names are the ones `php -m` prints; the match is case-insensitive because Phar
# spells itself with a capital P.
for ext in mysqli pdo_mysql pdo_sqlite pgsql pdo_pgsql sqlite3 mbstring zip gd \
	intl sodium curl xml dom simplexml xmlreader xmlwriter exif bcmath phar \
	redis memcached igbinary apcu imagick pcntl posix sockets gettext xsl soap \
	session ctype iconv openssl fileinfo tokenizer; do
	"$CLI_BIN" -m | grep -qix "$ext" || {
		echo "build.sh: PHP extension $ext is missing" >&2
		exit 3
	}
done

case "$OPCACHE_PKG" in
'') ;;
*)
	"$CLI_BIN" -m | grep -qix 'Zend OPcache' || {
		echo "build.sh: PHP extension opcache is missing" >&2
		exit 3
	}
	;;
esac

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
stage="$work/stage"
mkdir -p "$stage/rootfs" "$stage/sbin" "$stage$ETC/conf.d" "$stage$ETC/php-fpm.d"

# The rootfs contains the musl loader, PHP libraries and extensions. It is a
# runtime payload, not a machine root: no package manager or shell is shipped.
mkdir -p "$stage/rootfs/lib" "$stage/rootfs/usr/lib"
cp -aL /lib/. "$stage/rootfs/lib/"
cp -aL /usr/lib/. "$stage/rootfs/usr/lib/"
mkdir -p "$stage/rootfs/usr/sbin" "$stage/rootfs/usr/bin"
cp -L "/usr/sbin/$FPM_BIN" "$stage/rootfs/usr/sbin/$FPM_BIN"
cp -L "/usr/bin/$CLI_BIN" "$stage/rootfs/usr/bin/$CLI_BIN"
cp -aL "$LIB/." "$stage/rootfs$LIB/"
[ -x "$stage/rootfs/lib/$MUSL" ] || {
	echo "build.sh: bundled musl loader $MUSL is missing" >&2
	exit 3
}

# Configuration is generated here, not copied from the image, so every path
# is explicit and the package does not depend on Alpine's /etc layout.
cat >"$stage$ETC/php.ini" <<INI
[PHP]
expose_php = Off
memory_limit = 128M
upload_max_filesize = 16M
post_max_size = 16M
max_execution_time = 30
date.timezone = UTC
log_errors = On
error_reporting = E_ALL & ~E_DEPRECATED & ~E_STRICT
sys_temp_dir = "/tmp"
session.save_path = "/tmp"
opcache.enable = 1
opcache.memory_consumption = 32
opcache.validate_timestamps = 1
INI
if [ -z "$OPCACHE_PKG" ]; then
	# No opcache in this series: leave the two directives out rather than ship
	# settings for a module that is not there.
	sed -i '/^opcache\./d' "$stage$ETC/php.ini"
fi

for ini in "$ETC"/conf.d/*.ini; do
	[ -f "$ini" ] || continue
	cp "$ini" "$stage$ETC/conf.d/"
done

# ImageMagick reads its policy at class init from MAGICK_CONFIGURE_PATH. With no
# policy file it permits every coder and every delegate, which for a process that
# decodes files uploaded by strangers is the historical RCE row (MVG/MSL) plus an
# SSRF (URL coders). The delegate binaries are not in this package at all, so
# refusing them costs nothing that worked before; a site that needs the
# ghostscript-backed formats (PDF, PS) has to add the delegate and relax this file
# on purpose, which is exactly the review the package should force.
mkdir -p "$stage$ETC/ImageMagick"
cat >"$stage$ETC/ImageMagick/policy.xml" <<'POLICY'
<?xml version="1.0" encoding="UTF-8"?>
<policymap>
  <!-- Delegates are external programs (ghostscript, ffmpeg, ...) fed with
       uploaded input. None of them are shipped, so refuse them all. -->
  <policy domain="delegate" rights="none" pattern="*"/>
  <!-- Remote fetching and the pseudo-formats that execute: SSRF and RCE. -->
  <policy domain="coder" rights="none" pattern="{MSL,MVG,URL,HTTPS,HTTP,FTP,EPHEMERAL}"/>
  <!-- Ceilings so one oversized upload cannot take the worker down. Deliberately
       close to php.ini's memory_limit rather than above it. -->
  <policy domain="resource" name="memory" value="128MiB"/>
  <policy domain="resource" name="map" value="256MiB"/>
  <policy domain="resource" name="width" value="16KP"/>
  <policy domain="resource" name="height" value="16KP"/>
  <policy domain="resource" name="area" value="128MP"/>
  <policy domain="resource" name="disk" value="512MiB"/>
</policymap>
POLICY

# A policy ImageMagick cannot parse is worse than no policy: it logs a warning,
# falls back to the permissive default and nobody reads the log. Parse it with
# the libxml2 that is going into this rootfs.
"$CLI_BIN" -r 'simplexml_load_file($argv[1]) or exit(1);' \
	"$stage$ETC/ImageMagick/policy.xml" >/dev/null || {
	echo "build.sh: the ImageMagick policy is not well-formed XML" >&2
	exit 3
}

cat >"$stage/sbin/php-fpm" <<'WRAP'
#!/bin/sh
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
export LD_LIBRARY_PATH="$ROOT/rootfs/lib:$ROOT/rootfs/usr/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
export PHPRC="$ROOT/etc/PHPDIR"
export PHP_INI_SCAN_DIR="$ROOT/etc/PHPDIR/conf.d"
export MAGICK_CONFIGURE_PATH="$ROOT/etc/PHPDIR/ImageMagick"
export MAGICK_CODER_MODULE_PATH="$ROOT/rootfs/MAGICKMODULES/coders"
export MAGICK_FILTER_MODULE_PATH="$ROOT/rootfs/MAGICKMODULES/filters"
exec "$ROOT/rootfs/lib/MUSL_LOADER" "$ROOT/rootfs/usr/sbin/FPM_BIN" \
	-d "extension_dir=$ROOT/rootfs/usr/lib/PHPDIR/modules" "$@"
WRAP
sed -i -e "s|MUSL_LOADER|$MUSL|" -e "s|PHPDIR|php${SERIES}|g" \
	-e "s|MAGICKMODULES|$MAGICK_REL|g" -e "s|FPM_BIN|$FPM_BIN|" "$stage/sbin/php-fpm"
chmod 0755 "$stage/sbin/php-fpm"

# A CLI entry point. Without it the bundled interpreter can only be reached by
# spelling out the musl loader, the library path and the ini directory by hand,
# which makes composer, wp-cli, artisan and every cron job a copy of the
# wrapper's exports — and makes `php -m` unanswerable for whoever has to debug a
# site.
cat >"$stage/sbin/php" <<'WRAP'
#!/bin/sh
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
export LD_LIBRARY_PATH="$ROOT/rootfs/lib:$ROOT/rootfs/usr/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
export PHPRC="$ROOT/etc/PHPDIR"
export PHP_INI_SCAN_DIR="$ROOT/etc/PHPDIR/conf.d"
export MAGICK_CONFIGURE_PATH="$ROOT/etc/PHPDIR/ImageMagick"
export MAGICK_CODER_MODULE_PATH="$ROOT/rootfs/MAGICKMODULES/coders"
export MAGICK_FILTER_MODULE_PATH="$ROOT/rootfs/MAGICKMODULES/filters"
exec "$ROOT/rootfs/lib/MUSL_LOADER" "$ROOT/rootfs/usr/bin/CLI_BIN" \
	-d "extension_dir=$ROOT/rootfs/usr/lib/PHPDIR/modules" "$@"
WRAP
sed -i -e "s|MUSL_LOADER|$MUSL|" -e "s|PHPDIR|php${SERIES}|g" \
	-e "s|MAGICKMODULES|$MAGICK_REL|g" -e "s|CLI_BIN|$CLI_BIN|" "$stage/sbin/php"
chmod 0755 "$stage/sbin/php"

cat >"$stage$ETC/php-fpm.conf" <<'CONF'
[global]
error_log = LOGFILE
daemonize = no

; The socket belongs to whichever account runs the master process, here www-php;
; a non-root master cannot chown it, and php-fpm ignores user/group in that
; case, so this pool sets neither. nginx runs as saopanel and connects through
; its www-php group membership, which the panel installer has to grant.
[saopanel]
listen = SOCKETPATH
listen.mode = 0660
pm = ondemand
pm.max_children = 5
pm.process_idle_timeout = 10s
pm.max_requests = 500
chdir = /
catch_workers_output = yes
clear_env = yes
; clear_env drops everything the wrapper exported, so the policy path imagick
; resolves at class init has to be declared here or workers decode uploaded
; images with no policy at all while the CLI wrapper beside it has one.
env[MAGICK_CONFIGURE_PATH] = /opt/saopanel/apps/APPID/current/etc/PHPDIR/ImageMagick
env[MAGICK_CODER_MODULE_PATH] = /opt/saopanel/apps/APPID/current/rootfs/MAGICKMODULES/coders
env[MAGICK_FILTER_MODULE_PATH] = /opt/saopanel/apps/APPID/current/rootfs/MAGICKMODULES/filters
security.limit_extensions = .php
php_admin_flag[log_errors] = on
CONF
sed -i -e "s|LOGFILE|/opt/saopanel/log/apps/${APP_ID}-error.log|" \
	-e "s|SOCKETPATH|/run/saopanel/php/${SOCKET}|" \
	-e "s|APPID|${APP_ID}|" -e "s|PHPDIR|php${SERIES}|g" \
	-e "s|MAGICKMODULES|$MAGICK_REL|g" "$stage$ETC/php-fpm.conf"

cat >"$stage/manifest.json" <<JSON
{"id":"${APP_ID}","version":"${VERSION}","build":"${BUILD}","arch":"${ARCH}","runtime":"alpine-rootfs","series":"${SERIES}","opcache":$([ -n "$OPCACHE_PKG" ] && echo true || echo false),"extensions":["apcu","bcmath","ctype","curl","dom","exif","fileinfo","gd","gettext","iconv","igbinary","imagick","intl","mbstring","memcached","mysqli","openssl","pdo_mysql","pdo_pgsql","pdo_sqlite","pcntl","pgsql","phar","posix","redis","session","simplexml","soap","sockets","sodium","sqlite3","tokenizer","xml","xmlreader","xmlwriter","xsl","zip"]}
JSON

# The package's own config test runs exactly as the unit will: the wrapper,
# the bundled interpreter and the shared socket directory.
mkdir -p "/opt/saopanel/apps/${APP_ID}"
ln -sfn "$stage" "/opt/saopanel/apps/${APP_ID}/current"
mkdir -p /run/saopanel/php /opt/saopanel/log/apps
# -R (--allow-to-run-as-root) is for this test only: the builder runs as root,
# and a root master refuses a pool without a `user` directive. On the target the
# unit runs as www-php, which is exactly why the pool sets no user.
"$stage/sbin/php-fpm" -t -R -y "$stage$ETC/php-fpm.conf" >/dev/null || {
	echo "build.sh: bundled php-fpm rejected its configuration" >&2
	exit 3
}
# The interpreter behind the wrapper, not the one in the image: this is the
# check that catches a library or a .so that did not survive the copy into the
# rootfs, which `apk`'s php cannot see.
"$stage/sbin/php" -m >/dev/null || {
	echo "build.sh: the packaged sbin/php cannot start" >&2
	exit 3
}
# And a real image operation through the same wrapper. The module paths above
# replace ImageMagick's defaults rather than adding to them, so this fails if
# the coders did not travel with the tree — which is the one imagick failure
# `php -m` cannot see.
"$stage/sbin/php" -r '
$i = new Imagick();
$i->newImage(8, 8, "red");
$i->setImageFormat("jpeg");
exit(strlen($i->getImageBlob()) > 0 ? 0 : 1);
' || {
	echo "build.sh: the packaged imagick cannot encode a JPEG" >&2
	exit 3
}
rm -f "/opt/saopanel/apps/${APP_ID}/current"

name="${APP_ID}-${VERSION}-${BUILD}-linux-${ARCH}.tar.gz"
mkdir -p /w/dist
tar -C "$stage" -czf "/w/dist/$name" \
	sbin rootfs etc manifest.json
printf '%s\n' "$VERSION" >"/w/dist/${APP_ID}-version-${ARCH}.txt"
(cd /w/dist && { grep -v "  ${name}\$" SHA256SUMS 2>/dev/null || true; sha256sum "$name"; } >SHA256SUMS.new && mv SHA256SUMS.new SHA256SUMS)
echo ">> artefact: /w/dist/$name"
ls -lh "/w/dist/$name"
