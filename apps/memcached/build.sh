#!/bin/sh
# Build a memcached app package from a digest-pinned Alpine 3.23 rootfs.
#
# memcached is the simplest service package here: no data directory, no Unix
# socket, no first-start initialisation. What the wrapper owns is the part the
# manifest language cannot say — that it listens on loopback only, that UDP is
# off (memcached is a well-known UDP amplification vector), and that the memory
# ceiling comes from the package rather than from whoever starts it.
#
# The unit runs as the host's `memcached` account (manifest runtime.user);
# memcached refuses to run as root, and the panel's account must not own a cache
# that sites can write to.
set -eu

APP_ID=memcached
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
		-v "$PWD:/w" -w /w "$ALPINE_IMAGE" /bin/sh ./apps/memcached/build.sh
fi

case "$ARCH" in
amd64) MUSL=ld-musl-x86_64.so.1 ;;
arm64) MUSL=ld-musl-aarch64.so.1 ;;
*)
	echo "build.sh: unsupported architecture $ARCH" >&2
	exit 2
	;;
esac

echo ">> Alpine $(cat /etc/alpine-release), memcached, ${ARCH}"
# iproute2 is for the smoke test's `ss`; it is not shipped in the package.
apk add --no-cache memcached iproute2 >/dev/null

SERVER=$(command -v memcached || echo /usr/bin/memcached)
[ -x "$SERVER" ] || {
	echo "build.sh: $SERVER is missing from the memcached package" >&2
	exit 3
}
VERSION=$("$SERVER" --version | sed -n 's/^memcached \([0-9][0-9.]*\).*/\1/p' | head -1)
[ -n "$VERSION" ] || {
	echo "build.sh: cannot read the memcached version" >&2
	exit 3
}
echo ">> memcached ${VERSION}"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
chmod 0755 "$work"
stage="$work/stage"
mkdir -p "$stage/rootfs/lib" "$stage/rootfs/usr/lib" \
	"$stage/rootfs/usr/libexec-memcached" "$stage/sbin"

# The runtime payload. No package manager and no shell are shipped; the wrapper
# uses the host's /bin/sh. memcached is linked against musl and libevent, and
# the host's libc may be glibc.
cp -aL /lib/. "$stage/rootfs/lib/"
cp -aL /usr/lib/. "$stage/rootfs/usr/lib/"
cp -L "$SERVER" "$stage/rootfs/usr/libexec-memcached/memcached"

cat >"$stage/sbin/memcached" <<'WRAP'
#!/bin/sh
# Start memcached from this package.
#
# Loopback only: memcached has no authentication, so the TCP listener must not
# be reachable from off the machine. UDP is off for the same reason and because
# it is an amplification vector. -m is the memory ceiling in MB and is the only
# knob the panel changes; -c and -t keep their upstream defaults.
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
PORT=${SAOPANEL_MEMCACHED_PORT:-11211}
MEMORY=${SAOPANEL_MEMCACHED_MEMORY:-64}
SERVER="$ROOT/rootfs/usr/libexec-memcached/memcached"
MUSL="$ROOT/rootfs/lib/MUSL_NAME"
# The bundled loader resolves its libraries from the package, never from the
# host: a glibc machine has no libevent/libsodium at the paths musl would search.
export LD_LIBRARY_PATH="$ROOT/rootfs/lib:$ROOT/rootfs/usr/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"


case "${1:-}" in
--version | -V)
	exec "$MUSL" "$SERVER" --version
	;;
--test-config)
	# What ExecStartPre runs: the bundled loader and the binary load at all.
	# memcached has no configuration file to parse, so this is the whole test —
	# and it deliberately starts nothing, so it cannot collide with the running
	# service's port.
	exec "$MUSL" "$SERVER" --version >/dev/null
	;;
esac

# memcached only accepts -u when it is root, and the unit is not: the account is
# the unit's business, and a wrapper that named it would contradict the manifest.
user_arg=
if [ "$(id -u)" = "0" ]; then
	user_arg="-u $(id -un)"
fi

# shellcheck disable=SC2086
exec "$MUSL" "$SERVER" \
	-l 127.0.0.1 \
	-p "$PORT" \
	-U 0 \
	-m "$MEMORY" \
	$user_arg \
	"$@"
WRAP
sed -i "s|MUSL_NAME|$MUSL|" "$stage/sbin/memcached"
chmod 0755 "$stage/sbin/memcached"

cat >"$stage/manifest.json" <<JSON
{"id":"${APP_ID}","version":"${VERSION}","build":"${BUILD}","arch":"${ARCH}","runtime":"alpine-rootfs"}
JSON

# Smoke test in the builder, as the account the unit will use: memcached refuses
# to run as root, and a package that cannot answer the protocol has no business
# being published.
chmod -R a+rX "$stage"
addgroup -S memcached 2>/dev/null || true
adduser -S -D -H -G memcached memcached 2>/dev/null || true

if [ "${SKIP_SMOKE:-0}" = "1" ]; then
	echo ">> smoke test skipped (SKIP_SMOKE=1)"
else
smoke="$work/smoke"
mkdir -p "$smoke"
chmod 0755 "$smoke"
port=11299
log="$work/server.log"

ask() { printf '%s\r\n' "$@" | nc -w 2 127.0.0.1 "$port" 2>/dev/null | tr -d '\r'; }

wait_for_port() {
	i=0
	while ! ask version | grep -q '^VERSION'; do
		i=$((i + 1))
		if ! kill -0 "$server" 2>/dev/null; then
			echo "build.sh: memcached exited during startup:" >&2
			cat "$log" >&2 || true
			exit 3
		fi
		if [ "$i" -ge 30 ]; then
			echo "build.sh: memcached did not answer on 127.0.0.1:${port} in 30s" >&2
			cat "$log" >&2 || true
			exit 3
		fi
		sleep 1
	done
}

# The wrapper, run as the runtime account, with the account's own limits.
su memcached -s /bin/sh -c "SAOPANEL_MEMCACHED_PORT=$port SAOPANEL_MEMCACHED_MEMORY=16 '$stage/sbin/memcached'" >"$log" 2>&1 &
server=$!
wait_for_port

reply=$(printf 'set smoke 0 0 5\r\nhello\r\nget smoke\r\nquit\r\n' |
	nc -w 2 127.0.0.1 "$port" 2>/dev/null | tr -d '\r' || true)
case "$reply" in
*STORED*) ;;
*)
	echo "build.sh: memcached did not accept a STORED write:" >&2
	printf '%s\n' "$reply" >&2
	exit 3
	;;
esac
case "$reply" in
*hello*) ;;
*)
	echo "build.sh: memcached did not return the stored value:" >&2
	printf '%s\n' "$reply" >&2
	exit 3
	;;
esac

# The listener is loopback only: every line ss reports for this port has to name
# 127.0.0.1, or the cache is open to the network with no credentials.
listen_lines=$(ss -ltn 2>/dev/null | awk -v p=":$port" '$4 ~ p"$"' || true)
[ -n "$listen_lines" ] || {
	echo "build.sh: ss reports no listener on ${port}" >&2
	ss -ltn >&2 || true
	exit 3
}
if printf '%s\n' "$listen_lines" | grep -vq "127\.0\.0\.1:${port}"; then
	echo "build.sh: memcached is listening beyond 127.0.0.1:${port}" >&2
	printf '%s\n' "$listen_lines" >&2
	exit 3
fi

kill "$server" 2>/dev/null || true
wait "$server" 2>/dev/null || true
if ask version | grep -q '^VERSION'; then
	echo "build.sh: memcached still answers after it was stopped" >&2
	exit 3
fi
fi

name="${APP_ID}-${VERSION}-${BUILD}-linux-${ARCH}.tar.gz"
mkdir -p /w/dist
tar -C "$stage" -czf "/w/dist/$name" sbin rootfs manifest.json
printf '%s\n' "$VERSION" >"/w/dist/${APP_ID}-version-${ARCH}.txt"
(cd /w/dist && { grep -v "  ${name}\$" SHA256SUMS 2>/dev/null || true; sha256sum "$name"; } >SHA256SUMS.new && mv SHA256SUMS.new SHA256SUMS)
echo ">> artefact: /w/dist/$name"
ls -lh "/w/dist/$name"
