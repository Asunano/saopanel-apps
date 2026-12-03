#!/bin/sh
# Build a Pure-FTPd app package from a digest-pinned Alpine 3.24 rootfs.
#
# pure-ftpd is chosen over vsftpd and proftpd for one reason that matters here:
# it does not need PAM. Its only dependencies are musl, OpenSSL and libsodium,
# and accounts come from its own database (`pure-pw`/puredb), which the panel can
# generate without touching /etc/passwd or PAM stacks. That is also what makes
# the package self-contained on hosts whose libc and auth stack we do not
# control.
#
# This is the one service in the repository that runs as root, and the manifest
# says so with a comment. FTP needs three privileges a capability set cannot
# reliably replace in pure-ftpd 1.0.54: bind port 21, chroot each session into
# the user's home, and switch the worker to that user's uid. Everything else the
# wrapper can constrain (no anonymous login, chroot everyone, a fixed passive
# range, idle and connection limits) is constrained in the argv below.
set -eu

APP_ID=pure-ftpd
BUILD=${BUILD:-sao-r3}
ARCH=${TARGETARCH:-$(uname -m)}
ALPINE_IMAGE=${ALPINE_IMAGE:-alpine:3.24@sha256:f59abe656b692d901e184be3445e084786602108599d2a51d229c0f5a48c71bf}

if [ ! -f /etc/alpine-release ]; then
	command -v docker >/dev/null || {
		echo "build.sh: docker is required outside Alpine" >&2
		exit 2
	}
	exec docker run --rm --platform "linux/${ARCH}" \
		-e BUILD="$BUILD" -e TARGETARCH="$ARCH" -e ALPINE_IMAGE="$ALPINE_IMAGE" \
		-v "$PWD:/w" -w /w "$ALPINE_IMAGE" /bin/sh ./apps/pure-ftpd/build.sh
fi

case "$ARCH" in
amd64) MUSL=ld-musl-x86_64.so.1 ;;
arm64) MUSL=ld-musl-aarch64.so.1 ;;
*)
	echo "build.sh: unsupported architecture $ARCH" >&2
	exit 2
	;;
esac

echo ">> Alpine $(cat /etc/alpine-release), Pure-FTPd, ${ARCH}"
apk add --no-cache pure-ftpd >/dev/null

SERVER=$(command -v pure-ftpd || echo /usr/sbin/pure-ftpd)
PUREPW=$(command -v pure-pw || echo /usr/bin/pure-pw)
for bin in "$SERVER" "$PUREPW"; do
	[ -x "$bin" ] || {
		echo "build.sh: $bin is missing from the pure-ftpd package" >&2
		exit 3
	}
done
# pure-ftpd has no --version flag: `-v` is rejected as an unknown option, and
# the version is only printed in the startup banner. It is read from the package
# database instead, which is the same number apk installed.
VERSION=$(awk -v pkg=pure-ftpd '
	/^P:/ { name = substr($0, 3) }
	/^V:/ { ver = substr($0, 3) }
	/^$/  { if (name == pkg) { print ver; exit } }
' /lib/apk/db/installed 2>/dev/null)
# The database carries the packaging revision (1.0.54-r0); the package version is
# what upstream released, and the artefact name already has its own -sao-rN.
VERSION=${VERSION%-r*}
case "$VERSION" in
[0-9]*.[0-9]*) ;;
*)
	echo "build.sh: cannot read the pure-ftpd version (got '$VERSION')" >&2
	apk list --installed pure-ftpd >&2 || true
	exit 3
	;;
esac
echo ">> Pure-FTPd ${VERSION}"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
chmod 0755 "$work"
stage="$work/stage"
mkdir -p "$stage/rootfs/lib" "$stage/rootfs/usr/lib" \
	"$stage/rootfs/usr/libexec-pure-ftpd" "$stage/rootfs/usr/bin" "$stage/sbin"

# The runtime payload. No package manager and no shell are shipped; the wrapper
# uses the host's /bin/sh. pure-ftpd is linked against musl and OpenSSL, and the
# host's libc may be glibc.
cp -aL /lib/. "$stage/rootfs/lib/"
cp -aL /usr/lib/. "$stage/rootfs/usr/lib/"
cp -L "$SERVER" "$stage/rootfs/usr/libexec-pure-ftpd/pure-ftpd"
# pure-pw is what the panel will use to add and remove accounts later; shipping
# it means account management never needs a compiler or a second package.
for tool in pure-pw pure-pwconvert pure-quotacheck; do
	src=$(command -v "$tool" || true)
	[ -n "$src" ] || src="/usr/bin/$tool"
	[ -x "$src" ] || src="/usr/sbin/$tool"
	[ -x "$src" ] || {
		echo "build.sh: $tool is missing from the pure-ftpd package" >&2
		exit 3
	}
	cp -L "$src" "$stage/rootfs/usr/bin/$tool"
done

cat >"$stage/sbin/pure-ftpd" <<'WRAP'
#!/bin/sh
# Start Pure-FTPd from this package.
#
# The daemon runs as root and gives each session away: it chroots into the
# account's home and switches to that account's uid. Accounts are virtual
# (puredb), not system accounts, so a site's FTP login is not a shell account —
# which is the whole reason this daemon was chosen over a PAM-backed one.
set -eu
umask 007
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
DATA=${SAOPANEL_FTP_DATA:-/opt/saopanel/data/pure-ftpd}
HOME_ROOT=${SAOPANEL_FTP_HOME:-/opt/saopanel/www}
PORT=${SAOPANEL_FTP_PORT:-21}
PASSIVE=${SAOPANEL_FTP_PASSIVE:-30000:30009}
PASSWD_FILE="$DATA/pureftpd.passwd"
PDB="$DATA/pureftpd.pdb"
SERVER="$ROOT/rootfs/usr/libexec-pure-ftpd/pure-ftpd"
PUREPW="$ROOT/rootfs/usr/bin/pure-pw"
# The bundled loader resolves its libraries from the package, never from the
# host: a glibc machine has no libevent/libsodium at the paths musl would search.
export LD_LIBRARY_PATH="$ROOT/rootfs/lib:$ROOT/rootfs/usr/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"

MUSL="$ROOT/rootfs/lib/MUSL_NAME"
VERSION="__VERSION__"

ensure_db() {
	mkdir -p "$DATA"
	chmod 0700 "$DATA" 2>/dev/null || true
	[ -f "$PDB" ] && return 0
	: >"$PASSWD_FILE"
	# An empty account database is a server nobody can log into, which is the
	# correct state until the panel adds one. Verified against pure-pw 1.0.54:
	# an empty passwd file produces a valid, loadable database.
	"$MUSL" "$PUREPW" mkdb "$PDB" -f "$PASSWD_FILE" >/dev/null || {
		echo "pure-ftpd: cannot create an account database at $PDB" >&2
		exit 3
	}
}

# pure-ftpd has no --version and no --test-config. The version is stamped in at
# build time; the configuration test starts the daemon on a port the service is
# not using and checks that it is still alive two seconds later. A daemon that
# rejects its argv or its database exits long before that.
case "${1:-}" in
--version | -V)
	echo "pure-ftpd v${VERSION}"
	exit 0
	;;
--test-config)
	ensure_db
	mkdir -p "$HOME_ROOT" 2>/dev/null || true
	test_port=2121
	[ "$PORT" = "$test_port" ] && test_port=2122
	log=$(mktemp)
	trap 'rm -f "$log"' EXIT HUP INT TERM
	"$MUSL" "$SERVER" -E -A -j -k 30 -c 1 -C 1 \
		-S "127.0.0.1,$test_port" -p "$PASSIVE" -l puredb:"$PDB" \
		>"$log" 2>&1 &
	pid=$!
	sleep 2
	if ! kill -0 "$pid" 2>/dev/null; then
		echo "pure-ftpd: the packaged daemon rejected its configuration:" >&2
		cat "$log" >&2 || true
		exit 3
	fi
	kill "$pid" 2>/dev/null || true
	wait "$pid" 2>/dev/null || true
	exit 0
	;;
esac

ensure_db
mkdir -p "$HOME_ROOT" 2>/dev/null || true

# -E   no anonymous login
# -A   chroot every session into its home
# -j   create a missing home directory on first login
# -k   idle timeout, seconds
# -c / -C   total and per-IP connection limits
# -S   the listener; -p the passive port range the panel must open too
# shellcheck disable=SC2086
exec "$MUSL" "$SERVER" \
	-E -A -j \
	-k 90 -c 50 -C 10 \
	-S "0.0.0.0,$PORT" \
	-p "$PASSIVE" \
	-l puredb:"$PDB" \
	"$@"
WRAP
sed -i -e "s|MUSL_NAME|$MUSL|" -e "s|__VERSION__|$VERSION|" "$stage/sbin/pure-ftpd"
chmod 0755 "$stage/sbin/pure-ftpd"

cat >"$stage/manifest.json" <<JSON
{"id":"${APP_ID}","version":"${VERSION}","build":"${BUILD}","arch":"${ARCH}","runtime":"alpine-rootfs","accounts":"puredb"}
JSON

# Smoke test in the builder, as root — which is the account the unit runs as,
# and the only account that can pass authentication at all: pure-ftpd calls
# setgroups() after a successful password check (ftpd.c, doinitsupgroups), and
# a non-root process gets EPERM there and answers 421 to every login. That is
# also why the manifest names root instead of pretending otherwise.
chmod -R a+rX "$stage"
if [ "${SKIP_SMOKE:-0}" = "1" ]; then
	echo ">> smoke test skipped (SKIP_SMOKE=1)"
else
smoke="$work/smoke"
mkdir -p "$smoke/data" "$smoke/www/site"
chmod 0755 "$smoke"
echo "smoke" >"$smoke/www/site/index.html"
port=2121
log="$work/server.log"

# A virtual account, exactly the way the panel will create one. `nobody` is the
# non-root uid FTP sessions are given; root is refused by pure-pw itself.
site_uid=$(id -u nobody)
site_gid=$(id -g nobody)
chown -R "$site_uid:$site_gid" "$smoke/www/site"
# The account database and both files are created by the wrapper itself, so the
# test starts from the same state a fresh install does.
SAOPANEL_FTP_DATA="$smoke/data" "$stage/sbin/pure-ftpd" --test-config
"$stage/rootfs/lib/$MUSL" "$PUREPW" useradd smoke -f "$smoke/data/pureftpd.passwd" \
	-u "$site_uid" -g "$site_gid" -d "$smoke/www/site" <<PASS
smoke-pass
smoke-pass
PASS
"$stage/rootfs/lib/$MUSL" "$PUREPW" mkdb "$smoke/data/pureftpd.pdb" -f "$smoke/data/pureftpd.passwd"

# wait_for_banner waits for the 220 greeting, a dead server, or 30s. A greeting
# means the daemon loaded, built its database and is listening.
wait_for_banner() {
	i=0
	while ! (printf 'QUIT\r\n' | nc -w 1 127.0.0.1 "$port" 2>/dev/null | grep -q '^220'); do
		i=$((i + 1))
		if ! kill -0 "$server" 2>/dev/null; then
			echo "build.sh: pure-ftpd exited during startup:" >&2
			cat "$log" >&2 || true
			exit 3
		fi
		if [ "$i" -ge 30 ]; then
			echo "build.sh: pure-ftpd did not greet on 127.0.0.1:${port} in 30s" >&2
			cat "$log" >&2 || true
			exit 3
		fi
		sleep 1
	done
}

SAOPANEL_FTP_DATA="$smoke/data" SAOPANEL_FTP_HOME="$smoke/www" \
	SAOPANEL_FTP_PORT="$port" SAOPANEL_FTP_PASSIVE="30000:30009" \
	"$stage/sbin/pure-ftpd" >"$log" 2>&1 &
server=$!
wait_for_banner

# The account has to be able to log in and to see its own home and nothing
# above it: -A is the chroot, and a login that lands outside it is the failure
# this test exists for.
session=$(printf 'USER smoke\r\nPASS smoke-pass\r\nPWD\r\nCWD /\r\nQUIT\r\n' |
	nc -w 2 127.0.0.1 "$port" 2>/dev/null | tr -d '\r')
case "$session" in
*"230"*) ;;
*)
	echo "build.sh: the packaged daemon refused a valid login:" >&2
	printf '%s\n' "$session" >&2
	cat "$log" >&2 || true
	exit 3
	;;
esac
case "$session" in
*"257 \"/\""* | *'257 "/"'*) ;;
*)
	echo "build.sh: the session is not chrooted into its home:" >&2
	printf '%s\n' "$session" >&2
	exit 3
	;;
esac

# -E is what keeps an anonymous login out. Asking for one must be refused by the
# server, not accepted because a flag went missing.
anon=$(printf 'USER anonymous\r\nPASS guest@\r\nQUIT\r\n' |
	nc -w 2 127.0.0.1 "$port" 2>/dev/null | tr -d '\r')
case "$anon" in
*"230"*)
	echo "build.sh: pure-ftpd accepted an anonymous login" >&2
	printf '%s\n' "$anon" >&2
	exit 3
	;;
esac

kill "$server" 2>/dev/null || true
wait "$server" 2>/dev/null || true
fi

name="${APP_ID}-${VERSION}-${BUILD}-linux-${ARCH}.tar.gz"
mkdir -p /w/dist
tar -C "$stage" -czf "/w/dist/$name" sbin rootfs manifest.json
printf '%s\n' "$VERSION" >"/w/dist/${APP_ID}-version-${ARCH}.txt"
(cd /w/dist && { grep -v "  ${name}\$" SHA256SUMS 2>/dev/null || true; sha256sum "$name"; } >SHA256SUMS.new && mv SHA256SUMS.new SHA256SUMS)
echo ">> artefact: /w/dist/$name"
ls -lh "/w/dist/$name"
