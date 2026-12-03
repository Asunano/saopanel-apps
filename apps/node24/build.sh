#!/bin/sh
# Build a Node.js runtime app package from a digest-pinned Alpine 3.24 rootfs.
#
# Node is a runtime, not a daemon: a site's process is the panel's to start, and
# this package exists to make sure that process is the same interpreter on every
# host. The shape is the same as the PHP series — bundled musl loader, bundled
# libraries, a wrapper that gives them to the interpreter — because the host's
# libc is not ours to depend on.
#
# npm comes from Alpine's separate `npm` package: the `nodejs` package contains
# only /usr/bin/node. The wrapper calls npm's JS entry point through the bundled
# interpreter instead of exec'ing /usr/bin/npm, because npm's shebang is
# `#!/usr/bin/env node` and the host has no node on PATH.
set -eu

APP_ID=node24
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
		-v "$PWD:/w" -w /w "$ALPINE_IMAGE" /bin/sh ./apps/node24/build.sh
fi

case "$ARCH" in
amd64) MUSL=ld-musl-x86_64.so.1 ;;
arm64) MUSL=ld-musl-aarch64.so.1 ;;
*)
	echo "build.sh: unsupported architecture $ARCH" >&2
	exit 2
	;;
esac

echo ">> Alpine $(cat /etc/alpine-release), Node.js, ${ARCH}"
# The npm package lives in community; the base image has that repository enabled.
apk add --no-cache nodejs npm >/dev/null

NODE=$(command -v node || echo /usr/bin/node)
[ -x "$NODE" ] || {
	echo "build.sh: node is missing from the nodejs package" >&2
	exit 3
}
VERSION=$("$NODE" --version | sed 's/^v//')
case "$VERSION" in
[0-9]*.[0-9]*) ;;
*)
	echo "build.sh: cannot read the Node version (got '$VERSION')" >&2
	exit 3
	;;
esac
echo ">> Node.js ${VERSION}"

NPM_CLI=/usr/lib/node_modules/npm/bin/npm-cli.js
[ -f "$NPM_CLI" ] || {
	echo "build.sh: $NPM_CLI is missing from the npm package" >&2
	exit 3
}
NPM_VERSION=$("$NODE" "$NPM_CLI" --version)
echo ">> npm ${NPM_VERSION}"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
chmod 0755 "$work"
stage="$work/stage"
mkdir -p "$stage/rootfs/lib" "$stage/rootfs/usr/lib" \
	"$stage/rootfs/usr/bin" "$stage/rootfs/usr/lib/node_modules" "$stage/sbin"

# The runtime payload. No package manager and no shell are shipped; the wrappers
# use the host's /bin/sh. Node is linked against musl, ICU, OpenSSL and a dozen
# other libraries, so the whole of /usr/lib travels with it.
cp -aL /lib/. "$stage/rootfs/lib/"
cp -aL /usr/lib/. "$stage/rootfs/usr/lib/"
cp -L "$NODE" "$stage/rootfs/usr/bin/node"
cp -aL /usr/lib/node_modules/npm "$stage/rootfs/usr/lib/node_modules/npm"

cat >"$stage/sbin/node" <<'WRAP'
#!/bin/sh
# Run the bundled Node.js.
#
# The loader, the libraries and ICU data all come from the package: a host with
# glibc, or with a different ICU major version, must not change what runs.
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
export LD_LIBRARY_PATH="$ROOT/rootfs/lib:$ROOT/rootfs/usr/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"

case "${1:-}" in
--version | -v)
	"$ROOT/rootfs/usr/bin/node" --version
	exit 0
	;;
--test-config)
	# What ExecStartPre (or the installer) runs: the interpreter loads and the
	# npm tree it will share is where the wrappers say it is.
	"$ROOT/rootfs/usr/bin/node" --version >/dev/null
	[ -f "$ROOT/rootfs/usr/lib/node_modules/npm/bin/npm-cli.js" ] || {
		echo "node: the bundled npm tree is missing" >&2
		exit 3
	}
	exit 0
	;;
esac

exec "$ROOT/rootfs/usr/bin/node" "$@"
WRAP
chmod 0755 "$stage/sbin/node"

# npm and npx are JavaScript entry points, not binaries: run them through the
# bundled interpreter so `#!/usr/bin/env node` never has to find a host node.
cat >"$stage/sbin/npm" <<'WRAP'
#!/bin/sh
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
export LD_LIBRARY_PATH="$ROOT/rootfs/lib:$ROOT/rootfs/usr/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
exec "$ROOT/rootfs/usr/bin/node" "$ROOT/rootfs/usr/lib/node_modules/npm/bin/npm-cli.js" "$@"
WRAP
chmod 0755 "$stage/sbin/npm"

cat >"$stage/sbin/npx" <<'WRAP'
#!/bin/sh
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
export LD_LIBRARY_PATH="$ROOT/rootfs/lib:$ROOT/rootfs/usr/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
exec "$ROOT/rootfs/usr/bin/node" "$ROOT/rootfs/usr/lib/node_modules/npm/bin/npx-cli.js" "$@"
WRAP
chmod 0755 "$stage/sbin/npx"

cat >"$stage/manifest.json" <<JSON
{"id":"${APP_ID}","version":"${VERSION}","build":"${BUILD}","arch":"${ARCH}","runtime":"alpine-rootfs","npm":"${NPM_VERSION}"}
JSON

# The payload has to run as the account the panel will use: the interpreter
# loads, npm answers, and a script that imports a core module executes.
chmod -R a+rX "$stage"
addgroup -S www-node 2>/dev/null || true
adduser -S -D -H -G www-node www-node 2>/dev/null || true

if [ "${SKIP_SMOKE:-0}" = "1" ]; then
	echo ">> smoke test skipped (SKIP_SMOKE=1)"
else
smoke="$work/smoke"
mkdir -p "$smoke"
chmod 0755 "$smoke"

su www-node -s /bin/sh -c "'$stage/sbin/node' --test-config" || {
	echo "build.sh: the packaged node failed its own --test-config" >&2
	exit 3
}

got=$(su www-node -s /bin/sh -c "'$stage/sbin/node' -e 'process.stdout.write(process.version)'")
[ "$got" = "v${VERSION}" ] || {
	echo "build.sh: node reports '$got', wanted v${VERSION}" >&2
	exit 3
}

got=$(su www-node -s /bin/sh -c "HOME='$smoke' '$stage/sbin/npm' --version")
case "$got" in
[0-9]*.[0-9]*) ;;
*)
	echo "build.sh: npm did not report a version (got '$got')" >&2
	exit 3
	;;
esac

# A module graph, not just `-e`: this is what a site actually does.
cat >"$smoke/app.mjs" <<'JS'
import { createHash } from "node:crypto";
import { readFileSync } from "node:fs";
const h = createHash("sha256").update(readFileSync(process.argv[2])).digest("hex");
process.stdout.write(h.slice(0, 8));
JS
printf 'saopanel\n' >"$smoke/input.txt"
got=$(su www-node -s /bin/sh -c "'$stage/sbin/node' '$smoke/app.mjs' '$smoke/input.txt'")
[ "${#got}" -eq 8 ] || {
	echo "build.sh: the packaged node could not run an ES module (got '$got')" >&2
	exit 3
}
fi

name="${APP_ID}-${VERSION}-${BUILD}-linux-${ARCH}.tar.gz"
mkdir -p /w/dist
tar -C "$stage" -czf "/w/dist/$name" sbin rootfs manifest.json
printf '%s\n' "$VERSION" >"/w/dist/${APP_ID}-version-${ARCH}.txt"
(cd /w/dist && { grep -v "  ${name}\$" SHA256SUMS 2>/dev/null || true; sha256sum "$name"; } >SHA256SUMS.new && mv SHA256SUMS.new SHA256SUMS)
echo ">> artefact: /w/dist/$name"
ls -lh "/w/dist/$name"
