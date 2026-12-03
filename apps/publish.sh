#!/usr/bin/env bash
#
# apps/publish.sh — everything after the build that a machine without
# credentials cannot do for you.
#
#   REMOTE_URL=git@github.com:<org>/saopanel-apps.git apps/publish.sh
#   APP=redis TAG=redis-v7.2.5-sao-r2 apps/publish.sh
#
# It refuses to push a tree with uncommitted changes (the tag would not describe
# what is on disk), refuses to push a tag it cannot find, and then pushes the
# branch and the tag. The tag push is what triggers .github/workflows/build-<app>.yml:
# two architectures, then `apps/<app>/release.sh --from-existing` to render the
# manifest from the tarballs that were just built.
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT"

REMOTE_URL=${REMOTE_URL:-}
# The branch .github/workflows/contracts.yml watches. The two have to agree:
# a push to any other branch skips the package contract checks entirely, and
# scripts/check-package-contracts.sh fails the build when they drift apart.
BRANCH=${BRANCH:-master}
APP=${APP:-nginx}
TAG=${TAG:-}

[ -n "$REMOTE_URL" ] || {
	echo "publish.sh: set REMOTE_URL to the apps repository, e.g." >&2
	echo "  REMOTE_URL=git@github.com:myorg/saopanel-apps.git apps/publish.sh" >&2
	exit 2
}

# No invented tag: when TAG is empty the tag being published is the one that was
# last created for this app. A default like "nginx-v<version>-sao-r1" was wrong
# for every rebuild (r1 has not been the current build number since r2), and a
# tag that does not describe what ships is exactly what this script refuses.
if [ -z "$TAG" ]; then
	TAG=$(git describe --tags --abbrev=0 --match "${APP}-v*" 2>/dev/null || true)
	[ -n "$TAG" ] || {
		echo "publish.sh: no ${APP}-v* tag found; create one with git tag -a, or pass TAG=" >&2
		exit 2
	}
	echo ">> using the latest ${APP} tag: ${TAG}"
fi
case "$TAG" in
"${APP}-v"*) ;;
*)
	echo "publish.sh: tag ${TAG} is not a ${APP}-v* tag" >&2
	exit 2
	;;
esac

[ -z "$(git status --porcelain)" ] || {
	echo "publish.sh: working tree is dirty; commit first so the tag describes what ships" >&2
	git status --short >&2
	exit 3
}
git rev-parse -q --verify "refs/tags/${TAG}" >/dev/null || {
	echo "publish.sh: tag ${TAG} does not exist (git tag -a ${TAG} -m ...)" >&2
	exit 3
}

git remote get-url origin >/dev/null 2>&1 || git remote add origin "$REMOTE_URL"

echo ">> pushing ${BRANCH} and ${TAG} to ${REMOTE_URL}"
git push -u origin "HEAD:${BRANCH}"
git push origin "refs/tags/${TAG}"

echo
echo ">> workflows:"
echo "   $(dirname "$REMOTE_URL" | sed 's|git@github.com:|https://github.com/|;s|\.git$||')/actions"
