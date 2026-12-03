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
#   rootfs/              loader, PHP libraries and extensions; no shell, no apk
#   etc/php<series>/     php.ini, conf.d, php-fpm.conf generated here
#   manifest.json        id/version/build/arch of this build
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

# opcache is a separate package up to 8.4. Alpine 3.23 ships no php85-opcache
# (checked against the v3.23 community index), so 8.5 is packaged without it and
# its manifest does not advertise php85_opcache.
case "$SERIES" in
85) OPCACHE_PKG= ;;
*) OPCACHE_PKG="php${SERIES}-opcache" ;;
esac

echo ">> Alpine $(cat /etc/alpine-release), ${APP_ID} (PHP ${SERIES}), ${ARCH}"
# shellcheck disable=SC2086
apk add --no-cache \
	"php${SERIES}" "php${SERIES}-fpm" $OPCACHE_PKG "php${SERIES}-curl" \
	"php${SERIES}-mbstring" "php${SERIES}-xml" \
	"php${SERIES}-sqlite3" "php${SERIES}-zip" "php${SERIES}-gd" "php${SERIES}-intl" \
	"php${SERIES}-mysqli" "php${SERIES}-pdo_mysql" "php${SERIES}-sodium" \
	"php${SERIES}-session" "php${SERIES}-ctype" "php${SERIES}-iconv" \
	"php${SERIES}-openssl" "php${SERIES}-simplexml" "php${SERIES}-dom" \
	"php${SERIES}-fileinfo" "php${SERIES}-tokenizer" >/dev/null

VERSION=$("$CLI_BIN" -r 'echo PHP_VERSION;')
case "$VERSION" in
"$EXPECT"*) ;;
*)
	echo "build.sh: expected PHP ${EXPECT}*, got $VERSION" >&2
	exit 3
	;;
esac
echo ">> ${APP_ID} ${VERSION}"

# Every extension the manifest will advertise has to be loaded by the PHP being
# packaged. A capability the store promises and the binary cannot deliver is a
# site that fails at request time instead of at install time.
for ext in mysqli pdo_mysql mbstring zip gd sodium curl xml intl session ctype \
	iconv openssl simplexml dom fileinfo tokenizer; do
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

cat >"$stage/sbin/php-fpm" <<'WRAP'
#!/bin/sh
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
export LD_LIBRARY_PATH="$ROOT/rootfs/lib:$ROOT/rootfs/usr/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
export PHPRC="$ROOT/etc/PHPDIR"
export PHP_INI_SCAN_DIR="$ROOT/etc/PHPDIR/conf.d"
exec "$ROOT/rootfs/lib/MUSL_LOADER" "$ROOT/rootfs/usr/sbin/FPM_BIN" \
	-d "extension_dir=$ROOT/rootfs/usr/lib/PHPDIR/modules" "$@"
WRAP
sed -i -e "s|MUSL_LOADER|$MUSL|" -e "s|PHPDIR|php${SERIES}|g" -e "s|FPM_BIN|$FPM_BIN|" "$stage/sbin/php-fpm"
chmod 0755 "$stage/sbin/php-fpm"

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
security.limit_extensions = .php
php_admin_flag[log_errors] = on
CONF
sed -i -e "s|LOGFILE|/opt/saopanel/log/apps/${APP_ID}-error.log|" \
	-e "s|SOCKETPATH|/run/saopanel/php/${SOCKET}|" "$stage$ETC/php-fpm.conf"

cat >"$stage/manifest.json" <<JSON
{"id":"${APP_ID}","version":"${VERSION}","build":"${BUILD}","arch":"${ARCH}","runtime":"alpine-rootfs","series":"${SERIES}","opcache":$([ -n "$OPCACHE_PKG" ] && echo true || echo false),"extensions":["curl","mbstring","xml","sqlite3","zip","gd","intl","mysqli","pdo_mysql","sodium"]}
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
rm -f "/opt/saopanel/apps/${APP_ID}/current"

name="${APP_ID}-${VERSION}-${BUILD}-linux-${ARCH}.tar.gz"
mkdir -p /w/dist
tar -C "$stage" -czf "/w/dist/$name" \
	sbin rootfs etc manifest.json
printf '%s\n' "$VERSION" >"/w/dist/${APP_ID}-version-${ARCH}.txt"
(cd /w/dist && { grep -v "  ${name}\$" SHA256SUMS 2>/dev/null || true; sha256sum "$name"; } >SHA256SUMS.new && mv SHA256SUMS.new SHA256SUMS)
echo ">> artefact: /w/dist/$name"
ls -lh "/w/dist/$name"
