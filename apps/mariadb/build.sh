#!/bin/sh
# Build a MariaDB app package from a digest-pinned Alpine 3.20 rootfs.
#
# The server ships with the musl loader and the libraries it needs, so the host
# does not have to be Alpine, glibc-compatible, or have MariaDB installed. The
# unit runs as the host's `mysql` account (manifest runtime.user); the package
# never creates an account itself.
#
# The wrapper (sbin/mariadb) does two things the manifest language cannot: it
# initialises the data directory on first start (mariadb-install-db), and it
# execs the real server through the bundled loader. Both are the package's own
# business — the panel only ever passes a fixed argv.
set -eu

BUILD=${BUILD:-sao-r1}
ARCH=${TARGETARCH:-$(uname -m)}
ALPINE_IMAGE=${ALPINE_IMAGE:-alpine:3.20@sha256:d9e853e87e55526f6b2917df91a2115c36dd7c696a35be12163d44e6e2a4b6bc}

if [ ! -f /etc/alpine-release ]; then
	command -v docker >/dev/null || {
		echo "build.sh: docker is required outside Alpine" >&2
		exit 2
	}
	# SKIP_SMOKE travels into the container: the switch is read inside it, and a
	# cross-arch leg that only sets it outside would wait for a socket that the
	# emulated server needs minutes to create.
	exec docker run --rm --platform "linux/${ARCH}" \
		-e BUILD="$BUILD" -e TARGETARCH="$ARCH" -e ALPINE_IMAGE="$ALPINE_IMAGE" \
		-e SKIP_SMOKE="${SKIP_SMOKE:-0}" \
		-v "$PWD:/w" -w /w "$ALPINE_IMAGE" /bin/sh ./apps/mariadb/build.sh
fi

case "$ARCH" in
amd64) MUSL=ld-musl-x86_64.so.1 ;;
arm64) MUSL=ld-musl-aarch64.so.1 ;;
*)
	echo "build.sh: unsupported architecture $ARCH" >&2
	exit 2
	;;
esac

echo ">> Alpine $(cat /etc/alpine-release), MariaDB, ${ARCH}"
apk add --no-cache mariadb mariadb-client >/dev/null

MARIADBD=$(command -v mariadbd || echo /usr/sbin/mariadbd)
INSTALL_DB=$(command -v mariadb-install-db || echo /usr/bin/mariadb-install-db)
CLIENT=$(command -v mariadb || echo /usr/bin/mariadb)
ADMIN=$(command -v mariadb-admin || echo /usr/bin/mariadb-admin)
for bin in "$MARIADBD" "$INSTALL_DB" "$CLIENT" "$ADMIN"; do
	[ -x "$bin" ] || {
		echo "build.sh: $bin is missing from the mariadb package" >&2
		exit 3
	}
done

VERSION=$("$MARIADBD" --version | sed -n 's/.*Ver \([0-9][0-9.]*\).*/\1/p' | head -1)
[ -n "$VERSION" ] || {
	echo "build.sh: cannot read the MariaDB version" >&2
	exit 3
}
echo ">> MariaDB ${VERSION}"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
# mktemp gives 0700 root: the smoke test below runs as the runtime account, which
# could not even reach the staged binary through that directory.
chmod 0755 "$work"
stage="$work/stage"
mkdir -p "$stage/rootfs/lib" "$stage/rootfs/usr/lib" "$stage/sbin"

# The runtime payload: loader, libraries, the server and its support files. No
# package manager and no shell are shipped; the wrapper uses the host's /bin/sh.
cp -aL /lib/. "$stage/rootfs/lib/"
cp -aL /usr/lib/. "$stage/rootfs/usr/lib/"
mkdir -p "$stage/rootfs/usr/libexec-mariadb" "$stage/rootfs/usr/bin" "$stage/rootfs/usr/share"
cp -L "$MARIADBD" "$stage/rootfs/usr/libexec-mariadb/mariadbd"
cp -L "$INSTALL_DB" "$stage/rootfs/usr/bin/mariadb-install-db"
for tool in mariadb mariadb-admin mariadb-dump; do
	src=$(command -v "$tool" || echo "/usr/bin/$tool")
	[ -x "$src" ] && cp -L "$src" "$stage/rootfs/usr/libexec-mariadb/$tool"
done
for helper in my_print_defaults resolveip perror; do
	src=$(command -v "$helper" || echo "/usr/bin/$helper")
	[ -x "$src" ] && cp -L "$src" "$stage/rootfs/usr/libexec-mariadb/$helper"
done

# Every name in usr/bin is a shim: it execs the real binary through the bundled
# loader with the bundled libraries. A musl binary run directly on a glibc host
# fails with "Not a valid dynamic program", and mariadb-install-db is a shell
# script that expects to find its server at <basedir>/bin/mariadbd.
for name in mariadbd mariadb mariadb-admin mariadb-dump my_print_defaults resolveip perror; do
	[ -f "$stage/rootfs/usr/libexec-mariadb/$name" ] || continue
	cat >"$stage/rootfs/usr/bin/$name" <<SHIM
#!/bin/sh
set -eu
ROOT=\$(CDPATH= cd -- "\$(dirname -- "\$0")/../.." && pwd)
LD_LIBRARY_PATH="\$ROOT/lib:\$ROOT/usr/lib\${LD_LIBRARY_PATH:+:\$LD_LIBRARY_PATH}" \\
	exec "\$ROOT/lib/MUSL_NAME" "\$ROOT/usr/libexec-mariadb/$name" "\$@"
SHIM
	chmod 0755 "$stage/rootfs/usr/bin/$name"
	sed -i "s|MUSL_NAME|$MUSL|" "$stage/rootfs/usr/bin/$name"
done
cp -a /usr/share/mariadb "$stage/rootfs/usr/share/mariadb"
[ -x "$stage/rootfs/lib/$MUSL" ] || {
	echo "build.sh: bundled musl loader $MUSL is missing" >&2
	exit 3
}

cat >"$stage/sbin/mariadb" <<'WRAP'
#!/bin/sh
# Start MariaDB from this package: initialise the data directory on first run,
# then exec the server through the bundled loader. Arguments reach the server
# unchanged, so the manifest's test_args can ask for --version.
set -eu
umask 007
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
DATA=${SAOPANEL_MARIADB_DATA:-/opt/saopanel/data/mariadb}
RUN=${SAOPANEL_MARIADB_RUN:-/run/saopanel/mariadb}
PORT=${SAOPANEL_MARIADB_PORT:-3306}
export LD_LIBRARY_PATH="$ROOT/rootfs/lib:$ROOT/rootfs/usr/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"

# The socket is the management credential. It is reachable by the database
# account and by the panel's saopanel-db group only; www-php must never be a
# member. The setgid bit makes the socket and pid file inherit that group even
# though MariaDB creates them after this script has exec'd the server.
prepare_runtime_dir() {
	mkdir -p "$RUN"
	# A container's entrypoint may already have handed the directory to
	# mysql:saopanel-db before a process with that supplementary group exists.
	# The owner can still chmod it; only a wrong group needs the privileged
	# chgrp, and that requires the unit's group.
	if [ "$(stat -c '%G' "$RUN" 2>/dev/null || true)" != "saopanel-db" ]; then
		if ! chgrp saopanel-db "$RUN" 2>/dev/null; then
			echo "mariadb: $RUN must be group-owned by saopanel-db; create the group and run the service as mysql:saopanel-db" >&2
			exit 3
		fi
	fi
	chmod 2770 "$RUN"
}

# The data directory is not shared with the panel: management goes through the
# socket, never by reading the database files.
prepare_data_dir() {
	mkdir -p "$DATA"
	chmod 0700 "$DATA"
}

case "${1:-}" in
--version | -V)
	exec "$ROOT/rootfs/usr/bin/mariadbd" --version
	;;
--test-config)
	# What ExecStartPre runs: the binaries load and the config parses, without
	# touching the data or runtime directories. The installer's config test
	# drops to mysql but is not the unit, so it must not require the unit's
	# supplementary group just to prove the binary works.
	"$ROOT/rootfs/usr/bin/mariadbd" --version >/dev/null
	exit 0
	;;
esac

prepare_data_dir
prepare_runtime_dir
if [ ! -d "$DATA/mysql" ]; then
	echo "mariadb: initialising $DATA" >&2
	# --auth-root-socket-user=mysql creates a *separate* mysql@localhost
	# account. It does not rebind root@localhost: MariaDB's unix_socket plugin
	# compares the DB account name with the OS account name, with no alias map.
	sh "$ROOT/rootfs/usr/bin/mariadb-install-db" \
		--basedir="$ROOT/rootfs/usr" --datadir="$DATA" \
		--auth-root-authentication-method=socket \
		--auth-root-socket-user=mysql --skip-test-db >&2
fi

# The server executes this file during startup, before it accepts connections.
# It is idempotent: an upgrade or restart reasserts the same socket-only
# accounts instead of depending on the state of the previous data directory.
# It lives in the private data directory, not the group-shared run directory,
# so the panel's group can dial the socket but cannot rewrite startup SQL.
# There is deliberately no password here; peer credentials are the credential.
#
# These are three independent account-name/OS-user bindings:
#   root@localhost      -> OS root only
#   mysql@localhost     -> OS mysql only (root-equivalent for the service account)
#   saopanel@localhost  -> OS saopanel only (panel management)
init_sql="$DATA/saopanel-init.sql"
cat >"$init_sql" <<'SQL'
CREATE USER IF NOT EXISTS 'saopanel'@'localhost' IDENTIFIED VIA unix_socket;
ALTER USER 'saopanel'@'localhost' IDENTIFIED VIA unix_socket;
GRANT ALL PRIVILEGES ON *.* TO 'saopanel'@'localhost' WITH GRANT OPTION;
CREATE USER IF NOT EXISTS 'mysql'@'localhost' IDENTIFIED VIA unix_socket;
ALTER USER 'mysql'@'localhost' IDENTIFIED VIA unix_socket;
GRANT ALL PRIVILEGES ON *.* TO 'mysql'@'localhost' WITH GRANT OPTION;
ALTER USER 'root'@'localhost' IDENTIFIED VIA unix_socket;
DROP USER IF EXISTS 'root'@'127.0.0.1';
DROP USER IF EXISTS 'root'@'::1';
DROP USER IF EXISTS 'root'@'%';
DROP USER IF EXISTS 'saopanel'@'127.0.0.1';
DROP USER IF EXISTS 'saopanel'@'::1';
DROP USER IF EXISTS 'saopanel'@'%';
DROP USER IF EXISTS 'mysql'@'127.0.0.1';
DROP USER IF EXISTS 'mysql'@'::1';
DROP USER IF EXISTS 'mysql'@'%';
SQL
chmod 0600 "$init_sql"

# A stale pid is not proof of a live server: a container restart can reuse the
# number for an unrelated process. Only a process whose command line names this
# package's mariadbd may block the start.
mariadbd_belongs_here() {
	pid=$1
	[ -n "$pid" ] || return 1
	[ -r "/proc/$pid/cmdline" ] || return 1
	cmdline=$(tr '\0' ' ' <"/proc/$pid/cmdline" 2>/dev/null || true)
	case "$cmdline" in
	*"$ROOT/rootfs/usr/bin/mariadbd"* | *"$ROOT/rootfs/usr/libexec-mariadb/mariadbd"*)
		return 0
		;;
	esac
	return 1
}

# A crashed previous run can leave its socket behind. Refuse to start over a
# live server, and remove only stale runtime files before binding a new one.
if [ -f "$RUN/mysqld.pid" ]; then
	old_pid=$(cat "$RUN/mysqld.pid" 2>/dev/null || true)
	if [ -n "$old_pid" ] && kill -0 "$old_pid" 2>/dev/null &&
		mariadbd_belongs_here "$old_pid"; then
		echo "mariadb: another server is already running (pid $old_pid)" >&2
		exit 3
	fi
	rm -f "$RUN/mysqld.pid"
fi
rm -f "$RUN/mysqld.sock" "$RUN/mysqld.sock.lock"

# MariaDB creates the Unix socket with mode 0777 and a zero umask, on purpose.
# The setgid directory already keeps www-php out, and this helper narrows the
# socket file itself as soon as the server binds it. It must not replace the
# foreground server: systemd's MAINPID stays mariadbd. It stays alive for the
# server's lifetime because a child that exits while mariadbd runs would be a
# zombie in a process that does not reap unknown children.
server_pid=$$
(
	i=0
	while [ ! -S "$RUN/mysqld.sock" ]; do
		i=$((i + 1))
		if ! kill -0 "$server_pid" 2>/dev/null; then
			exit 0
		fi
		if [ "$i" -gt 900 ]; then
			exit 0
		fi
		sleep 1
	done
	chgrp saopanel-db "$RUN/mysqld.sock" 2>/dev/null || true
	chmod 0770 "$RUN/mysqld.sock"
	while kill -0 "$server_pid" 2>/dev/null; do
		sleep 5
	done
) &

# Alpine's /etc/my.cnf.d/mariadb-server.cnf ships skip-networking. A bind
# address alone does not re-enable the listener, so the command line must turn
# networking back on explicitly.
exec "$ROOT/rootfs/usr/bin/mariadbd" \
	--datadir="$DATA" \
	--basedir="$ROOT/rootfs/usr" \
	--plugin-dir="$ROOT/rootfs/usr/lib/mariadb/plugin" \
	--lc-messages-dir="$ROOT/rootfs/usr/share/mariadb" \
	--socket="$RUN/mysqld.sock" \
	--pid-file="$RUN/mysqld.pid" \
	--skip-networking=0 \
	--port="$PORT" \
	--bind-address=127.0.0.1 \
	--skip-name-resolve \
	--character-set-server=utf8mb4 \
	--collation-server=utf8mb4_general_ci \
	--init-file="$init_sql" \
	"$@"
WRAP
sed -i "s|MUSL_NAME|$MUSL|" "$stage/sbin/mariadb"
chmod 0755 "$stage/sbin/mariadb"

cat >"$stage/manifest.json" <<JSON
{"id":"mariadb","version":"${VERSION}","build":"${BUILD}","arch":"${ARCH}","runtime":"alpine-rootfs"}
JSON

# Smoke test in the builder, as the account the unit will use: a root-run
# mariadbd refuses to start, and a package that cannot initialise its own data
# directory has no business being published.
# The staged tree is read by the runtime account during the smoke test; the
# published tarball keeps its own modes.
chmod -R a+rX "$stage"

addgroup -S mysql 2>/dev/null || true
adduser -S -D -H -G mysql mysql 2>/dev/null || true
# The build host has to model the unit's group contract: mysql owns the data
# directory, saopanel reaches only the socket through saopanel-db, and www-php
# is deliberately outside that group.
addgroup -S saopanel-db 2>/dev/null || true
addgroup -S www-php 2>/dev/null || true
adduser -S -D -H -G saopanel-db saopanel 2>/dev/null || true
adduser -S -D -H -G www-php www-php 2>/dev/null || true
addgroup mysql saopanel-db 2>/dev/null || true
su mysql -s /bin/sh -c 'id -nG' | tr ' ' '\n' | grep -qx saopanel-db || {
	echo "build.sh: the mysql smoke account did not receive supplementary group saopanel-db" >&2
	exit 3
}
su saopanel -s /bin/sh -c 'id -nG' | tr ' ' '\n' | grep -qx saopanel-db || {
	echo "build.sh: the saopanel smoke account is not in saopanel-db" >&2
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
version_out=$("$stage/sbin/mariadb" --version 2>&1) || {
	echo "build.sh: the packaged mariadbd does not run on ${ARCH}:" >&2
	printf '%s\n' "$version_out" >&2
	exit 3
}
case "$version_out" in
*"$VERSION"*) ;;
*)
	echo "build.sh: packaged mariadbd reports '${version_out}', wanted ${VERSION}" >&2
	exit 3
	;;
esac

# The smoke test starts the server as its runtime account. Under qemu the
# database bootstrap is emulated instruction by instruction and a MariaDB
# install-db run can take longer than the job allows, so a cross-arch build may
# skip it: the tarball's shape does not depend on the architecture, and the
# native leg has proved the payload works.
if [ "${SKIP_SMOKE:-0}" = "1" ]; then
	echo ">> smoke test skipped (SKIP_SMOKE=1, cross-arch build)"
else
smoke="$work/smoke"
mkdir -p "$smoke/data" "$smoke/run"
chmod 0755 "$smoke"
chmod 0700 "$smoke/data"
chown mysql:mysql "$smoke/data" "$smoke/run"
sock="$smoke/run/mysqld.sock"

# wait_for_socket blocks until the socket exists, the server dies, or 900s pass.
# Under qemu the first start (initdb / install-db through the emulated server)
# takes minutes rather than seconds, so the deadline is generous and a dead
# server is reported with its own log instead of a bare timeout.
wait_for_socket() {
	sock=$1 server=$2 log=$3 i=0
	while [ ! -S "$sock" ]; do
		i=$((i + 1))
		if ! kill -0 "$server" 2>/dev/null; then
			echo "build.sh: the bundled server exited during startup:" >&2
			cat "$log" >&2
			exit 3
		fi
		if [ "$i" -ge 900 ]; then
			echo "build.sh: the bundled server did not open its socket in 900s:" >&2
			cat "$log" >&2
			kill "$server" 2>/dev/null || true
			exit 3
		fi
		if [ "$((i % 60))" -eq 0 ]; then
			echo "build.sh: still waiting for $sock (${i}s)" >&2
		fi
		sleep 1
	done
}

su mysql -s /bin/sh -c "SAOPANEL_MARIADB_DATA=$smoke/data SAOPANEL_MARIADB_RUN=$smoke/run SAOPANEL_MARIADB_PORT=33061 '$stage/sbin/mariadb' --test-config"
su mysql -s /bin/sh -c "SAOPANEL_MARIADB_DATA=$smoke/data SAOPANEL_MARIADB_RUN=$smoke/run SAOPANEL_MARIADB_PORT=33061 '$stage/sbin/mariadb'" >"$work/server.log" 2>&1 &
server=$!
wait_for_socket "$sock" "$server" "$work/server.log"

# The setgid socket directory is what keeps mysql as the owner and lets the
# panel group read the socket without opening it to www-php.
run_meta=$(stat -c '%a %G' "$smoke/run")
[ "$run_meta" = "2770 saopanel-db" ] || {
	echo "build.sh: MariaDB runtime directory is '$run_meta', want '2770 saopanel-db'" >&2
	exit 3
}
# The wrapper's background permission fixer runs after the server binds, so the
# smoke test waits for the narrowed mode rather than racing it.
i=0
while [ "$(stat -c '%a' "$sock" 2>/dev/null || true)" != "770" ]; do
	i=$((i + 1))
	if [ "$i" -gt 10 ]; then
		break
	fi
	sleep 1
done
sock_meta=$(stat -c '%a %G' "$sock")
[ "$sock_meta" = "770 saopanel-db" ] || {
	echo "build.sh: MariaDB socket is '$sock_meta', want '770 saopanel-db'" >&2
	exit 3
}
data_mode=$(stat -c '%a' "$smoke/data")
[ "$data_mode" = "700" ] || {
	echo "build.sh: MariaDB data directory is mode $data_mode, want 700" >&2
	exit 3
}

# root remains a socket-only account, usable by the host root process; the
# MariaDB unix_socket plugin has no account-to-OS-user mapping, so the
# root-equivalent account for the mysql service account is mysql@localhost.
# The build script itself runs as root, so this direct invocation proves the
# root@localhost/OS-root boundary. The tests below prove OS mysql and OS
# saopanel cannot cross into that account.
"$stage/rootfs/usr/bin/mariadb" --socket="$sock" -uroot -e 'SELECT 1' >/dev/null
su mysql -s /bin/sh -c "'$stage/rootfs/usr/bin/mariadb' --socket='$sock' -umysql -e 'CREATE DATABASE mysql_smoke; DROP DATABASE mysql_smoke;'" >/dev/null

# The managed accounts must be socket-authenticated and must not exist on any
# network host.
cat >"$work/mariadb-admin-check.sql" <<'SQL'
SELECT CONCAT('saopanel=', plugin) FROM mysql.user WHERE User = 'saopanel' AND Host = 'localhost';
SELECT CONCAT('root=', plugin) FROM mysql.user WHERE User = 'root' AND Host = 'localhost';
SELECT CONCAT('mysql=', plugin) FROM mysql.user WHERE User = 'mysql' AND Host = 'localhost';
SELECT CONCAT('network=', COUNT(*)) FROM mysql.user WHERE User IN ('root', 'saopanel', 'mysql') AND Host <> 'localhost';
SQL
i=0
while :; do
	admin_out=$(su mysql -s /bin/sh -c "'$stage/rootfs/usr/bin/mariadb' --socket='$sock' -umysql -N -B < '$work/mariadb-admin-check.sql'" 2>/dev/null || true)
	saopanel_plugin=$(printf '%s\n' "$admin_out" | sed -n 's/^saopanel=//p')
	root_plugin=$(printf '%s\n' "$admin_out" | sed -n 's/^root=//p')
	mysql_plugin=$(printf '%s\n' "$admin_out" | sed -n 's/^mysql=//p')
	network_accounts=$(printf '%s\n' "$admin_out" | sed -n 's/^network=//p')
	if [ "$saopanel_plugin" = "unix_socket" ] &&
		[ "$root_plugin" = "unix_socket" ] &&
		[ "$mysql_plugin" = "unix_socket" ] &&
		[ "$network_accounts" = "0" ]; then
		break
	fi
	i=$((i + 1))
	if [ "$i" -gt 30 ]; then
		break
	fi
	sleep 1
done
[ "$saopanel_plugin" = "unix_socket" ] || {
	echo "build.sh: saopanel MariaDB account uses '$saopanel_plugin', want unix_socket" >&2
	exit 3
}
[ "$root_plugin" = "unix_socket" ] || {
	echo "build.sh: root@localhost uses '$root_plugin', want unix_socket" >&2
	exit 3
}
[ "$mysql_plugin" = "unix_socket" ] || {
	echo "build.sh: mysql@localhost uses '$mysql_plugin', want unix_socket" >&2
	exit 3
}
[ "$network_accounts" = "0" ] || {
	echo "build.sh: MariaDB still has $network_accounts network root/saopanel/mysql account(s)" >&2
	exit 3
}

if "$stage/rootfs/usr/bin/mariadb" --socket="$sock" -umysql -e 'SELECT 1' >/dev/null 2>&1; then
	echo "build.sh: OS user root can log in as MariaDB mysql" >&2
	exit 3
fi
su saopanel -s /bin/sh -c "'$stage/rootfs/usr/bin/mariadb' --socket='$sock' -usaopanel -e 'CREATE DATABASE saopanel_smoke; DROP DATABASE saopanel_smoke;'" >/dev/null

if su saopanel -s /bin/sh -c "'$stage/rootfs/usr/bin/mariadb' --socket='$sock' -uroot -e 'SELECT 1'" >/dev/null 2>&1; then
	echo "build.sh: OS user saopanel can log in as MariaDB root" >&2
	exit 3
fi
if su mysql -s /bin/sh -c "'$stage/rootfs/usr/bin/mariadb' --socket='$sock' -uroot -e 'SELECT 1'" >/dev/null 2>&1; then
	echo "build.sh: OS user mysql can log in as MariaDB root instead of mysql@localhost" >&2
	exit 3
fi
if su saopanel -s /bin/sh -c "'$stage/rootfs/usr/bin/mariadb' --socket='$sock' -umysql -e 'SELECT 1'" >/dev/null 2>&1; then
	echo "build.sh: OS user saopanel can log in as MariaDB mysql" >&2
	exit 3
fi
if su www-php -s /bin/sh -c "'$stage/rootfs/usr/bin/mariadb' --socket='$sock' -usaopanel -e 'SELECT 1'" >/dev/null 2>&1; then
	echo "build.sh: www-php can reach the MariaDB management socket" >&2
	exit 3
fi

# Prove the TCP listener is reachable, then prove root is not an empty-password
# network account and saopanel is not accepted over TCP either. The socket and
# TCP listeners need not become ready in the same instant. A server-side
# refusal (1045 access denied, 1130 host not allowed, etc.) proves the listener
# is up; a transport-level failure does not.
i=0
while :; do
	tcp_probe=$(su www-php -s /bin/sh -c "'$stage/rootfs/usr/bin/mariadb' -h127.0.0.1 -P33061 -uno_such_user -e 'SELECT 1'" 2>&1 || true)
	# Server-side refusals must stay before the transport-failure patterns:
	# the client can prefix a TLS handshake error with ERROR 2002 even when the
	# server actually refused with 1130.
	case "$tcp_probe" in
	*"Access denied"* | *"is not allowed to connect"* | *"1130"* | *"ERROR 1045"* | *"ERROR 1129"* | *"ERROR 1040"*)
		break
		;;
	*"Can't connect"* | *"ERROR 2002"* | *"ERROR 2003"* | *"Connection refused"*)
		# Listener not ready yet; never treat this as proof of reachability.
		:
		;;
	esac
	if ! kill -0 "$server" 2>/dev/null; then
		echo "build.sh: the bundled server exited before the TCP listener was ready:" >&2
		cat "$work/server.log" >&2
		exit 3
	fi
	i=$((i + 1))
	if [ "$i" -gt 30 ]; then
		echo "build.sh: MariaDB TCP listener is not reachable for the network-auth check" >&2
		printf '%s\n' "$tcp_probe" >&2
		echo "build.sh: server log follows:" >&2
		cat "$work/server.log" >&2
		exit 3
	fi
	sleep 1
done
if su www-php -s /bin/sh -c "'$stage/rootfs/usr/bin/mariadb' -h127.0.0.1 -P33061 -uroot -e 'SELECT 1'" >/dev/null 2>&1; then
	echo "build.sh: MariaDB root logs in over TCP without a password" >&2
	exit 3
fi
for user in root saopanel mysql; do
	if su www-php -s /bin/sh -c "'$stage/rootfs/usr/bin/mariadb' -h127.0.0.1 -P33061 -u$user -e 'SELECT 1'" >/dev/null 2>&1; then
		echo "build.sh: MariaDB $user logs in over TCP instead of requiring the Unix socket" >&2
		exit 3
	fi
done

kill "$server" 2>/dev/null || true
wait "$server" 2>/dev/null || true
fi

name="mariadb-${VERSION}-${BUILD}-linux-${ARCH}.tar.gz"
mkdir -p /w/dist
tar -C "$stage" -czf "/w/dist/$name" sbin rootfs manifest.json
printf '%s\n' "$VERSION" >"/w/dist/mariadb-version-${ARCH}.txt"
(cd /w/dist && { grep -v "  ${name}\$" SHA256SUMS 2>/dev/null || true; sha256sum "$name"; } >SHA256SUMS.new && mv SHA256SUMS.new SHA256SUMS)
echo ">> artefact: /w/dist/$name"
ls -lh "/w/dist/$name"
cat /w/dist/SHA256SUMS
