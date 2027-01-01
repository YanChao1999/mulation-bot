#!/bin/sh
# Download a mulation GitHub Release asset and verify a checksum.
#
#   sh scripts/fetch-release-asset.sh v0.0.6 install.sh /tmp/install.sh
#
# Verification order:
#   1. ${asset}.sha256 on the same release, when present
#   2. Pinned digests for v0.0.6 (that tag predates install.sh.sha256)
#   3. Fail closed
set -eu

VERSION=${1:?usage: fetch-release-asset.sh <version> <asset> <dest>}
ASSET=${2:?usage: fetch-release-asset.sh <version> <asset> <dest>}
DEST=${3:?usage: fetch-release-asset.sh <version> <asset> <dest>}
REPO=${MULATION_REPO:-YanChao1999/mulation-bot}

fail() {
    echo "mulation fetch: $*" >&2
    exit 1
}

case "$VERSION" in
*[!A-Za-z0-9._-]*) fail "invalid version: $VERSION" ;;
esac
case "$ASSET" in
*[!A-Za-z0-9._-]*) fail "invalid asset: $ASSET" ;;
esac
case "$REPO" in
*[!A-Za-z0-9._/-]*) fail "invalid repo: $REPO" ;;
esac

need() {
    command -v "$1" >/dev/null 2>&1 || fail "missing required command: $1"
}
need curl
need sha256sum
need mktemp

base="https://github.com/${REPO}/releases/download/${VERSION}"
mkdir -p "$(dirname "$DEST")"
curl -fsSL "$base/$ASSET" -o "$DEST"

sumdir=$(mktemp -d)
trap 'rm -rf "$sumdir"' EXIT
sumfile="$sumdir/${ASSET}.sha256"

pinned=
if [ "$VERSION" = "v0.0.6" ]; then
    case "$ASSET" in
    install.sh)
        pinned=ee828303de310bb92814ffa69791abdefc807be7cda9caaaacc30e26488e7b13
        ;;
    pr-comment-survivors.sh)
        pinned=f59e2b65250933d2ad9946edbf987de7cb6429de0ab7e5262ae93a4c3dcf039d
        ;;
    esac
fi

if curl -fsSL "$base/${ASSET}.sha256" -o "$sumfile" 2>/dev/null; then
    # Accept either "hash  filename" or a bare hash.
    hash=$(awk '{print $1; exit}' "$sumfile")
    case "$hash" in
    [0-9a-fA-F][0-9a-fA-F]*) ;;
    *) fail "malformed checksum for ${ASSET}" ;;
    esac
    got=$(sha256sum "$DEST" | awk '{print $1}')
    [ "$got" = "$hash" ] || fail "checksum mismatch for ${ASSET}"
elif [ -n "$pinned" ]; then
    got=$(sha256sum "$DEST" | awk '{print $1}')
    [ "$got" = "$pinned" ] || fail "pinned checksum mismatch for ${VERSION} ${ASSET}"
else
    fail "missing checksum ${ASSET}.sha256 on ${VERSION}"
fi
