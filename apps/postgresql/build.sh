#!/bin/sh
# Build a PostgreSQL app package from a digest-pinned Alpine 3.20 rootfs.
#
# Same shape as the MariaDB package: the server, its libraries and its share
# files travel with the package, and a wrapper initialises the data directory on
# first start. The unit runs as the host's `postgres` account (manifest
# runtime.user); PostgreSQL refuses to start as root.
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
		-v "$PWD:/w" -w /w "$ALPINE_IMAGE" /bin/sh ./apps/postgresql/build.sh
fi

case "$ARCH" in
amd64) MUSL=ld-musl-x86_64.so.1 ;;
arm64) MUSL=ld-musl-aarch64.so.1 ;;
*)
	echo "build.sh: unsupported architecture $ARCH" >&2
	exit 2
	;;
esac

echo ">> Alpine $(cat /etc/alpine-release), PostgreSQL, ${ARCH}"
apk add --no-cache postgresql16 postgresql16-client >/dev/null

# postgresql-common points /usr/bin/postgres at /usr/libexec/postgresql,
# which is itself a symlink to the versioned directory. Resolve the link
# before copying: a package built from /usr/bin would carry every busybox
# applet and absolute links that cannot resolve inside the panel's rootfs.
POSTGRES=$(command -v postgres 2>/dev/null || true)
if [ -n "$POSTGRES" ]; then
	POSTGRES=$(readlink -f "$POSTGRES" 2>/dev/null || true)
fi
if [ -z "$POSTGRES" ]; then
	POSTGRES=$(find /usr/libexec -type f -name postgres 2>/dev/null | head -1)
fi
[ -n "$POSTGRES" ] && [ -x "$POSTGRES" ] || {
	echo "build.sh: cannot locate the real postgres server binary" >&2
	exit 3
}
PGDIR=$(dirname "$POSTGRES")
INITDB="$PGDIR/initdb"
PSQL="$PGDIR/psql"
for bin in "$POSTGRES" "$INITDB" "$PSQL"; do
	[ -x "$bin" ] || {
		echo "build.sh: $bin is missing from the postgresql package" >&2
		exit 3
	}
done

VERSION=$("$POSTGRES" --version | awk '{print $3}')
PGVER=${VERSION%%.*}
SHARE=$(ls -d /usr/share/postgresql"$PGVER" 2>/dev/null || ls -d /usr/share/postgresql* | head -1)
[ -n "$SHARE" ] || {
	echo "build.sh: cannot locate the PostgreSQL share directory" >&2
	exit 3
}
SHARE=$(readlink -f "$SHARE")
[ -n "$VERSION" ] && [ -d "$SHARE" ] || {
	echo "build.sh: cannot locate the PostgreSQL version or share directory" >&2
	exit 3
}

# PostgreSQL is linked against Alpine's ICU. The data file is not a shared
# library and therefore is not covered by /usr/lib; the wrapper points ICU at
# this package copy so the host's ICU version and data never matter.
ICU_DAT=$(find /usr/share/icu -type f -name 'icudt*.dat' 2>/dev/null | head -1)
[ -n "$ICU_DAT" ] || {
	echo "build.sh: cannot locate the ICU data file under /usr/share/icu" >&2
	exit 3
}
ICU_DIR=$(dirname "$ICU_DAT")
ICU_NAME=$(basename "$ICU_DIR")
ICU_FILE=$(basename "$ICU_DAT")
echo ">> PostgreSQL ${VERSION} (ICU ${ICU_NAME})"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
# mktemp gives 0700 root: the smoke test below runs as the runtime account, which
# could not even reach the staged binary through that directory.
chmod 0755 "$work"
stage="$work/stage"
mkdir -p "$stage/rootfs/lib" "$stage/rootfs/usr/lib" "$stage/rootfs/usr/libexec" "$stage/sbin"

# The runtime payload. PostgreSQL's binaries live in a private directory, so the
# whole of it is copied rather than a hand-picked list of tools.
cp -aL /lib/. "$stage/rootfs/lib/"
cp -aL /usr/lib/. "$stage/rootfs/usr/lib/"
mkdir -p "$stage/rootfs/usr/share" "$stage/rootfs/usr/bin"
cp -a "$PGDIR" "$stage/rootfs/usr/libexec/postgresql$PGVER"
cp -a "$SHARE" "$stage/rootfs/usr/share/$(basename "$SHARE")"
cp -a /usr/share/icu "$stage/rootfs/usr/share/icu"
# postgresql-common publishes the clients through /usr/bin symlinks into the
# private versioned directory. The panel's backup jobs invoke psql, pg_dump and
# pg_restore by name, so those three are mandatory package contents. Copy
# through the links now; the symlink sweep below refuses any link that survives.
for tool in createdb pg_isready; do
	if [ -x "/usr/bin/$tool" ]; then
		cp -L "/usr/bin/$tool" "$stage/rootfs/usr/bin/$tool"
	fi
done
for tool in psql pg_dump pg_restore; do
	if [ ! -f "/usr/bin/$tool" ] || [ ! -x "/usr/bin/$tool" ]; then
		echo "build.sh: /usr/bin/$tool is missing from postgresql16-client" >&2
		exit 3
	fi
	cp -L "/usr/bin/$tool" "$stage/rootfs/usr/bin/$tool"
done

# postgresql-common leaves absolute symlinks such as
# /usr/bin/psql -> /usr/libexec/postgresql/psql in the installed tree. Those
# cannot resolve inside the package root, and busybox applet links are not part
# of PostgreSQL at all. Replace PostgreSQL links with their real bytes and drop
# everything else before the tarball is written.
find "$stage/rootfs" -type l >"$work/symlinks.list"
symlink_count=$(wc -l <"$work/symlinks.list" | tr -d ' ')
replaced=0
removed=0
while IFS= read -r link; do
	[ -n "$link" ] || continue
	target=$(readlink "$link")
	case "$target" in
	/usr/libexec/postgresql/* | /usr/libexec/postgresql[0-9]*/* | /usr/share/postgresql*/*)
		if [ -f "$target" ]; then
			rm -f "$link"
			cp -L "$target" "$link"
			replaced=$((replaced + 1))
		else
			rm -f "$link"
			removed=$((removed + 1))
		fi
		;;
	*)
		rm -f "$link"
		removed=$((removed + 1))
		;;
	esac
done <"$work/symlinks.list"
echo ">> rootfs symlinks: ${symlink_count} found, ${replaced} dereferenced, ${removed} removed"

find "$stage/rootfs" -type l >"$work/symlinks.remaining"
if [ -s "$work/symlinks.remaining" ]; then
	echo "build.sh: rootfs still contains symlinks; refusing to package:" >&2
	cat "$work/symlinks.remaining" >&2
	exit 3
fi

[ -f "$stage/rootfs/usr/share/icu/$ICU_NAME/$ICU_FILE" ] || {
	echo "build.sh: the staged ICU data file is missing" >&2
	exit 3
}
ls "$stage/rootfs/usr/lib"/libicuuc.so.* >/dev/null 2>&1 || {
	echo "build.sh: the staged libicuuc.so is missing" >&2
	exit 3
}
[ -f "$stage/rootfs/usr/lib/postgresql$PGVER/dict_snowball.so" ] || {
	echo "build.sh: the staged dict_snowball.so is missing" >&2
	exit 3
}
for bin in postgres initdb psql; do
	staged="$stage/rootfs/usr/libexec/postgresql$PGVER/$bin"
	if [ ! -f "$staged" ] || [ ! -x "$staged" ]; then
		echo "build.sh: $staged is not a regular executable" >&2
		exit 3
	fi
done
for tool in psql pg_dump pg_restore; do
	staged="$stage/rootfs/usr/bin/$tool"
	if [ ! -f "$staged" ] || [ -L "$staged" ] || [ ! -x "$staged" ]; then
		echo "build.sh: the staged $tool client is not a regular executable" >&2
		exit 3
	fi
done
[ -x "$stage/rootfs/lib/$MUSL" ] || {
	echo "build.sh: bundled musl loader $MUSL is missing" >&2
	exit 3
}

cat >"$stage/sbin/postgres" <<'WRAP'
#!/bin/sh
# Start PostgreSQL from this package: initdb on first run, then exec the server
# through the bundled loader. The data directory is the layout's data slot for
# this app; the installer creates it and hands it to the postgres account.
set -eu
umask 007
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
DATA=${SAOPANEL_PG_DATA:-/opt/saopanel/data/postgresql}
RUN=${SAOPANEL_PG_RUN:-/run/saopanel/postgresql}
PORT=${SAOPANEL_PG_PORT:-5432}
BIN="$ROOT/rootfs/usr/libexec/postgresqlPGVER"
SHARE="$ROOT/rootfs/usr/share/PG_SHARE"
MUSL="$ROOT/rootfs/lib/MUSL_NAME"
LIBDIR="$ROOT/rootfs/usr/lib/postgresqlPGVER"
ICU_DATA="$ROOT/rootfs/usr/share/icu/ICU_DATA_NAME"
export LD_LIBRARY_PATH="$ROOT/rootfs/lib:$ROOT/rootfs/usr/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
export ICU_DATA

# Peer authentication makes the socket the management credential. The socket
# directory belongs to the database account and the panel's saopanel-db group;
# www-php is not a member and therefore cannot open a peer session.
prepare_runtime_dir() {
	mkdir -p "$RUN"
	# A container's entrypoint may already have handed the directory to
	# postgres:saopanel-db. The owner can chmod it without being in the group;
	# only a wrong group needs the privileged chgrp.
	if [ "$(stat -c '%G' "$RUN" 2>/dev/null || true)" != "saopanel-db" ]; then
		if ! chgrp saopanel-db "$RUN" 2>/dev/null; then
			echo "postgresql: $RUN must be group-owned by saopanel-db; create the group and run the service as postgres:saopanel-db" >&2
			exit 3
		fi
	fi
	chmod 2770 "$RUN"
}

# The panel administers the server through the socket. It never reads the
# database files, so the data directory stays private to postgres.
prepare_data_dir() {
	mkdir -p "$DATA"
	chmod 0700 "$DATA"
}

case "${1:-}" in
--version | -V)
	exec "$MUSL" "$BIN/postgres" --version
	;;
--test-config)
	# The installer's config test drops to postgres but is not the unit; it
	# proves the binary loads without requiring the unit's saopanel-db group.
	# The real start below prepares and validates the socket directory.
	"$MUSL" "$BIN/postgres" --version >/dev/null
	exit 0
	;;
esac

prepare_data_dir
prepare_runtime_dir
if [ ! -f "$DATA/PG_VERSION" ]; then
	echo "postgresql: initialising $DATA" >&2
	# The bootstrap superuser is the DB role named saopanel, and peer auth maps
	# the panel's OS account of the same name onto it. There is no password.
	"$MUSL" "$BIN/initdb" -D "$DATA" -U saopanel \
		--auth-local=peer --auth-host=scram-sha-256 \
		--locale=C --locale-provider=libc --encoding=UTF8 \
		-c dynamic_library_path="$LIBDIR" \
		-L "$SHARE" >&2
fi

# The setgid directory gives the socket its group in every backend. When the
# unit also puts postgres in saopanel-db (systemd Group=, or a host account),
# set the option explicitly as well; the direct backend without that membership
# still gets the same result from the directory.
socket_group_arg=
if id -nG 2>/dev/null | tr ' ' '\n' | grep -qx saopanel-db; then
	socket_group_arg="-c unix_socket_group=saopanel-db"
fi

exec "$MUSL" "$BIN/postgres" -D "$DATA" -k "$RUN" -p "$PORT" \
	-c listen_addresses=127.0.0.1 \
	-c dynamic_library_path="$LIBDIR" \
	-c unix_socket_permissions=0770 \
	$socket_group_arg \
	"$@"
WRAP
sed -i -e "s|MUSL_NAME|$MUSL|" -e "s|PG_SHARE|$(basename "$SHARE")|" \
	-e "s|PGVER|$PGVER|" -e "s|ICU_DATA_NAME|$ICU_NAME|" "$stage/sbin/postgres"
chmod 0755 "$stage/sbin/postgres"

cat >"$stage/sbin/psql" <<'PSQL'
#!/bin/sh
# Run the packaged psql with the packaged libraries and loader. Without this,
# psql loads the host's readline and fails with rl_readline_name.
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
LD_LIBRARY_PATH="$ROOT/rootfs/lib:$ROOT/rootfs/usr/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
export LD_LIBRARY_PATH
exec "$ROOT/rootfs/lib/MUSL_NAME" "$ROOT/rootfs/usr/bin/psql" "$@"
PSQL
sed -i "s|MUSL_NAME|$MUSL|" "$stage/sbin/psql"
chmod 0755 "$stage/sbin/psql"

for client in pg_dump pg_restore; do
	cat >"$stage/sbin/$client" <<'CLIENT'
#!/bin/sh
# Run the packaged client with the bundled loader and libraries. The raw
# Alpine binary cannot resolve libpq, libzstd or liblz4 on a host without the
# matching packages; the panel's backup jobs execute this wrapper by path.
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
LD_LIBRARY_PATH="$ROOT/rootfs/lib:$ROOT/rootfs/usr/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
export LD_LIBRARY_PATH
exec "$ROOT/rootfs/lib/MUSL_NAME" "$ROOT/rootfs/usr/bin/CLIENT_NAME" "$@"
CLIENT
	sed -i -e "s|MUSL_NAME|$MUSL|" -e "s|CLIENT_NAME|$client|" "$stage/sbin/$client"
	chmod 0755 "$stage/sbin/$client"
done

for bin in "$stage/sbin/postgres" "$stage/sbin/psql" \
	"$stage/sbin/pg_dump" "$stage/sbin/pg_restore"; do
	[ -f "$bin" ] && [ -x "$bin" ] || {
		echo "build.sh: $bin is not a regular executable" >&2
		exit 3
	}
done
for client in pg_dump pg_restore; do
	"$stage/sbin/$client" --version >/dev/null || {
		echo "build.sh: the packaged $client wrapper cannot load its libraries" >&2
		exit 3
	}
done

cat >"$stage/manifest.json" <<JSON
{"id":"postgresql","version":"${VERSION}","build":"${BUILD}","arch":"${ARCH}","runtime":"alpine-rootfs"}
JSON

# Smoke test in the builder, as the account the unit will use: initdb refuses to
# run as root, so a package that only works as root would never start on a host.
# The staged tree is read by the runtime account during the smoke test; the
# published tarball keeps its own modes.
chmod -R a+rX "$stage"

addgroup -S postgres 2>/dev/null || true
adduser -S -D -H -G postgres postgres 2>/dev/null || true
# Model the unit's peer-auth contract: postgres owns the data, saopanel reaches
# the socket through saopanel-db, and www-php is deliberately outside it.
addgroup -S saopanel-db 2>/dev/null || true
addgroup -S www-php 2>/dev/null || true
adduser -S -D -H -G saopanel-db saopanel 2>/dev/null || true
adduser -S -D -H -G www-php www-php 2>/dev/null || true
addgroup postgres saopanel-db 2>/dev/null || true
su postgres -s /bin/sh -c 'id -nG' | tr ' ' '\n' | grep -qx saopanel-db || {
	echo "build.sh: the postgres smoke account did not receive supplementary group saopanel-db" >&2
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
version_out=$("$stage/sbin/postgres" --version 2>&1) || {
	echo "build.sh: the packaged postgres does not run on ${ARCH}:" >&2
	printf '%s\n' "$version_out" >&2
	exit 3
}
case "$version_out" in
*"$VERSION"*) ;;
*)
	echo "build.sh: packaged postgres reports '${version_out}', wanted ${VERSION}" >&2
	exit 3
	;;
esac

# The smoke test starts the server as its runtime account. Under qemu the
# database bootstrap is emulated instruction by instruction and a PostgreSQL
# initdb run can take longer than the job allows, so a cross-arch build may
# skip it: the tarball's shape does not depend on the architecture, and the
# native leg has proved the payload works.
if [ "${SKIP_SMOKE:-0}" = "1" ]; then
	echo ">> smoke test skipped (SKIP_SMOKE=1, cross-arch build)"
else
smoke="$work/smoke"
mkdir -p "$smoke/data" "$smoke/run"
chmod 0755 "$smoke"
chmod 0700 "$smoke/data"
chown postgres:postgres "$smoke/data" "$smoke/run"
sock="$smoke/run/.s.PGSQL.54321"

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

# The client wrapper lets the smoke test switch OS accounts without repeating
# the bundled loader and library path.
cat >"$work/psql" <<PSQL
#!/bin/sh
set -eu
LD_LIBRARY_PATH="$stage/rootfs/lib:$stage/rootfs/usr/lib"
export LD_LIBRARY_PATH
exec "$stage/rootfs/lib/$MUSL" "$stage/rootfs/usr/bin/psql" "\$@"
PSQL
chmod 0755 "$work/psql"

su postgres -s /bin/sh -c "SAOPANEL_PG_DATA=$smoke/data SAOPANEL_PG_RUN=$smoke/run SAOPANEL_PG_PORT=54321 '$stage/sbin/postgres' --test-config"
su postgres -s /bin/sh -c "SAOPANEL_PG_DATA=$smoke/data SAOPANEL_PG_RUN=$smoke/run SAOPANEL_PG_PORT=54321 '$stage/sbin/postgres'" >"$work/server.log" 2>&1 &
server=$!
wait_for_socket "$sock" "$server" "$work/server.log"

# The socket directory and socket are group-only, and the data directory stays
# private to postgres.
run_meta=$(stat -c '%a %G' "$smoke/run")
[ "$run_meta" = "2770 saopanel-db" ] || {
	echo "build.sh: PostgreSQL runtime directory is '$run_meta', want '2770 saopanel-db'" >&2
	exit 3
}
sock_meta=$(stat -c '%a %G' "$sock")
[ "$sock_meta" = "770 saopanel-db" ] || {
	echo "build.sh: PostgreSQL socket is '$sock_meta', want '770 saopanel-db'" >&2
	exit 3
}
data_mode=$(stat -c '%a' "$smoke/data")
[ "$data_mode" = "700" ] || {
	echo "build.sh: PostgreSQL data directory is mode $data_mode, want 700" >&2
	exit 3
}

grep -Eq '^local[[:space:]]+all[[:space:]]+all[[:space:]]+peer([[:space:]]|$)' "$smoke/data/pg_hba.conf" || {
	echo "build.sh: pg_hba.conf has no local peer rule" >&2
	exit 3
}
grep -Eq '^host[[:space:]]+all[[:space:]]+all[[:space:]]+127\.0\.0\.1/32[[:space:]]+scram-sha-256([[:space:]]|$)' "$smoke/data/pg_hba.conf" || {
	echo "build.sh: pg_hba.conf does not require scram-sha-256 for IPv4 hosts" >&2
	exit 3
}
grep -Eq '^host[[:space:]]+all[[:space:]]+all[[:space:]]+::1/128[[:space:]]+scram-sha-256([[:space:]]|$)' "$smoke/data/pg_hba.conf" || {
	echo "build.sh: pg_hba.conf does not require scram-sha-256 for IPv6 hosts" >&2
	exit 3
}

# The panel OS account maps to the saopanel DB role by peer credentials and is
# a real administrator. There is no password in any file.
cat >"$work/pg-role-check.sql" <<'SQL'
SELECT current_user, rolsuper FROM pg_roles WHERE rolname = current_user;
SQL
role_check=$(su saopanel -s /bin/sh -c "'$work/psql' -h '$smoke/run' -p 54321 -U saopanel -d postgres -At -f '$work/pg-role-check.sql'")
[ "$role_check" = "saopanel|t" ] || {
	echo "build.sh: PostgreSQL peer login returned '$role_check', want 'saopanel|t'" >&2
	exit 3
}
su saopanel -s /bin/sh -c "'$work/psql' -h '$smoke/run' -p 54321 -U saopanel -d postgres -q -c 'CREATE DATABASE saopanel_smoke' -c 'DROP DATABASE saopanel_smoke'" >/dev/null

if su www-php -s /bin/sh -c "'$work/psql' -h '$smoke/run' -p 54321 -U saopanel -d postgres -w -c 'SELECT 1'" >/dev/null 2>&1; then
	echo "build.sh: www-php can reach the PostgreSQL management socket" >&2
	exit 3
fi
if su saopanel -s /bin/sh -c "'$work/psql' -h '$smoke/run' -p 54321 -U postgres -d postgres -w -c 'SELECT 1'" >/dev/null 2>&1; then
	echo "build.sh: OS user saopanel can log in as PostgreSQL role postgres" >&2
	exit 3
fi

# The socket is the management path. A TCP client still has to authenticate,
# and there is no saopanel password to supply.
tcp_probe=$(su saopanel -s /bin/sh -c "'$work/psql' -h 127.0.0.1 -p 54321 -U saopanel -d postgres -w -c 'SELECT 1'" 2>&1 || true)
case "$tcp_probe" in
*"no password supplied"* | *"password authentication failed"*) ;;
*)
	echo "build.sh: PostgreSQL TCP listener is not enforcing password auth" >&2
	printf '%s\n' "$tcp_probe" >&2
	exit 3
	;;
esac

kill "$server" 2>/dev/null || true
wait "$server" 2>/dev/null || true
fi

# Final guard at the packaging boundary. The smoke test writes under $work,
# not $stage, but a future step must not be able to reintroduce a link.
find "$stage/rootfs" -type l >"$work/symlinks.final"
if [ -s "$work/symlinks.final" ]; then
	echo "build.sh: rootfs still contains symlinks; refusing to package:" >&2
	cat "$work/symlinks.final" >&2
	exit 3
fi

name="postgresql-${VERSION}-${BUILD}-linux-${ARCH}.tar.gz"
mkdir -p /w/dist
tar -C "$stage" -czf "/w/dist/$name" sbin rootfs manifest.json
printf '%s\n' "$VERSION" >"/w/dist/postgresql-version-${ARCH}.txt"
(cd /w/dist && { grep -v "  ${name}\$" SHA256SUMS 2>/dev/null || true; sha256sum "$name"; } >SHA256SUMS.new && mv SHA256SUMS.new SHA256SUMS)
echo ">> artefact: /w/dist/$name"
ls -lh "/w/dist/$name"
cat /w/dist/SHA256SUMS
