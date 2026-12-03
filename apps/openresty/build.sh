#!/bin/sh
# Build an OpenResty app package from a digest-pinned Alpine 3.24 rootfs.
#
# OpenResty is nginx plus LuaJIT and the lua-resty-* libraries. It is the same
# shape as the nginx package — static-ish binary, managed config always passed
# with -c, a wrapper that runs the bundled loader — with three differences that
# this script has to handle because Alpine's build assumes a system install:
#
#   1. the compiled error log is /var/log/nginx/error.log, so the wrapper passes
#      -e to point it at the panel's log directory before the config is read;
#   2. the compiled user is `nginx`, which nginx resolves at config-test time
#      when it runs as root, so the wrapper adds `-g 'user saopanel;'` for that
#      case (at runtime the unit is already saopanel and the directive is moot);
#   3. lua_package_path and the five temp paths are compiled absolute, and this
#      package lives under a prefix the panel chooses. The managed config sets
#      them relative to -p, which nginx resolves against its prefix.
#
# The last point is not cosmetic: with the compiled defaults, `resty.core` is
# not found and every h2/lua request fails at runtime.
set -eu

APP_ID=openresty
BUILD=${BUILD:-sao-r1}
ARCH=${TARGETARCH:-$(uname -m)}
ALPINE_IMAGE=${ALPINE_IMAGE:-alpine:3.24@sha256:f59abe656b692d901e184be3445e084786602108599d2a51d229c0f5a48c71bf}

if [ ! -f /etc/alpine-release ]; then
	command -v docker >/dev/null || {
		echo "build.sh: docker is required outside Alpine" >&2
		exit 2
	}
	exec docker run --rm --platform "linux/${ARCH}" \
		-e BUILD="$BUILD" -e TARGETARCH="$ARCH" -e ALPINE_IMAGE="$ALPINE_IMAGE" \
		-v "$PWD:/w" -w /w "$ALPINE_IMAGE" /bin/sh ./apps/openresty/build.sh
fi

case "$ARCH" in
amd64) MUSL=ld-musl-x86_64.so.1 ;;
arm64) MUSL=ld-musl-aarch64.so.1 ;;
*)
	echo "build.sh: unsupported architecture $ARCH" >&2
	exit 2
	;;
esac

echo ">> Alpine $(cat /etc/alpine-release), OpenResty, ${ARCH}"
# curl is for the smoke test's HTTP request; it is not shipped in the package.
apk add --no-cache openresty curl >/dev/null

NGINX=$(command -v nginx || echo /usr/sbin/nginx)
[ -x "$NGINX" ] || {
	echo "build.sh: $NGINX is missing from the openresty package" >&2
	exit 3
}
VERSION=$("$NGINX" -v 2>&1 | sed -n 's|^nginx version: openresty/\([0-9][0-9.]*\).*|\1|p' | head -1)
case "$VERSION" in
[0-9]*.[0-9]*) ;;
*)
	echo "build.sh: cannot read the OpenResty version" >&2
	"$NGINX" -v >&2 || true
	exit 3
	;;
esac
echo ">> OpenResty ${VERSION}"

# The capabilities the manifest advertises are the modules this build actually
# has. A manifest that promised http_v2 and a binary without it is a customer's
# first `listen 443 ssl` failing, not a build failing.
configure=$("$NGINX" -V 2>&1)
for mod in --with-http_v2_module --with-http_ssl_module --with-http_realip_module \
	--with-http_stub_status_module --with-http_gzip_static_module --with-stream; do
	case "$configure" in
	*"$mod"*) ;;
	*)
		echo "build.sh: this openresty build has no ${mod}" >&2
		exit 3
		;;
	esac
done
case "$configure" in
*ngx_lua* | *lua-nginx-module* | *lua-resty-core*) ;;
*)
	echo "build.sh: this openresty build has no Lua module" >&2
	exit 3
	;;
esac

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
chmod 0755 "$work"
stage="$work/stage"
mkdir -p "$stage/rootfs/lib" "$stage/rootfs/usr/lib" \
	"$stage/rootfs/usr/sbin" "$stage/sbin" "$stage/conf" "$stage/run" "$stage/tmp"

# The runtime payload. No package manager and no shell are shipped; the wrapper
# uses the host's /bin/sh. Everything under /usr/lib/nginx travels: modules,
# lualib and the resty CLI helpers.
cp -aL /lib/. "$stage/rootfs/lib/"
cp -aL /usr/lib/. "$stage/rootfs/usr/lib/"
cp -L "$NGINX" "$stage/rootfs/usr/sbin/nginx"
[ -f "$stage/rootfs/usr/lib/nginx/lualib/resty/core.lua" ] || {
	echo "build.sh: the bundled lualib is missing resty/core.lua" >&2
	exit 3
}

cp /etc/nginx/mime.types "$stage/conf/mime.types"
cp /etc/nginx/fastcgi_params "$stage/conf/fastcgi_params"
[ -s "$stage/conf/fastcgi_params" ] || {
	echo "build.sh: the staged package has no conf/fastcgi_params" >&2
	exit 3
}

# The managed configuration. Paths are relative to -p like the nginx package's,
# plus the two Lua lines this binary cannot supply on its own.
cat >"$stage/conf/nginx.conf" <<'CONF'
# Managed configuration. The panel always starts openresty with -c pointing here
# and -p pointing at the version directory, so every relative path below lives
# inside that directory and nothing in /etc/nginx is read.
daemon off;
worker_processes auto;
pid run/nginx.pid;
error_log /opt/saopanel/log/apps/openresty-error.log warn;
events { worker_connections 1024; }
http {
  include mime.types;
  default_type application/octet-stream;
  access_log off;
  client_body_temp_path tmp/client_body;
  proxy_temp_path tmp/proxy;
  fastcgi_temp_path tmp/fastcgi;
  uwsgi_temp_path tmp/uwsgi;
  scgi_temp_path tmp/scgi;

  # Compiled into this binary as /usr/lib/nginx/...; relative paths resolve
  # against -p, which is where the package is installed. Without this line
  # require('resty.core') fails and Lua sites answer 500.
  lua_package_path 'rootfs/usr/lib/nginx/lualib/?.lua;;';
  lua_package_cpath 'rootfs/usr/lib/nginx/lualib/?.so;;';

  include /opt/saopanel/state/site-conf/*.conf;
  # Server blocks an app ships for itself (phpMyAdmin's 8081 vhost).
  include /opt/saopanel/apps/*/current/conf/nginx/*.conf;

  server {
    listen 80 default_server;
    server_name _;
    location = /healthz { return 200 "ok\n"; }
    location = /nginx_status { stub_status; }
    location / { return 404; }
  }
}
CONF

# Used only by this build's own checks.
cat >"$stage/test.conf" <<'CONF'
worker_processes 1;
pid /tmp/saopanel-openresty-test.pid;
error_log stderr warn;
events { worker_connections 16; }
http {
  default_type application/octet-stream;
  access_log off;
  client_body_temp_path tmp/client_body;
  proxy_temp_path tmp/proxy;
  fastcgi_temp_path tmp/fastcgi;
  uwsgi_temp_path tmp/uwsgi;
  scgi_temp_path tmp/scgi;
  lua_package_path 'rootfs/usr/lib/nginx/lualib/?.lua;;';
  lua_package_cpath 'rootfs/usr/lib/nginx/lualib/?.so;;';
  server {
    listen 127.0.0.1:18080;
    server_name _;
    location = /healthz { return 200 "ok\n"; }
    location = /lua {
      content_by_lua_block {
        local ok = pcall(require, "resty.core")
        ngx.say("lua-ok core=", tostring(ok))
      }
    }
  }
}
CONF

cat >"$stage/sbin/openresty" <<'WRAP'
#!/bin/sh
# Start the bundled OpenResty.
#
# -e exists because the compiled error log is /var/log/nginx/error.log, which is
# not where a panel host keeps logs and may not exist at all.
# -g 'user saopanel;' exists because the compiled user is `nginx`: nginx looks
# that name up when it runs as root, and the panel's installer runs `-t` as root.
# At runtime the unit is already saopanel, so the directive is not passed.
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
export LD_LIBRARY_PATH="$ROOT/rootfs/lib:$ROOT/rootfs/usr/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
SYSTEMD="/opt/saopanel/log/apps"

case "${1:-}" in
--version | -v)
	exec "$ROOT/rootfs/usr/bin/MUSL_LOADER" "$ROOT/rootfs/usr/sbin/nginx" -v
	;;
esac

case " $* " in
*" -e "*) ;;
*) set -- -e "${SAOPANEL_OPENRESTY_ERROR_LOG:-$SYSTEMD/openresty-error.log}" "$@" ;;
esac
if [ "$(id -u)" = "0" ]; then
	case " $* " in
	*" -g "*) ;;
	*) set -- -g "user saopanel;" "$@" ;;
	esac
fi

exec "$ROOT/rootfs/usr/bin/MUSL_LOADER" "$ROOT/rootfs/usr/sbin/nginx" "$@"
WRAP
sed -i "s|MUSL_LOADER|$MUSL|g" "$stage/sbin/openresty"
chmod 0755 "$stage/sbin/openresty"

cat >"$stage/manifest.json" <<JSON
{"id":"${APP_ID}","version":"${VERSION}","build":"${BUILD}","arch":"${ARCH}","runtime":"alpine-rootfs","lua":true}
JSON

# The wrapper passes `-g 'user saopanel;'` when it runs as root (config tests),
# and nginx resolves that name then. The panel's installer creates the account on
# the target; this container only needs it for the checks below.
addgroup -S saopanel 2>/dev/null || true
adduser -S -D -H -G saopanel saopanel 2>/dev/null || true

echo ">> self-check: configuration"
mkdir -p /opt/saopanel/log/apps
"$stage/sbin/openresty" -t -c "$stage/test.conf" -p "$stage" || {
	echo "build.sh: the packaged openresty rejected its configuration" >&2
	exit 3
}

echo ">> self-check: lua"
# A config test only parses. The whole reason this package exists is Lua, so the
# build answers one Lua request from the bundled lualib before it publishes.
"$stage/sbin/openresty" -c "$stage/test.conf" -p "$stage" >"$work/server.log" 2>&1 &
server=$!
i=0
while ! curl -fsS --max-time 2 http://127.0.0.1:18080/lua 2>/dev/null | grep -q '^lua-ok core=true'; do
	i=$((i + 1))
	if ! kill -0 "$server" 2>/dev/null; then
		echo "build.sh: openresty exited during the lua check:" >&2
		cat "$work/server.log" >&2 || true
		exit 3
	fi
	if [ "$i" -ge 30 ]; then
		echo "build.sh: openresty did not answer a lua request in 30s:" >&2
		cat "$work/server.log" >&2 || true
		kill "$server" 2>/dev/null || true
		exit 3
	fi
	sleep 1
done
kill "$server" 2>/dev/null || true
wait "$server" 2>/dev/null || true

echo ">> self-check: openresty -V"
"$stage/sbin/openresty" -V 2>&1 | sed -n '1,2p'

name="${APP_ID}-${VERSION}-${BUILD}-linux-${ARCH}.tar.gz"
mkdir -p /w/dist
tar -C "$stage" -czf "/w/dist/$name" --owner=0 --group=0 --numeric-owner \
	sbin rootfs conf test.conf run tmp manifest.json
printf '%s\n' "$VERSION" >"/w/dist/${APP_ID}-version-${ARCH}.txt"
(cd /w/dist && { grep -v "  ${name}\$" SHA256SUMS 2>/dev/null || true; sha256sum "$name"; } >SHA256SUMS.new && mv SHA256SUMS.new SHA256SUMS)
echo ">> artefact: /w/dist/$name"
ls -lh "/w/dist/$name"
