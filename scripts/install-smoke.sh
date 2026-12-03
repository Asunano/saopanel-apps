#!/bin/sh
# scripts/install-smoke.sh - install a *built* package the way the panel does.
#
# Everything else in this repository checks bytes. A tarball can be byte-perfect
# and still fail at the one step nobody has run: the panel creates a prefix,
# unpacks the tarball into it, creates the runtime account, runs
# runtime.test_args through {prefix}/runtime.executable, writes a unit from
# runtime.args and starts it. This script performs exactly that inside a
# disposable ubuntu:24.04 container, so the first such install of a version is
# not also the first time those steps run together.
#
# Usage:
#   sh scripts/install-smoke.sh <app> <version> <build> [arch]
#   sh scripts/install-smoke.sh --all [--dry-run]
#   sh scripts/install-smoke.sh --dry-run <app> <version> <build> [arch]
#
#   --all       every dist/apps/*.yaml that has its tarball next to it
#   --dry-run   parse and print the plan; touches neither docker nor the tarball
#
# Environment:
#   DIST                    directory holding apps/<app>.yaml and the tarballs
#                           (default: ./dist when it exists, else <repo>/dist)
#   SMOKE_ARCH              architecture --all tests (default amd64)
#   SMOKE_DWELL             seconds a started service must stay up (default 3)
#   SMOKE_TEST_TIMEOUT      seconds runtime.test_args may take (default 180)
#   SMOKE_REQUIRE_ALL_PORTS 1 makes a declared port that never answers a failure
#                           instead of a printed note (see the port check below)
#
# The container is never privileged: the packages are unprivileged by design,
# and a test that needs privileges in the container would not be measuring the
# package. --privileged is deliberately absent.
#
# Two paths this script takes from the repository, because the panel uses them
# and a wrong guess here would test the wrong thing:
#   {prefix}              /opt/saopanel/apps/<app>/current (symlink, as shipped)
#   runtime_directory     relative to /run, so "saopanel/redis" is
#                         /run/saopanel/redis, not /run/saopanel/saopanel/redis
#
# What this does NOT emulate, stated rather than hidden:
#   - systemd. Start and stop are a background process and a SIGTERM, so a unit
#     that depends on systemd-only behaviour (a socket unit, WorkingDirectory=)
#     is not covered.
#   - the panel's account for a manifest without runtime.user (nginx,
#     OpenResty). Such a unit runs with CAP_NET_BIND_SERVICE, and a container
#     cannot hand that capability to a non-root process without privileged mode,
#     which this test refuses. Those packages run as root here.
#   - the installer's own port probe is HTTP; this waits for a TCP connect, so a
#     service that listens and answers 500 still passes. It is a liveness check,
#     not a functional one.
#
set -eu

SCRIPT_PATH=$(CDPATH= cd "$(dirname "$0")" && pwd)/$(basename "$0")
REPO_ROOT=$(CDPATH= cd "$(dirname "$0")/.." && pwd)

# ---------------------------------------------------------------------------
# Reporting
# ---------------------------------------------------------------------------

say() { printf '%s\n' "$*"; }
die() {
	printf 'install-smoke: %s\n' "$*" >&2
	exit 1
}
quote_arg() {
	# Printed, never executed: quote only what has to be quoted, so a plan stays
	# readable, and quote everything ambiguous rather than guess.
	case "$1" in
	'') printf "''" ;;
	*[!A-Za-z0-9_./:=@%+-]* | *\'*)
		printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"
		;;
	*) printf '%s' "$1" ;;
	esac
}

usage() {
	sed -n '2,/^set -eu$/p' "$SCRIPT_PATH" |
		sed -e 's/^# \{0,1\}//' -e '/^set -eu$/d'
}

# ---------------------------------------------------------------------------
# Manifest -> plan files
#
# pyyaml is available in CI, and it is the only YAML parser this repository can
# trust to agree with the panel's loader. It runs on the host only: the
# container gets plain files, so no YAML parser has to exist in ubuntu:24.04.
# ---------------------------------------------------------------------------

parse_manifest() { # <manifest> <plan dir>
	python3 - "$1" "$2" <<'PY'
import os
import sys

import yaml

manifest, plan = sys.argv[1], sys.argv[2]


def fail(message):
    sys.stderr.write("install-smoke: %s\n" % message)
    sys.exit(2)


try:
    with open(manifest, "r", encoding="utf-8") as fh:
        text = fh.read()
except OSError as exc:
    fail("cannot read %s: %s" % (manifest, exc))

try:
    doc = yaml.safe_load(text)
except yaml.YAMLError as exc:
    fail("%s is not valid YAML: %s" % (manifest, exc))

if not isinstance(doc, dict):
    fail("%s is not a manifest mapping" % manifest)

runtime = doc.get("runtime") or {}
if not isinstance(runtime, dict):
    fail("%s: runtime is not a mapping" % manifest)

services = doc.get("services") or []
if not isinstance(services, list):
    fail("%s: services is not a list" % manifest)

install = doc.get("install") or {}
if not isinstance(install, dict):
    install = {}


def scalar(value):
    if value is None:
        return ""
    if isinstance(value, bool):
        return "true" if value else "false"
    return str(value)


def put(name, value):
    with open(os.path.join(plan, name), "w", encoding="utf-8") as fh:
        fh.write(scalar(value) + "\n")


def put_list(name, values):
    with open(os.path.join(plan, name), "w", encoding="utf-8") as fh:
        for value in values:
            # One element per line, so the shell can read them back without
            # guessing at quoting. No argument in a manifest contains a newline.
            fh.write(scalar(value).replace("\n", " ") + "\n")


ports = []
units = []
for service in services:
    if not isinstance(service, dict):
        continue
    if service.get("unit"):
        units.append(service["unit"])
    for port in service.get("ports") or []:
        ports.append(port)

artefacts = []
for artefact in install.get("artefacts") or []:
    if not isinstance(artefact, dict):
        continue
    artefacts.append(
        "%s\t%s\t%s"
        % (
            scalar(artefact.get("arch")),
            os.path.basename(scalar(artefact.get("url"))),
            scalar(artefact.get("sha256")),
        )
    )

# A package that declares root is refused unless its manifest carries the
# documented justification. This mirrors scripts/check-package-contracts.sh,
# which accepts root for pure-ftpd only when the manifest mentions chroot: two
# definitions of "justified" would let one package pass one gate and fail the
# other for no useful reason.
comments = [line.strip() for line in text.splitlines() if line.lstrip().startswith("#")]
chroot_note = next((line for line in comments if "chroot" in line.lower()), "")

app = scalar(doc.get("id"))
version = scalar(doc.get("version"))
build = scalar(doc.get("build"))
for name, value in (("id", app), ("version", version), ("build", build)):
    if not value:
        fail("%s has no %s" % (manifest, name))

put("app", app)
put("version", version)
put("build", build)
put("kind", doc.get("kind"))
put("runtime_kind", runtime.get("kind"))
put("user", runtime.get("user"))
put("group", runtime.get("group"))
put("executable", runtime.get("executable"))
put("runtime_directory", runtime.get("runtime_directory"))
put("data_dir", "true" if runtime.get("data_dir") else "false")
put("log_dir", runtime.get("log_dir") or "/opt/saopanel/log/apps")
put_list("test_args", runtime.get("test_args") or [])
put_list("args", runtime.get("args") or [])
put_list("ports", ports)
put_list("units", units)
put("root_justified", "yes" if chroot_note else "no")
put("root_note", chroot_note)
with open(os.path.join(plan, "artefacts"), "w", encoding="utf-8") as fh:
    for line in artefacts:
        fh.write(line + "\n")
PY
}

plan_get() { # <plan dir> <name>
	if [ -f "$1/$2" ]; then
		tr -d '\n' <"$1/$2"
	else
		printf ''
	fi
}

plan_list() { # <plan dir> <name> - one element per line, nothing when empty
	[ -s "$1/$2" ] || return 0
	while IFS= read -r plan_item; do
		printf '%s\n' "$plan_item"
	done <"$1/$2"
}

plan_join() { # <plan dir> <name> - the list on one line, for printing
	plan_list "$1" "$2" | tr '\n' ' ' | sed 's/ $//'
}

# ---------------------------------------------------------------------------
# Host-side checks and resolution
# ---------------------------------------------------------------------------

check_root_exception() { # <plan dir>; 1 means "declares root without a reason"
	smoke_user=$(plan_get "$1" user)
	[ "$smoke_user" = "root" ] || return 0
	if [ "$(plan_get "$1" root_justified)" = "yes" ]; then
		say "    root: allowed, the manifest documents it: $(plan_get "$1" root_note)"
		return 0
	fi
	return 1
}

resolve_tarball() { # <plan dir> <arch>; writes tarball/sha256, prints a reason on failure
	smoke_arch=$2
	smoke_file=''
	smoke_sha=''
	if [ -s "$1/artefacts" ]; then
		while IFS= read -r smoke_row; do
			[ "$(printf '%s' "$smoke_row" | cut -f1)" = "$smoke_arch" ] || continue
			smoke_file=$(printf '%s' "$smoke_row" | cut -f2)
			smoke_sha=$(printf '%s' "$smoke_row" | cut -f3)
			break
		done <"$1/artefacts"
	fi
	if [ -z "$smoke_file" ]; then
		printf 'the manifest lists no artefact for %s\n' "$smoke_arch"
		return 1
	fi
	if [ ! -f "$DIST_ABS/$smoke_file" ]; then
		printf '%s is not in %s\n' "$smoke_file" "$DIST_ABS"
		return 1
	fi
	printf '%s\n' "$smoke_file" >"$1/tarball"
	printf '%s\n' "$smoke_sha" >"$1/sha256"
	return 0
}

verify_checksum() { # <plan dir>; the manifest has to describe these bytes
	smoke_file=$(plan_get "$1" tarball)
	smoke_sha=$(plan_get "$1" sha256)
	[ -n "$smoke_sha" ] || {
		printf 'the manifest gives no sha256 for %s\n' "$smoke_file"
		return 1
	}
	command -v sha256sum >/dev/null 2>&1 || {
		printf 'sha256sum is not installed; cannot verify %s\n' "$smoke_file"
		return 1
	}
	smoke_actual=$(sha256sum "$DIST_ABS/$smoke_file" | cut -d' ' -f1)
	if [ "$smoke_actual" != "$smoke_sha" ]; then
		# The detail goes to stderr so the table keeps a one-line reason: a
		# 64-character hash in a NOTE column wraps and hides every other row.
		printf '  %s\n  is   %s\n  want %s\n' "$smoke_file" "$smoke_actual" "$smoke_sha" >&2
		printf '%s does not match the manifest sha256\n' "$smoke_file"
		return 1
	fi
	return 0
}

# The one definition of how the container is started. Written to a file and read
# back one argument per line, so the dry run can print exactly what a real run
# would execute without a second, drifting copy of the command.
write_docker_argv() { # <plan dir>
	{
		printf '%s\n' docker run --rm --init
		printf '%s\n' --platform "linux/$arch"
		printf '%s\n' --volume "$DIST_ABS:/dist:ro"
		printf '%s\n' --volume "$SCRIPT_PATH:/smoke.sh:ro"
		printf '%s\n' --volume "$1:/plan:ro"
		printf '%s\n' --env "SMOKE_DWELL=${SMOKE_DWELL:-3}"
		printf '%s\n' --env "SMOKE_REQUIRE_ALL_PORTS=${SMOKE_REQUIRE_ALL_PORTS:-0}"
		printf '%s\n' --env "SMOKE_TEST_TIMEOUT=${SMOKE_TEST_TIMEOUT:-180}"
		printf '%s\n' ubuntu:24.04 sh /smoke.sh --in-container
	} >"$work/docker.argv"
}

# ---------------------------------------------------------------------------
# The container side: this same file, mounted at /smoke.sh.
#
# Everything the panel does after the download happens here, in order, and the
# first step that fails stops the package with its own message. The plan
# directory is read-only; nothing is written outside /opt/saopanel,
# /run/saopanel and /tmp, which is the point of running it in a container.
# ---------------------------------------------------------------------------

in_container() {
	plan=/plan
	[ -d "$plan" ] || die "--in-container is internal: no plan directory at $plan"

	c_get() { plan_get "$plan" "$1"; }
	c_list() { plan_list "$plan" "$1"; }

	app=$(c_get app)
	version=$(c_get version)
	kind=$(c_get kind)
	user=$(c_get user)
	group=$(c_get group)
	executable=$(c_get executable)
	runtime_directory=$(c_get runtime_directory)
	data_dir=$(c_get data_dir)
	log_dir=$(c_get log_dir)
	tarball=$(c_get tarball)
	PREFIX=/opt/saopanel/apps/$app/current
	VERSION_DIR=/opt/saopanel/apps/$app/$version
	SERVICE_LOG=/tmp/saopanel-service.log

	step() { printf '  - %s\n' "$*"; }
	fail() {
		printf '  FAIL: %s\n' "$*" >&2
		exit 1
	}

	# A system account's home is /nonexistent, which several of these binaries
	# try to read; /tmp is writable by everyone and changes nothing the package
	# can observe.
	HOME=/tmp
	TMPDIR=/tmp
	export HOME TMPDIR

	# --- b. the layout the panel owns --------------------------------------
	step "layout /opt/saopanel, $VERSION_DIR and {prefix}"
	mkdir -p /opt/saopanel/apps /opt/saopanel/data /opt/saopanel/www \
		/opt/saopanel/state/site-conf /opt/saopanel/state/certs \
		/run/saopanel "$log_dir" "$VERSION_DIR"

	# The panel's own account is on every host before an app is installed: nginx
	# and OpenResty are compiled to name it (nginx --user=saopanel), and when
	# their config test runs as root nginx resolves that name. It is not a
	# package account, so the manifest does not declare it and the installer --
	# not this script -- creates it on a real host. Without it the first gate
	# fails on a working package.
	step "account: saopanel (the panel's own, created by its installer)"
	if ! getent group saopanel >/dev/null 2>&1; then
		groupadd --system saopanel
	fi
	if ! getent passwd saopanel >/dev/null 2>&1; then
		useradd --system --gid saopanel --home-dir /nonexistent \
			--no-create-home --shell /usr/sbin/nologin saopanel
	fi

	# --- b. the runtime account --------------------------------------------
	if [ -n "$user" ] && [ "$user" != "root" ]; then
		step "account: $user${group:+ (supplementary group $group)}"
		if [ -n "$group" ] && ! getent group "$group" >/dev/null 2>&1; then
			groupadd --system "$group"
		fi
		if ! getent passwd "$user" >/dev/null 2>&1; then
			if [ -n "$group" ] && [ "$group" != "$user" ]; then
				# The declared group is supplementary membership, the same
				# shape the build smoke tests use: the account keeps its own
				# primary group and joins the service group.
				getent group "$user" >/dev/null 2>&1 || groupadd --system "$user"
				useradd --system --gid "$user" --groups "$group" \
					--home-dir /nonexistent --no-create-home \
					--shell /usr/sbin/nologin "$user"
			else
				useradd --system --user-group --home-dir /nonexistent \
					--no-create-home --shell /usr/sbin/nologin "$user"
			fi
		fi
		if [ -n "$group" ] && [ "$group" != "$user" ]; then
			usermod --append --groups "$group" "$user"
		fi
	elif [ "$user" = "root" ]; then
		step "account: root, documented in the manifest; nothing created"
	else
		# The panel runs such a unit as its own account; see the header for why
		# this test cannot stand in for that account's capability.
		step "account: none declared (the panel uses its own account); running as root here"
	fi

	# Directories the package writes to belong to the account that writes them.
	if [ -n "$user" ] && [ "$user" != "root" ]; then
		chown "$user:${group:-$user}" "$log_dir"
		if [ "$data_dir" = "true" ]; then
			mkdir -p "/opt/saopanel/data/$app"
			chown "$user:${group:-$user}" "/opt/saopanel/data/$app"
			chmod 0700 "/opt/saopanel/data/$app"
		fi
	fi

	if [ -n "$runtime_directory" ]; then
		case "$runtime_directory" in
		saopanel/*) rundir="/run/$runtime_directory" ;;
		/*) rundir="$runtime_directory" ;;
		*) rundir="/run/saopanel/$runtime_directory" ;;
		esac
		step "runtime directory: $rundir"
		mkdir -p "$rundir"
		if [ -n "$user" ] && [ "$user" != "root" ]; then
			chown "$user:${group:-$user}" "$rundir"
			if [ -n "$group" ]; then
				# setgid: the socket the service creates inherits the group the
				# panel dials it with, even though the service creates it later.
				chmod 2770 "$rundir"
			else
				chmod 0755 "$rundir"
			fi
		fi
	fi

	# --- c. unpack, and the prefix the panel starts -------------------------
	step "unpack $tarball into $VERSION_DIR"
	tar -xzf "/dist/$tarball" -C "$VERSION_DIR" --no-same-owner ||
		fail "$tarball does not unpack"
	[ -f "$VERSION_DIR/manifest.json" ] ||
		fail "$tarball has no manifest.json; it is not a package"
	ln -sfn "$VERSION_DIR" "$PREFIX"

	# --- d. the declared config test ---------------------------------------
	run_as_account() {
		if [ -z "$user" ] || [ "$user" = "root" ]; then
			"$@"
		else
			uid=$(getent passwd "$user" | cut -d: -f3)
			gid=$(getent passwd "$user" | cut -d: -f4)
			setpriv --reuid "$uid" --regid "$gid" --init-groups -- "$@"
		fi
	}

	subst_prefix() {
		printf '%s' "$1" | sed "s|{prefix}|$PREFIX|g"
	}

	set --
	while IFS= read -r arg; do
		set -- "$@" "$(subst_prefix "$arg")"
	done <<EOF
$(c_list test_args)
EOF

	if [ -z "$executable" ]; then
		step "config test: skipped, no runtime.executable (kind: ${kind:-none})"
	else
		[ -x "$PREFIX/$executable" ] || fail "$PREFIX/$executable is not executable"
		step "config test: $PREFIX/$executable $*"
		if ! run_as_account timeout "${SMOKE_TEST_TIMEOUT:-180}" \
			"$PREFIX/$executable" "$@" >"$SERVICE_LOG" 2>&1; then
			cat "$SERVICE_LOG" >&2
			fail "runtime.test_args failed"
		fi
		cat "$SERVICE_LOG"
		: >"$SERVICE_LOG"
	fi

	# --- e./f. start, stay up, stop ----------------------------------------
	ports=''
	while IFS= read -r port; do
		ports="$ports $port"
	done <<EOF
$(c_list ports)
EOF
	ports=$(printf '%s' "$ports" | sed 's/^ *//')

	if [ -z "$ports" ]; then
		case "$kind" in
		files)
			step "start: skipped, kind: files - payload for another unit, nothing of its own to start"
			;;
		*)
			if [ -z "$(c_list units)" ]; then
				step "start: skipped, services is empty - the package declares no unit of its own"
			else
				step "start: skipped, services[].ports is empty - no declared port to wait for"
			fi
			;;
		esac
		say "PASS"
		return 0
	fi

	# A TCP connect, not an HTTP request: half of these packages answer their
	# own protocol. python3 where the image has it, bash's /dev/tcp otherwise -
	# ubuntu:24.04 does not guarantee python3, and nc is not in the image at all.
	probe_once() {
		if command -v python3 >/dev/null 2>&1; then
			python3 -c 'import socket, sys
try:
    socket.create_connection(("127.0.0.1", int(sys.argv[1])), 2.0).close()
except OSError:
    sys.exit(1)' "$1" 2>/dev/null
		elif command -v bash >/dev/null 2>&1; then
			timeout 2 bash -c 'exec 3<>"/dev/tcp/127.0.0.1/$1"' bash "$1" 2>/dev/null
		else
			printf 'install-smoke: neither python3 nor bash can probe a TCP port\n' >&2
			return 1
		fi
	}

	ports_up=''
	ports_down=''
	probe_all() { # fills ports_up/ports_down; 0 when every port answers
		ports_up=''
		ports_down=''
		for p in $ports; do
			if probe_once "$p"; then
				ports_up="$ports_up $p"
			else
				ports_down="$ports_down $p"
			fi
		done
		ports_up=$(printf '%s' "$ports_up" | sed 's/^ *//')
		ports_down=$(printf '%s' "$ports_down" | sed 's/^ *//')
		[ -z "$ports_down" ]
	}

	# runtime.args, not test_args: the unit is written from these.
	set --
	while IFS= read -r arg; do
		set -- "$@" "$(subst_prefix "$arg")"
	done <<EOF
$(c_list args)
EOF

	step "start: $PREFIX/$executable $* (ports:$ports)"
	if [ -z "$user" ] || [ "$user" = "root" ]; then
		"$PREFIX/$executable" "$@" >"$SERVICE_LOG" 2>&1 &
	else
		uid=$(getent passwd "$user" | cut -d: -f3)
		gid=$(getent passwd "$user" | cut -d: -f4)
		setpriv --reuid "$uid" --regid "$gid" --init-groups -- \
			"$PREFIX/$executable" "$@" >"$SERVICE_LOG" 2>&1 &
	fi
	service_pid=$!
	trap 'kill -TERM "$service_pid" 2>/dev/null || true' EXIT HUP INT TERM

	# A process that has been killed but not yet reaped still exists in /proc
	# with state Z, so kill -0 alone would report a crashed service as running;
	# that turns "exited at startup" into a 60s port timeout with no log.
	service_alive() {
		[ -d "/proc/$1" ] || return 1
		state=$(sed -n 's/^[^)]*) \(.\).*/\1/p' "/proc/$1/stat")
		[ "$state" != "Z" ]
	}

	# A declared port has to answer, but not every declared port is bound by a
	# fresh install: nginx and openresty ship `listen 80` and also advertise 443
	# for the TLS vhost a site adds later. The panel's own probe cannot fail such
	# a machine either, so a port that never answers is a printed note by
	# default and a failure under SMOKE_REQUIRE_ALL_PORTS=1. A package where no
	# declared port answers at all always fails.
	elapsed=0
	deadline=60
	grace=5
	up_since=''
	while :; do
		probe_all && break
		if [ -n "$ports_up" ]; then
			[ -n "$up_since" ] || up_since=$elapsed
			# Every listener a config opens is open within the first second of
			# startup; once one answers, give the rest a short grace rather
			# than the full 60s.
			[ $((elapsed - up_since)) -ge "$grace" ] && break
		fi
		[ "$elapsed" -ge "$deadline" ] && break
		if ! service_alive "$service_pid"; then
			cat "$SERVICE_LOG" >&2
			fail "$executable exited before any declared port answered"
		fi
		sleep 1
		elapsed=$((elapsed + 1))
	done

	if [ -z "$ports_up" ]; then
		cat "$SERVICE_LOG" >&2
		fail "no declared port answered within ${deadline}s (ports:$ports)"
	fi
	if [ -n "$ports_down" ]; then
		if [ "${SMOKE_REQUIRE_ALL_PORTS:-0}" = "1" ]; then
			cat "$SERVICE_LOG" >&2
			fail "declared port(s) never answered: $ports_down"
		fi
		step "ports: up:$ports_up not answered:$ports_down (declared, not bound by the shipped config)"
	else
		step "ports: up:$ports_up"
	fi

	dwell=${SMOKE_DWELL:-3}
	step "stay up: ${dwell}s"
	sleep "$dwell"
	if ! service_alive "$service_pid"; then
		cat "$SERVICE_LOG" >&2
		fail "$executable did not stay up for ${dwell}s"
	fi
	answered=$ports_up
	probe_all || true
	for p in $answered; do
		case " $ports_up " in
		*" $p "*) ;;
		*) fail "port $p stopped answering after ${dwell}s" ;;
		esac
	done

	step "stop: SIGTERM"
	kill -TERM "$service_pid" 2>/dev/null || true
	waited=0
	while service_alive "$service_pid"; do
		waited=$((waited + 1))
		if [ "$waited" -gt 10 ]; then
			kill -KILL "$service_pid" 2>/dev/null || true
			fail "$executable did not exit within 10s of SIGTERM"
		fi
		sleep 1
	done
	wait "$service_pid" 2>/dev/null || true
	trap - EXIT HUP INT TERM
	step "stopped"

	say "PASS"
	return 0
}

# ---------------------------------------------------------------------------
# Host driver
# ---------------------------------------------------------------------------

print_plan() { # <plan dir> <manifest>
	plan_app=$(plan_get "$1" app)
	# The plan prints what will really run: {prefix} is resolved here, because
	# an unresolved placeholder in a plan someone copies by hand is a trap.
	plan_prefix=/opt/saopanel/apps/$plan_app/current
	plan_as=$(plan_get "$1" user)
	[ -n "$plan_as" ] || plan_as=root
	printf '  manifest: %s\n' "$2"
	printf '  parsed:   kind=%s runtime.kind=%s user=%s group=%s\n' \
		"$(plan_get "$1" kind)" "$(plan_get "$1" runtime_kind)" \
		"$(plan_get "$1" user)" "$(plan_get "$1" group)"
	printf '            executable=%s\n' "$(plan_get "$1" executable)"
	printf '            test_args=[%s] args=[%s]\n' \
		"$(plan_join "$1" test_args | sed "s|{prefix}|$plan_prefix|g")" \
		"$(plan_join "$1" args | sed "s|{prefix}|$plan_prefix|g")"
	printf '            runtime_directory=%s data_dir=%s log_dir=%s\n' \
		"$(plan_get "$1" runtime_directory)" \
		"$(plan_get "$1" data_dir)" "$(plan_get "$1" log_dir)"
	printf '            services=[%s] ports=[%s]\n' \
		"$(plan_join "$1" units)" "$(plan_join "$1" ports)"
	printf '  tarball:  %s\n' "$(plan_get "$1" tarball)"
	printf '  inside:   mkdir -p /opt/saopanel/apps/%s/%s (plus log/data/run/state)\n' \
		"$plan_app" "$(plan_get "$1" version)"
	printf '  inside:   groupadd --system saopanel; useradd --system --gid saopanel saopanel (the panel account nginx names)\n'
	if [ -n "$(plan_get "$1" user)" ] && [ "$(plan_get "$1" user)" != "root" ]; then
		if [ -n "$(plan_get "$1" group)" ] && [ "$(plan_get "$1" group)" != "$(plan_get "$1" user)" ]; then
			printf '  inside:   groupadd --system %s; useradd --system --gid %s --groups %s %s\n' \
				"$(plan_get "$1" group)" "$(plan_get "$1" user)" \
				"$(plan_get "$1" group)" "$(plan_get "$1" user)"
		else
			printf '  inside:   useradd --system --user-group %s\n' "$(plan_get "$1" user)"
		fi
	fi
	printf '  inside:   tar -xzf /dist/%s -C /opt/saopanel/apps/%s/%s\n' \
		"$(plan_get "$1" tarball)" "$plan_app" "$(plan_get "$1" version)"
	printf '  inside:   ln -sfn <version dir> %s\n' "$plan_prefix"
	if [ -n "$(plan_get "$1" executable)" ]; then
		printf '  inside:   [as %s] %s/%s %s\n' "$plan_as" "$plan_prefix" \
			"$(plan_get "$1" executable)" \
			"$(plan_join "$1" test_args | sed "s|{prefix}|$plan_prefix|g")"
	else
		printf '  inside:   config test skipped: no runtime.executable\n'
	fi
	if [ -n "$(plan_join "$1" ports)" ]; then
		printf '  inside:   [as %s] start, wait up to 60s for tcp %s, stay up 3s, SIGTERM, exit in 10s\n' \
			"$plan_as" "$(plan_join "$1" ports)"
	else
		printf '  inside:   start skipped: no declared port (kind=%s services=[%s])\n' \
			"$(plan_get "$1" kind)" "$(plan_join "$1" units)"
	fi
	printf '  docker:   '
	while IFS= read -r docker_arg; do
		printf '%s ' "$(quote_arg "$docker_arg")"
	done <"$work/docker.argv"
	printf '\n'
}

record() { # <app> <version> <build> <arch> <result> <note>
	printf '%-12s %-12s %-8s %-6s %-5s %s\n' "$1" "$2" "$3" "$4" "$5" "$6" >>"$work/table"
}

smoke_one() { # <manifest> [expected app] [expected version] [expected build]
	smoke_manifest=$1
	smoke_expect_app=${2:-}
	smoke_expect_version=${3:-}
	smoke_expect_build=${4:-}
	plan_dir=$work/plan-$smoke_seq
	smoke_seq=$((smoke_seq + 1))
	mkdir -p "$plan_dir"
	printf '== %s\n' "$smoke_manifest"

	if ! parse_manifest "$smoke_manifest" "$plan_dir" 2>"$work/parse.err"; then
		cat "$work/parse.err" >&2
		record '?' '?' '?' "$arch" FAIL "cannot parse the manifest"
		n_fail=$((n_fail + 1))
		return 0
	fi

	app=$(plan_get "$plan_dir" app)
	version=$(plan_get "$plan_dir" version)
	build=$(plan_get "$plan_dir" build)

	# Testing a tarball against a manifest that names another release proves
	# nothing about either; a published pair has to describe itself.
	if [ -n "$smoke_expect_app" ] && [ "$smoke_expect_app" != "$app" ]; then
		record "$app" "$version" "$build" "$arch" FAIL "manifest id is $app, not $smoke_expect_app"
		n_fail=$((n_fail + 1))
		return 0
	fi
	if { [ -n "$smoke_expect_version" ] && [ "$smoke_expect_version" != "$version" ]; } ||
		{ [ -n "$smoke_expect_build" ] && [ "$smoke_expect_build" != "$build" ]; }; then
		record "$app" "$version" "$build" "$arch" FAIL \
			"manifest names ${version}/${build}, not ${smoke_expect_version}/${smoke_expect_build}"
		n_fail=$((n_fail + 1))
		return 0
	fi

	if ! reason=$(resolve_tarball "$plan_dir" "$arch"); then
		if [ "$all" = 1 ]; then
			say "    skip: $reason"
			record "$app" "$version" "$build" "$arch" SKIP "$reason"
			n_skip=$((n_skip + 1))
			return 0
		fi
		record "$app" "$version" "$build" "$arch" FAIL "$reason"
		n_fail=$((n_fail + 1))
		return 0
	fi

	if ! reason=$(verify_checksum "$plan_dir"); then
		record "$app" "$version" "$build" "$arch" FAIL "$reason"
		n_fail=$((n_fail + 1))
		return 0
	fi

	if ! check_root_exception "$plan_dir"; then
		say '    FAIL: runtime.user is root and the manifest gives no chroot justification'
		record "$app" "$version" "$build" "$arch" FAIL 'declares root without a justification'
		n_fail=$((n_fail + 1))
		return 0
	fi

	write_docker_argv "$plan_dir"

	if [ "$dry_run" = 1 ]; then
		print_plan "$plan_dir" "$smoke_manifest"
		record "$app" "$version" "$build" "$arch" PLAN 'dry run, nothing executed'
		n_plan=$((n_plan + 1))
		return 0
	fi

	set --
	while IFS= read -r docker_arg; do
		set -- "$@" "$docker_arg"
	done <"$work/docker.argv"
	if "$@"; then
		record "$app" "$version" "$build" "$arch" PASS ''
		n_pass=$((n_pass + 1))
	else
		record "$app" "$version" "$build" "$arch" FAIL 'container exited non-zero'
		n_fail=$((n_fail + 1))
	fi
}

main() {
	all=0
	dry_run=0
	arch=${SMOKE_ARCH:-amd64}
	app=''
	version=''
	build=''

	[ "$#" -gt 0 ] || {
		usage
		exit 2
	}

	while [ "$#" -gt 0 ]; do
		case "$1" in
		--all) all=1 ;;
		--dry-run) dry_run=1 ;;
		--in-container)
			shift
			in_container "$@"
			return 0
			;;
		-h | --help)
			usage
			return 0
			;;
		--)
			shift
			break
			;;
		-*)
			die "unknown option $1 (see --help)"
			;;
		*) break ;;
		esac
		shift
	done

	if [ "$all" = 1 ]; then
		[ "$#" -eq 0 ] || die '--all takes no package arguments'
	else
		[ "$#" -ge 3 ] || {
			usage
			exit 2
		}
		app=$1
		version=$2
		build=$3
		[ "$#" -lt 4 ] || arch=$4
		[ "$#" -le 4 ] || die 'too many arguments'
	fi

	case "$arch" in
	amd64 | arm64) ;;
	*) die "unsupported architecture $arch (amd64 or arm64)" ;;
	esac

	if [ -z "${DIST:-}" ]; then
		# A dist/ in the current directory is the built workspace; the
		# repository's own dist/ is what a local drill uses.
		if [ -d ./dist/apps ]; then
			DIST=./dist
		else
			DIST=$REPO_ROOT/dist
		fi
	fi
	[ -d "$DIST" ] || die "no dist directory at $DIST"
	DIST_ABS=$(CDPATH= cd "$DIST" && pwd)

	work=$(mktemp -d)
	trap 'rm -rf "$work"' EXIT
	: >"$work/table"
	n_pass=0
	n_fail=0
	n_skip=0
	n_plan=0
	smoke_seq=0

	if [ "$dry_run" = 0 ]; then
		command -v docker >/dev/null 2>&1 ||
			die 'docker is not installed; --dry-run works without it'
	fi

	if [ "$all" = 1 ]; then
		for manifest in "$DIST_ABS"/apps/*.yaml; do
			[ -f "$manifest" ] || die "no manifests under $DIST_ABS/apps"
			smoke_one "$manifest"
		done
	else
		manifest=$DIST_ABS/apps/$app.yaml
		[ -f "$manifest" ] || die "no manifest at $manifest"
		smoke_one "$manifest" "$app" "$version" "$build"
	fi

	if [ -s "$work/table" ]; then
		say ''
		printf '%-12s %-12s %-8s %-6s %-5s %s\n' APP VERSION BUILD ARCH RESULT NOTE
		cat "$work/table"
	fi
	say ''
	say "pass=$n_pass fail=$n_fail skip=$n_skip plan=$n_plan arch=$arch dist=$DIST_ABS"

	if [ "$n_pass" -eq 0 ] && [ "$n_fail" -eq 0 ] && [ "$n_plan" -eq 0 ] && [ "$n_skip" -eq 0 ]; then
		die 'nothing was tested: no manifest had a tarball next to it'
	fi
	if [ "$n_pass" -eq 0 ] && [ "$n_fail" -eq 0 ] && [ "$n_plan" -eq 0 ]; then
		die "nothing was tested: all $n_skip manifest(s) were skipped"
	fi
	if [ "$n_fail" -gt 0 ]; then
		exit 1
	fi
	return 0
}

main "$@"
