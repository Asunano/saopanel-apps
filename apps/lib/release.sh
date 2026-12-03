#!/usr/bin/env bash
# apps/lib/release.sh — the body that every apps/<app>/release.sh shares.
#
# Sourced, never executed. A package's own release.sh sets the handful of things
# that actually differ between publishers (its id, its build number, which
# variable its build.sh reads the version from) and calls `release_app <id>`.
# Before this file existed there were six copies of the body, which meant a rule
# about checksums or placeholders had to be changed in six places to stay true.
#
# What one release does, for every app:
#   1. builds the bytes, or proves the ones on disk are the ones being named;
#   2. reads the version out of the tarballs' own dist/<app>-version-<arch>.txt,
#      so a manifest cannot name a version the bytes are not;
#   3. measures each tarball with sha256sum and wc -c — nothing is typed;
#   4. derives every URL from the tag the files are published under;
#   5. refuses a manifest with a leftover placeholder, a missing architecture,
#      or a checksum that does not cover what is on disk.
#
# Inputs (environment):
#   APP_ORG     required. GitHub organisation/user that owns the apps repo: the
#               manifest's URLs have to name somewhere the files really are.
#   APP_REPO    default saopanel-apps.
#   BUILD       set by the caller; must match that app's build.sh.
#   APP_VERSION optional. When empty it is read from the version files, and the
#               architectures have to agree.
#   ARCHES      default "amd64 arm64".
#   DL_BASE     optional CDN base. When set, a mirror is emitted for it; when
#               empty, no mirror is invented.
#   URL_BASE    replaces the GitHub release URL entirely: it exists for the
#               install drill, where the tarballs are served by a local HTTP
#               server and no release exists yet. A manifest rendered this way
#               has no mirrors, because it is one machine talking to itself.
#   DIST        default dist.
#
# Per-app knobs (all optional, set by the caller):
#   APP_BUILD_VERSION_ENV   name of the variable that app's build.sh reads the
#                           version from (nginx: NGINX_VERSION, phpmyadmin:
#                           VERSION). Passed only when APP_VERSION is set: a
#                           derived version must not be forced onto a build that
#                           is about to report its own.
#   APP_BUILD_DIST_DIR_ENV  name of the variable that app's build.sh reads its
#                           output directory from (phpmyadmin only; every other
#                           build writes to /w/dist inside the container).
#   APP_EXTRA_ARCH_FILES    files that must exist per architecture besides the
#                           tarball, @arch@ substituted (nginx: its -V output).
#   APP_TARBALL_MUST_CONTAIN paths that must appear in the tarball listing
#                           (phpmyadmin: payload/index.php).
#   APP_VERSION_PATTERN     case pattern the version must match, and
#   APP_VERSION_EXPECT      what to say when it does not (php-fpm: 8.3.*).

release_app() {
	APP=$1
	shift

	APP_REPO=${APP_REPO:-saopanel-apps}
	ARCHES=${ARCHES:-"amd64 arm64"}
	DL_BASE=${DL_BASE:-}
	URL_BASE=${URL_BASE:-}
	DIST=${DIST:-dist}
	APP_VERSION=${APP_VERSION:-}
	from_existing=0
	allow_partial=0

	for arg in "$@"; do
		case "$arg" in
		--from-existing) from_existing=1 ;;
		--allow-partial) allow_partial=1 ;;
		*)
			echo "release.sh: unknown argument $arg" >&2
			exit 2
			;;
		esac
	done

	[ -n "${BUILD:-}" ] || {
		echo "release.sh: ${APP}/release.sh has to set BUILD" >&2
		exit 2
	}
	[ -n "${APP_ORG:-}" ] || {
		echo "release.sh: APP_ORG is required (the GitHub org that owns ${APP_REPO})" >&2
		exit 2
	}
	for arch in $ARCHES; do
		case "$arch" in
		amd64 | arm64) ;;
		*)
			echo "release.sh: unknown architecture $arch" >&2
			exit 2
			;;
		esac
	done

	# A release is both architectures: a manifest that silently covers one of
	# them is a machine that fails at install time, months after the tag was cut.
	if [ "$allow_partial" -eq 0 ]; then
		for arch in amd64 arm64; do
			case " $ARCHES " in
			*" $arch "*) ;;
			*)
				echo "release.sh: ARCHES=${ARCHES} is missing ${arch}; pass --allow-partial for a local drill" >&2
				exit 2
				;;
			esac
		done
	fi

	mkdir -p "$DIST"
	# An absolute copy for the child build: it has its own working directory
	# rules, and "$ROOT/$DIST" with an absolute DIST silently produced
	# $ROOT/tmp/... instead of /tmp/... — a second copy of the release inside
	# the checkout, which the manifest then could not find.
	case "$DIST" in
	/*) DIST_ABS=$DIST ;;
	*) DIST_ABS="$RELEASE_ROOT/$DIST" ;;
	esac
	work=$(mktemp -d)
	trap 'rm -rf "$work"' EXIT

	if [ "$from_existing" -eq 0 ]; then
		for arch in $ARCHES; do
			echo ">> building ${arch}"
			build_arch "$arch"
		done
	fi

	resolve_version
	check_tarballs

	TAG="${APP}-v${APP_VERSION}-${BUILD}"
	out="$DIST/apps/${APP}.yaml"

	render_artefacts
	render_mirrors
	write_manifest
	refuse_incomplete
	write_sums
	report
}

# build_arch runs this app's build.sh for one architecture. BUILD is passed
# explicitly: the build script's default must not be able to disagree with the
# name the manifest is about to publish, and the caller's override is the only
# thing that decides which build number this release is.
build_arch() {
	arch=$1
	set -- TARGETARCH="$arch" BUILD="$BUILD"
	if [ -n "${APP_VERSION:-}" ] && [ -n "${APP_BUILD_VERSION_ENV:-}" ]; then
		set -- "$@" "${APP_BUILD_VERSION_ENV}=${APP_VERSION}"
	fi
	if [ -n "${APP_BUILD_DIST_DIR_ENV:-}" ]; then
		set -- "$@" "${APP_BUILD_DIST_DIR_ENV}=${DIST_ABS}"
	fi
	env "$@" sh "apps/${APP}/build.sh"
}

tarball_name() { printf '%s-%s-%s-linux-%s.tar.gz' "$APP" "$APP_VERSION" "$BUILD" "$1"; }
size_of() { wc -c <"$1" | tr -d ' '; }
sha_of() { sha256sum "$1" | cut -d' ' -f1; }

# The version comes from the bytes, not from this file: every build.sh writes
# dist/<app>-version-<arch>.txt as its last act, so a manifest can only name a
# version that the tarball next to it reports.
resolve_version() {
	if [ -z "$APP_VERSION" ]; then
		local first= v=
		for arch in $ARCHES; do
			f="$DIST/${APP}-version-${arch}.txt"
			[ -f "$f" ] || {
				echo "release.sh: ${f} is missing; run without --from-existing" >&2
				exit 3
			}
			v=$(tr -d '[:space:]' <"$f")
			[ -n "$v" ] || {
				echo "release.sh: ${f} is empty" >&2
				exit 3
			}
			if [ -n "$first" ] && [ "$first" != "$v" ]; then
				echo "release.sh: architecture version mismatch: ${first} vs ${v}" >&2
				exit 3
			fi
			first=$v
		done
		APP_VERSION=$first
	fi

	if [ -n "${APP_VERSION_PATTERN:-}" ]; then
		case "$APP_VERSION" in
		$APP_VERSION_PATTERN) ;;
		*)
			echo "release.sh: expected ${APP_VERSION_EXPECT:-a version}, got ${APP_VERSION}" >&2
			exit 3
			;;
		esac
	fi
}

check_tarballs() {
	for arch in $ARCHES; do
		f="$DIST/$(tarball_name "$arch")"
		[ -f "$f" ] || {
			echo "release.sh: ${f} is missing; run without --from-existing" >&2
			exit 3
		}
		tar tzf "$f" >"$work/list-${arch}" || {
			echo "release.sh: ${f} is not a readable tarball" >&2
			exit 3
		}
		for must in ${APP_TARBALL_MUST_CONTAIN:-}; do
			grep -qx -- "$must" "$work/list-${arch}" || {
				echo "release.sh: ${f} has no ${must}" >&2
				exit 3
			}
		done
		for name in ${APP_EXTRA_ARCH_FILES:-}; do
			name=${name//@arch@/$arch}
			[ -f "$DIST/$name" ] || {
				echo "release.sh: ${DIST}/${name} is missing" >&2
				exit 3
			}
		done
	done
}

render_artefacts() {
	: >"$work/artefacts.yaml"
	for arch in $ARCHES; do
		f="$DIST/$(tarball_name "$arch")"
		if [ -n "$URL_BASE" ]; then
			url="${URL_BASE%/}/$(tarball_name "$arch")"
		else
			url="https://github.com/${APP_ORG}/${APP_REPO}/releases/download/${TAG}/$(tarball_name "$arch")"
		fi
		{
			echo "    - arch: ${arch}"
			echo "      url: ${url}"
			echo "      sha256: \"$(sha_of "$f")\""
			echo "      size: $(size_of "$f")"
		} >>"$work/artefacts.yaml"
	done
}

# Mirrors are release directories. The gh-proxy one exists because GitHub
# releases are unreachable from mainland networks; a CDN is only listed when the
# operator actually has one. A locally served drill has no mirrors at all.
render_mirrors() {
	: >"$work/mirrors.yaml"
	if [ -z "$URL_BASE" ]; then
		echo "    - https://gh-proxy.com/https://github.com/${APP_ORG}/${APP_REPO}/releases/download/${TAG}/" >>"$work/mirrors.yaml"
		if [ -n "$DL_BASE" ]; then
			echo "    - ${DL_BASE%/}/apps/${APP}/${APP_VERSION}-${BUILD}/" >>"$work/mirrors.yaml"
		fi
	fi
}

write_manifest() {
	mkdir -p "$DIST/apps"
	# The template's own commentary explains why the file looks the way it does,
	# and belongs in the template, not in the artefact a panel reads. Everything
	# before `id:` is dropped and a two-line provenance header is put in its
	# place, so whoever finds this file on a server knows it is generated.
	sed -n '/^id:/,$p' "apps/${APP}/manifest.yaml.tmpl" >"$work/body.yaml"
	{
		echo "# Generated by apps/${APP}/release.sh from apps/${APP}/manifest.yaml.tmpl."
		echo "# Do not edit: the next release replaces this file."
		sed -e "s|<version>|${APP_VERSION}|g" \
			-e "s|<build>|${BUILD}|g" \
			-e "s|<org>|${APP_ORG}|g" \
			-e "/^<artefacts>\$/r $work/artefacts.yaml" -e "/^<artefacts>\$/d" \
			-e "/^<mirrors>\$/r $work/mirrors.yaml" -e "/^<mirrors>\$/d" \
			"$work/body.yaml"
	} >"$out"
}

# A release with a placeholder, a missing architecture or no mirror entry for a
# locally served drill is not a finished release.
refuse_incomplete() {
	if [ ! -s "$work/mirrors.yaml" ]; then
		# A locally served drill has no mirrors at all; an empty list says so.
		sed -i 's/^  mirrors:$/  mirrors: []/' "$out"
	fi
	if grep -nE '<[a-z]+>' "$out"; then
		echo "release.sh: ${out} still contains a placeholder" >&2
		exit 4
	fi
	for arch in $ARCHES; do
		grep -q -- "-linux-${arch}.tar.gz" "$out" || {
			echo "release.sh: ${out} does not mention ${arch}" >&2
			exit 4
		}
	done
}

# Checksums over what is being published, verified before anyone downloads it.
write_sums() {
	(
		cd "$DIST" &&
			sha256sum "${APP}"-*-linux-*.tar.gz >SHA256SUMS &&
			sha256sum -c SHA256SUMS
	)
}

report() {
	echo
	echo ">> release ${TAG}"
	ls -lh "$DIST"/"${APP}"-*-linux-*.tar.gz "$out" |
		awk '{printf "   %-62s %s\n", $9, $5}'
	echo
	cat "$DIST/SHA256SUMS"
	echo
	echo ">> manifest"
	cat "$out"
}

# RELEASE_ROOT is the repository checkout, whatever directory release.sh was
# called from: this file lives in <root>/apps/lib.
RELEASE_ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
cd "$RELEASE_ROOT"
