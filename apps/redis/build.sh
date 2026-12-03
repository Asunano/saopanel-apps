#!/bin/sh
# Build a Redis app package from a digest-pinned Alpine 3.20 rootfs.
#
# Redis is a service, not a set of files: the package carries its own musl
# loader, redis-server, redis-cli and the libraries they need. The wrapper
# creates the data directory on first start and owns the Unix socket used by
# the panel. The unit runs as the host's `redis` account (manifest
# runtime.user); the installer creates that account.
set -eu

BUILD=${BUILD:-sao-r2}
ARCH=${TARGETARCH:-$(uname -m)}
ALPINE_IMAGE=${ALPINE_IMAGE:-alpine:3.20@sha256:d9e853e87e55526f6b2917df91a2115c36dd7c696a35be12163d44e6e2a4b6bc}

if [ ! -f /etc/alpine-release ]; then
	command -v docker >/dev/null || {
		echo "build.sh: docker is required outside Alpine" >&2
		exit 2
	}
	# SKIP_SMOKE travels into the container for cross-arch builds. A native
	# build always runs the smoke test.
	exec docker run --rm --platform "linux/${ARCH}" \
		-e BUILD="$BUILD" -e TARGETARCH="$ARCH" -e ALPINE_IMAGE="$ALPINE_IMAGE" \
		-e SKIP_SMOKE="${SKIP_SMOKE:-0}" \
		-v "$PWD:/w" -w /w "$ALPINE_IMAGE" /bin/sh ./apps/redis/build.sh
fi

case "$ARCH" in
amd64) MUSL=ld-musl-x86_64.so.1 ;;
arm64) MUSL=ld-musl-aarch64.so.1 ;;
*)
	echo "build.sh: unsupported architecture $ARCH" >&2
	exit 2
	;;
esac

echo ">> Alpine $(cat /etc/alpine-release), Redis, ${ARCH}"
apk add --no-cache redis iproute2 >/dev/null

SERVER=$(command -v redis-server || echo /usr/bin/redis-server)
CLIENT=$(command -v redis-cli || echo /usr/bin/redis-cli)
for bin in "$SERVER" "$CLIENT"; do
	[ -x "$bin" ] || {
		echo "build.sh: $bin is missing from the redis package" >&2
		exit 3
	}
done

VERSION=$("$SERVER" --version | sed -n 's/.*v=\([0-9][0-9.]*\).*/\1/p' | head -1)
[ -n "$VERSION" ] || {
	echo "build.sh: cannot read the Redis version" >&2
	exit 3
}
echo ">> Redis ${VERSION}"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
chmod 0755 "$work"
stage="$work/stage"
mkdir -p "$stage/rootfs/lib" "$stage/rootfs/usr/lib" \
	"$stage/rootfs/usr/libexec-redis" "$stage/rootfs/usr/bin" "$stage/sbin"

# The runtime payload. No package manager and no shell are shipped; the
# wrapper uses the host's /bin/sh. Copying /lib and /usr/lib mirrors the
# database packages: the musl binary must not depend on the host's libc.
cp -aL /lib/. "$stage/rootfs/lib/"
cp -aL /usr/lib/. "$stage/rootfs/usr/lib/"
cp -L "$SERVER" "$stage/rootfs/usr/libexec-redis/redis-server"
cp -L "$CLIENT" "$stage/rootfs/usr/libexec-redis/redis-cli"

# Every name in usr/bin is a shim that execs the real binary through the
# bundled loader and libraries. Redis binaries are dynamically linked against
# musl and the host may use glibc.
for name in redis-server redis-cli; do
	cat >"$stage/rootfs/usr/bin/$name" <<SHIM
#!/bin/sh
set -eu
ROOT=\$(CDPATH= cd -- "\$(dirname -- "\$0")/../.." && pwd)
LD_LIBRARY_PATH="\$ROOT/lib:\$ROOT/usr/lib\${LD_LIBRARY_PATH:+:\$LD_LIBRARY_PATH}" \\
	exec "\$ROOT/lib/MUSL_NAME" "\$ROOT/usr/libexec-redis/$name" "\$@"
SHIM
	chmod 0755 "$stage/rootfs/usr/bin/$name"
	sed -i "s|MUSL_NAME|$MUSL|" "$stage/rootfs/usr/bin/$name"
done

cat >"$stage/sbin/redis" <<'WRAP'
#!/bin/sh
# Start Redis from this package. The wrapper owns the paths the manifest cannot
# express: first-start data-directory creation, the setgid socket directory and
# the AOF configuration. Arguments reach redis-server unchanged.
set -eu
umask 007
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
DATA=${SAOPANEL_REDIS_DATA:-/opt/saopanel/data/redis}
RUN=${SAOPANEL_REDIS_RUN:-/run/saopanel/redis}
PORT=${SAOPANEL_REDIS_PORT:-6379}
PASS_FILE=${SAOPANEL_REDIS_PASS_FILE:-$DATA/redis.pass}
SERVER="$ROOT/rootfs/usr/bin/redis-server"
CLIENT="$ROOT/rootfs/usr/bin/redis-cli"

write_config() {
	conf=$1
	data=$2
	run=$3
	port=$4
	password=$5
	cat >"$conf" <<CONF
bind 127.0.0.1
protected-mode yes
requirepass $password
port $port
tcp-backlog 511
timeout 0
tcp-keepalive 300
daemonize no
supervised no
pidfile $run/redis.pid
loglevel notice
logfile ""
databases 16
always-show-logo no
dir $data
save ""
stop-writes-on-bgsave-error yes
rdbcompression yes
rdbchecksum yes
dbfilename dump.rdb
appendonly yes
appendfsync everysec
appendfilename "appendonly.aof"
unixsocket $run/redis.sock
unixsocketperm 770
CONF
}

generate_password_file() {
	pass_file=$1
	[ -s "$pass_file" ] && return 0
	mkdir -p "$(dirname -- "$pass_file")"
	pending="$pass_file.tmp.$$"
	(
		umask 077
		od -An -N32 -tx1 /dev/urandom | tr -d ' \n' >"$pending"
	)
	chmod 0600 "$pending"
	mv "$pending" "$pass_file"
}

read_password() {
	pass_file=$1
	[ -s "$pass_file" ] || {
		echo "redis: password file $pass_file is missing or empty" >&2
		exit 3
	}
	chmod 0600 "$pass_file"
	password=$(cat "$pass_file")
	if [ "${#password}" -ne 64 ] || printf '%s' "$password" | grep -Eq '[^0-9a-f]'; then
		echo "redis: password file $pass_file is not 32 random bytes in hex" >&2
		exit 3
	fi
	printf '%s\n' "$password"
}

test_config() {
	workdir=$(mktemp -d)
	trap 'rm -rf "$workdir"' EXIT HUP INT TERM
	mkdir -p "$workdir/data" "$workdir/run"
	generate_password_file "$workdir/data/redis.pass"
	password=$(read_password "$workdir/data/redis.pass")
	write_config "$workdir/redis.conf" "$workdir/data" "$workdir/run" 0 "$password"
	"$SERVER" "$workdir/redis.conf" >"$workdir/server.log" 2>&1 &
	pid=$!
	i=0
	while [ ! -S "$workdir/run/redis.sock" ]; do
		i=$((i + 1))
		if ! kill -0 "$pid" 2>/dev/null; then
			cat "$workdir/server.log" >&2
			exit 3
		fi
		if [ "$i" -gt 100 ]; then
			echo "redis: config test did not open its temporary socket" >&2
			cat "$workdir/server.log" >&2
			kill "$pid" 2>/dev/null || true
			exit 3
		fi
		sleep 0.1
	done
	REDISCLI_AUTH="$password" "$CLIENT" -s "$workdir/run/redis.sock" PING | grep -qx PONG || {
		echo "redis: config test server did not answer PING" >&2
		cat "$workdir/server.log" >&2
		exit 3
	}
	REDISCLI_AUTH="$password" "$CLIENT" -s "$workdir/run/redis.sock" SHUTDOWN NOSAVE >/dev/null 2>&1 || true
	wait "$pid" 2>/dev/null || true
}

prepare_data_dir() {
	mkdir -p "$DATA"
	chmod 0700 "$DATA"
}

prepare_runtime_dir() {
	if [ ! -d "$RUN" ]; then
		mkdir -p "$RUN" 2>/dev/null || true
	fi
	[ -d "$RUN" ] || {
		echo "redis: cannot create $RUN; the unit must create runtime_directory saopanel/redis" >&2
		exit 3
	}
	if ! id -nG 2>/dev/null | tr ' ' '\n' | grep -qx saopanel-db; then
		echo "redis: the runtime account must be a member of saopanel-db" >&2
		exit 3
	fi
	if [ "$(stat -c '%G' "$RUN" 2>/dev/null || true)" != "saopanel-db" ]; then
		chgrp saopanel-db "$RUN" 2>/dev/null || {
			echo "redis: $RUN must be group-owned by saopanel-db" >&2
			exit 3
		}
	fi
	chmod 2770 "$RUN"
}

redis_belongs_here() {
	pid=$1
	[ -n "$pid" ] || return 1
	[ -r "/proc/$pid/cmdline" ] || return 1
	cmdline=$(tr '\0' ' ' </proc/"$pid"/cmdline 2>/dev/null || true)
	case "$cmdline" in
	*"$ROOT/rootfs/usr/libexec-redis/redis-server"* | *"$ROOT/rootfs/usr/bin/redis-server"*)
		return 0
		;;
	esac
	return 1
}

restart_socket_permissions() {
	server_pid=$$
	(
		i=0
		while [ ! -S "$RUN/redis.sock" ]; do
			i=$((i + 1))
			if ! kill -0 "$server_pid" 2>/dev/null; then
				exit 0
			fi
			if [ "$i" -gt 900 ]; then
				exit 0
			fi
			sleep 1
		done
		chgrp saopanel-db "$RUN/redis.sock" 2>/dev/null || true
		chmod 0770 "$RUN/redis.sock"
		while kill -0 "$server_pid" 2>/dev/null; do
			sleep 5
		done
	) &
}

case "${1:-}" in
--version | -v)
	exec "$SERVER" --version
	;;
--test-config)
	test_config
	exit 0
	;;
esac

prepare_data_dir
prepare_runtime_dir
generate_password_file "$PASS_FILE"
password=$(read_password "$PASS_FILE")
CONF="$DATA/redis.conf"
write_config "$CONF" "$DATA" "$RUN" "$PORT" "$password"
chmod 0600 "$CONF"

if [ -f "$RUN/redis.pid" ]; then
	old_pid=$(cat "$RUN/redis.pid" 2>/dev/null || true)
	if [ -n "$old_pid" ] && kill -0 "$old_pid" 2>/dev/null &&
		redis_belongs_here "$old_pid"; then
		echo "redis: another server is already running (pid $old_pid)" >&2
		exit 3
	fi
	rm -f "$RUN/redis.pid"
fi
rm -f "$RUN/redis.sock"

restart_socket_permissions
exec "$SERVER" "$CONF" "$@"
WRAP
chmod 0755 "$stage/sbin/redis"

cat >"$stage/sbin/redis-cli" <<'CLI'
#!/bin/sh
# Use the packaged redis-cli with the bundled loader and libraries.
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
DATA=${SAOPANEL_REDIS_DATA:-/opt/saopanel/data/redis}
PASS_FILE=${SAOPANEL_REDIS_PASS_FILE:-$DATA/redis.pass}
# Redis supports REDISCLI_AUTH, which keeps the secret out of argv. Read the
# service-owned password file when this caller has permission; otherwise let
# redis-cli make the unauthenticated attempt and report NOAUTH.
if [ -z "${REDISCLI_AUTH:-}" ] && [ -r "$PASS_FILE" ]; then
	REDISCLI_AUTH=$(cat "$PASS_FILE")
	export REDISCLI_AUTH
fi
exec "$ROOT/rootfs/usr/bin/redis-cli" "$@"
CLI
chmod 0755 "$stage/sbin/redis-cli"

cat >"$stage/manifest.json" <<JSON
{"id":"redis","version":"${VERSION}","build":"${BUILD}","arch":"${ARCH}","runtime":"alpine-rootfs"}
JSON

chmod -R a+rX "$stage"

addgroup -S redis 2>/dev/null || true
adduser -S -D -H -G redis redis 2>/dev/null || true
addgroup -S saopanel-db 2>/dev/null || true
addgroup -S www-php 2>/dev/null || true
adduser -S -D -H -G saopanel-db saopanel 2>/dev/null || true
adduser -S -D -H -G www-php www-php 2>/dev/null || true
addgroup redis saopanel-db 2>/dev/null || true
su redis -s /bin/sh -c 'id -nG' | tr ' ' '\n' | grep -qx saopanel-db || {
	echo "build.sh: redis smoke account did not receive supplementary group saopanel-db" >&2
	exit 3
}
if su www-php -s /bin/sh -c 'id -nG' | tr ' ' '\n' | grep -qx saopanel-db; then
	echo "build.sh: www-php must not be a member of saopanel-db" >&2
	exit 3
fi

# The wrapper, the bundled loader and the server binary have to load on the
# architecture this leg is building, even when the smoke test below is skipped.
# A wrong loader name, a missing library or a binary built for the other
# architecture is invisible to a tarball listing and fatal on the customer's
# machine, so this runs on every leg and is not part of SKIP_SMOKE.
version_out=$("$stage/sbin/redis" --version 2>&1) || {
	echo "build.sh: the packaged redis-server does not run on ${ARCH}:" >&2
	printf '%s\n' "$version_out" >&2
	exit 3
}
case "$version_out" in
*"$VERSION"*) ;;
*)
	echo "build.sh: packaged redis-server reports '${version_out}', wanted ${VERSION}" >&2
	exit 3
	;;
esac

if [ "${SKIP_SMOKE:-0}" = "1" ]; then
	echo ">> smoke test skipped (SKIP_SMOKE=1)"
else
smoke="$work/smoke"
mkdir -p "$smoke/data" "$smoke/run"
chmod 0755 "$smoke"
chmod 0700 "$smoke/data"
chown redis:redis "$smoke/data"
chown redis:saopanel-db "$smoke/run"
chmod 2770 "$smoke/run"
sock="$smoke/run/redis.sock"
port=6380
log="$work/server.log"

wait_for_socket() {
	sock=$1 server=$2 logfile=$3 i=0
	while [ ! -S "$sock" ]; do
		i=$((i + 1))
		if ! kill -0 "$server" 2>/dev/null; then
			echo "build.sh: Redis exited during startup:" >&2
			cat "$logfile" >&2 || true
			exit 3
		fi
		if [ "$i" -ge 100 ]; then
			echo "build.sh: Redis did not open $sock in 10s:" >&2
			cat "$logfile" >&2 || true
			exit 3
		fi
		sleep 0.1
	done
}

start_server() {
	: >"$log"
	su redis -s /bin/sh -c "SAOPANEL_REDIS_DATA='$smoke/data' SAOPANEL_REDIS_RUN='$smoke/run' SAOPANEL_REDIS_PORT='$port' '$stage/sbin/redis'" >>"$log" 2>&1 &
	server=$!
}

stop_server() {
	SAOPANEL_REDIS_DATA="$smoke/data" "$stage/sbin/redis-cli" -s "$sock" SHUTDOWN NOSAVE >/dev/null 2>&1 || true
	i=0
	while [ -S "$sock" ]; do
		i=$((i + 1))
		if [ "$i" -gt 100 ]; then
			echo "build.sh: Redis did not remove its socket after shutdown" >&2
			exit 3
		fi
		sleep 0.1
	done
	wait "$server" 2>/dev/null || true
}

su redis -s /bin/sh -c "SAOPANEL_REDIS_DATA='$smoke/data' SAOPANEL_REDIS_RUN='$smoke/run' SAOPANEL_REDIS_PORT='$port' '$stage/sbin/redis' --test-config"
[ ! -S "$sock" ] || {
	echo "build.sh: --test-config left a persistent socket behind" >&2
	exit 3
}

start_server
wait_for_socket "$sock" "$server" "$log"

run_meta=$(stat -c '%a %G' "$smoke/run")
[ "$run_meta" = "2770 saopanel-db" ] || {
	echo "build.sh: Redis runtime directory is '$run_meta', want '2770 saopanel-db'" >&2
	exit 3
}
i=0
while [ "$(stat -c '%a' "$sock" 2>/dev/null || true)" != "770" ]; do
	i=$((i + 1))
	if [ "$i" -gt 100 ]; then
		break
	fi
	sleep 0.1
done
sock_meta=$(stat -c '%a %G' "$sock")
[ "$sock_meta" = "770 saopanel-db" ] || {
	echo "build.sh: Redis socket is '$sock_meta', want '770 saopanel-db'" >&2
	exit 3
}
data_mode=$(stat -c '%a' "$smoke/data")
[ "$data_mode" = "700" ] || {
	echo "build.sh: Redis data directory is mode $data_mode, want 700" >&2
	exit 3
}
pass_meta=$(stat -c '%a %U' "$smoke/data/redis.pass")
[ "$pass_meta" = "600 redis" ] || {
	echo "build.sh: Redis password file is '$pass_meta', want '600 redis'" >&2
	exit 3
}
conf_mode=$(stat -c '%a' "$smoke/data/redis.conf")
[ "$conf_mode" = "600" ] || {
	echo "build.sh: Redis config is mode $conf_mode, want 600" >&2
	exit 3
}
grep -q '^requirepass ' "$smoke/data/redis.conf" || {
	echo "build.sh: Redis config does not require a password" >&2
	exit 3
}
pass_hash=$(sha256sum "$smoke/data/redis.pass" | cut -d' ' -f1)

SAOPANEL_REDIS_DATA="$smoke/data" "$stage/sbin/redis-cli" -s "$sock" PING | grep -qx PONG
SAOPANEL_REDIS_DATA="$smoke/data" "$stage/sbin/redis-cli" -s "$sock" SET smoke_key persisted >/dev/null
SAOPANEL_REDIS_DATA="$smoke/data" "$stage/sbin/redis-cli" -s "$sock" GET smoke_key | grep -qx persisted
SAOPANEL_REDIS_DATA="$smoke/data" "$stage/sbin/redis-cli" -s "$sock" SAVE | grep -qx OK

if su www-php -s /bin/sh -c "test -r '$smoke/data/redis.pass'" >/dev/null 2>&1; then
	echo "build.sh: www-php can read the Redis password file" >&2
	exit 3
fi
su www-php -s /bin/sh -c "timeout 5 '$stage/sbin/redis-cli' -s '$sock' PING" >"$work/www-socket.out" 2>&1 || true
if grep -qx PONG "$work/www-socket.out"; then
	echo "build.sh: www-php can reach the Redis management socket" >&2
	exit 3
fi
grep -Eq 'Permission denied|Could not connect' "$work/www-socket.out" || {
	echo "build.sh: www-php socket failure was not a permission denial" >&2
	cat "$work/www-socket.out" >&2
	exit 3
}
su www-php -s /bin/sh -c "SAOPANEL_REDIS_DATA='$smoke/data' timeout 5 '$stage/sbin/redis-cli' -h 127.0.0.1 -p $port PING" >"$work/www-tcp.out" 2>&1 || true
if grep -qx PONG "$work/www-tcp.out"; then
	echo "build.sh: www-php used Redis TCP without a password" >&2
	exit 3
fi
grep -Eq 'NOAUTH|Authentication required|invalid password' "$work/www-tcp.out" || {
	echo "build.sh: www-php TCP failure was not an authentication challenge" >&2
	cat "$work/www-tcp.out" >&2
	exit 3
}
SAOPANEL_REDIS_DATA="$smoke/data" "$stage/sbin/redis-cli" -h 127.0.0.1 -p "$port" PING | grep -qx PONG
(
	unset REDISCLI_AUTH
	{ printf 'AUTH '; cat "$smoke/data/redis.pass"; printf '\nPING\n'; } |
		"$stage/rootfs/usr/bin/redis-cli" -s "$sock"
) >"$work/auth.out"
auth_ok=$(sed -n '1p' "$work/auth.out")
auth_pong=$(sed -n '2p' "$work/auth.out")
[ "$auth_ok" = "OK" ] && [ "$auth_pong" = "PONG" ] || {
	echo "build.sh: Redis AUTH did not return OK followed by PONG" >&2
	exit 3
}
ss -ltn >"$work/listeners"
grep -q "127.0.0.1:$port" "$work/listeners" || {
	echo "build.sh: Redis is not listening on 127.0.0.1:$port" >&2
	cat "$work/listeners" >&2
	exit 3
}
if grep -Eq "(0\.0\.0\.0|\[::\]|:::|\*):$port" "$work/listeners"; then
	echo "build.sh: Redis TCP listener is not loopback-only" >&2
	cat "$work/listeners" >&2
	exit 3
fi

stop_server
start_server
wait_for_socket "$sock" "$server" "$log"
pass_hash_after=$(sha256sum "$smoke/data/redis.pass" | cut -d' ' -f1)
[ "$pass_hash_after" = "$pass_hash" ] || {
	echo "build.sh: Redis password changed across restart" >&2
	exit 3
}
SAOPANEL_REDIS_DATA="$smoke/data" "$stage/sbin/redis-cli" -s "$sock" GET smoke_key | grep -qx persisted || {
	echo "build.sh: Redis key did not survive restart" >&2
	exit 3
}
[ -d "$smoke/data/appendonlydir" ] || [ -f "$smoke/data/appendonly.aof" ] || {
	echo "build.sh: Redis did not create an AOF file" >&2
	exit 3
}
stop_server
fi

find "$stage/rootfs" -type l >"$work/symlinks.remaining"
if [ -s "$work/symlinks.remaining" ]; then
	echo "build.sh: rootfs still contains symlinks; refusing to package:" >&2
	cat "$work/symlinks.remaining" >&2
	exit 3
fi

name="redis-${VERSION}-${BUILD}-linux-${ARCH}.tar.gz"
mkdir -p /w/dist
tar -C "$stage" -czf "/w/dist/$name" sbin rootfs manifest.json
printf '%s\n' "$VERSION" >"/w/dist/redis-version-${ARCH}.txt"
(cd /w/dist && { grep -v "  ${name}\$" SHA256SUMS 2>/dev/null || true; sha256sum "$name"; } >SHA256SUMS.new && mv SHA256SUMS.new SHA256SUMS)
echo ">> artefact: /w/dist/$name"
ls -lh "/w/dist/$name"
cat /w/dist/SHA256SUMS
