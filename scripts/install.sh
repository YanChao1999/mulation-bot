#!/bin/sh
# Install mulation-bot from a GitHub Release tarball into PREFIX (default: $HOME/.local).
#
#   tmp=$(mktemp)
#   curl -fsSL https://github.com/YanChao1999/mulation-bot/releases/download/v0.0.7/install.sh -o "$tmp"
#   curl -fsSL https://github.com/YanChao1999/mulation-bot/releases/download/v0.0.7/install.sh.sha256 -o "$tmp.sha256"
#   echo "$(cut -d' ' -f1 "$tmp.sha256")  $tmp" | sha256sum -c -
#   MULATION_VERSION=v0.0.7 sh "$tmp"
#
# Environment:
#   MULATION_VERSION  Release tag (default: API latest, else embedded pin), e.g. v0.0.7
#   PREFIX            Install root (default: $HOME/.local)
#   MULATION_REPO     GitHub repo (default: YanChao1999/mulation-bot)
set -eu

REPO=${MULATION_REPO:-YanChao1999/mulation-bot}
PREFIX=${PREFIX:-${HOME}/.local}
VERSION=${MULATION_VERSION:-}
# Embedded pin so anonymous GitHub API rate limits do not break install.
DEFAULT_VERSION=v0.0.7

GITHUB_API="https://api.github.com"
CURL_FLAGS="-fsSL -H Accept:application/vnd.github+json -H User-Agent:mulation-install"

fail() {
    echo "mulation install: $*" >&2
    exit 1
}

gh_curl() {
    # shellcheck disable=SC2086
    curl $CURL_FLAGS "$@"
}

need_cmd() {
    command -v "$1" >/dev/null 2>&1 || fail "missing required command: $1"
}

allow_token() {
    # $1 value, $2 label — GitHub owner/name/tag characters only
    val=$1
    label=$2
    [ -n "$val" ] || fail "empty $label"
    case "$val" in
    *[!A-Za-z0-9._-]*) fail "invalid $label: $val" ;;
    esac
}

allow_repo() {
    case "$1" in
    */*)
        owner=${1%%/*}
        name=${1#*/}
        case "$name" in
        */*) fail "invalid MULATION_REPO: $1" ;;
        esac
        allow_token "$owner" MULATION_REPO
        allow_token "$name" MULATION_REPO
        ;;
    *) fail "invalid MULATION_REPO: $1 (want owner/name)" ;;
    esac
}

case "$(uname -s)" in
Linux) ;;
*) fail "unsupported OS: $(uname -s) (Linux x86_64 only today)" ;;
esac

ARCH=$(uname -m)
case "$ARCH" in
x86_64 | amd64) ARCH=x86_64 ;;
*) fail "unsupported CPU: $ARCH (linux-x86_64 releases only today)" ;;
esac

need_cmd curl
need_cmd tar
need_cmd mkdir
need_cmd cp
need_cmd sha256sum
need_cmd mktemp

allow_repo "$REPO"
[ -n "$PREFIX" ] || fail "empty PREFIX"

if [ -z "$VERSION" ]; then
    VERSION=$(
        gh_curl "${GITHUB_API}/repos/${REPO}/releases/latest" 2>/dev/null |
            sed -n 's/.*"tag_name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' |
            head -n 1 || true
    )
    if [ -z "$VERSION" ]; then
        VERSION=$DEFAULT_VERSION
        echo "mulation install: GitHub API unavailable; falling back to ${VERSION}" >&2
    fi
fi
allow_token "$VERSION" MULATION_VERSION

ver="${VERSION#v}"
allow_token "$ver" MULATION_VERSION
pkg="mulation-bot-${ver}-linux-${ARCH}"
base="https://github.com/${REPO}/releases/download/${VERSION}"
tarball="${base}/${pkg}.tar.gz"
sha_url="${base}/${pkg}.sha256"

work=$(mktemp -d /tmp/mulation-install-XXXXXX)
trap 'rm -rf "$work"' EXIT

echo "== mulation install: ${VERSION} -> ${PREFIX} =="
gh_curl "$tarball" -o "$work/${pkg}.tar.gz"
gh_curl "$sha_url" -o "$work/${pkg}.sha256" || fail "missing checksum ${pkg}.sha256"
(
    cd "$work"
    sha256sum -c "${pkg}.sha256"
) || fail "checksum mismatch for ${pkg}.tar.gz"

# Reject absolute paths, parent segments, and symlink/hardlink members.
tar -tzf "$work/${pkg}.tar.gz" >"$work/members"
while IFS= read -r member; do
    [ -n "$member" ] || continue
    case "$member" in
    /*) fail "unsafe path in tarball: $member" ;;
    esac
    case "/$member/" in
    */../* | */./*) fail "unsafe path in tarball: $member" ;;
    esac
done <"$work/members"

safe_link_target() {
    tgt=$1
    case "$tgt" in
    '' | /*) return 1 ;;
    esac
    case "/$tgt/" in
    */../* | */./*) return 1 ;;
    esac
    case "$tgt" in
    *[!A-Za-z0-9._+/-]*) return 1 ;;
    esac
    return 0
}

tar -tvzf "$work/${pkg}.tar.gz" >"$work/verbose"
while IFS= read -r line; do
    [ -n "$line" ] || continue
    kind=$(printf '%s' "$line" | cut -c1)
    case "$kind" in
    - | d) ;;
    l)
        tgt=${line##* -> }
        safe_link_target "$tgt" || fail "unsafe symlink in tarball: $line"
        ;;
    *) fail "tarball contains unsupported member type '$kind'" ;;
    esac
done <"$work/verbose"

tar -C "$work" --no-same-owner -xf "$work/${pkg}.tar.gz"
stage="$work/$pkg"
[ -d "$stage/bin" ] || fail "unexpected tarball layout (missing bin/)"

if command -v find >/dev/null 2>&1; then
    find "$stage" -type l >"$work/links"
    while IFS= read -r link; do
        [ -n "$link" ] || continue
        tgt=$(readlink "$link")
        safe_link_target "$tgt" || fail "unsafe extracted symlink: $link -> $tgt"
    done <"$work/links"
    if find "$stage" \( -type b -o -type c -o -type p -o -type s \) | grep -q .; then
        fail "extracted tree contains special files"
    fi
fi

mkdir -p "$PREFIX/bin" "$PREFIX/lib" "$PREFIX/include"
cp -a "$stage/bin/." "$PREFIX/bin/"
cp -a "$stage/lib/." "$PREFIX/lib/"
if [ -d "$stage/include/mulation" ]; then
    mkdir -p "$PREFIX/include"
    cp -a "$stage/include/mulation" "$PREFIX/include/"
fi
if [ -d "$stage/share/mulation" ]; then
    mkdir -p "$PREFIX/share"
    cp -a "$stage/share/mulation" "$PREFIX/share/"
fi

first_token() {
    # shellcheck disable=SC2086
    set -- $1
    printf '%s\n' "${1:-}"
}

is_wrapper() {
    base=$(basename "$1")
    case "$base" in
    mulation | mulation-run) return 0 ;;
    esac
    return 1
}

clang_major() {
    cc=$(first_token "$1")
    [ -n "$cc" ] || return 1
    is_wrapper "$cc" && return 1
    command -v "$cc" >/dev/null 2>&1 || return 1
    "$cc" --version 2>/dev/null | head -n 1 |
        sed -n 's/.*clang version \([0-9][0-9]*\).*/\1/p; s/.*version \([0-9][0-9]*\)\..*/\1/p' |
        head -n 1
}

host_major=
for cc in "${CXX:-}" "${CC:-}" clang++ clang; do
    [ -n "$cc" ] || continue
    host_major=$(clang_major "$cc" || true)
    [ -n "$host_major" ] && break
done
built_major=$(cat "$PREFIX/lib/mulation_plugin.llvm" 2>/dev/null || true)

if [ -n "$host_major" ] && [ -n "$built_major" ] && [ "$host_major" != "$built_major" ]; then
    echo "mulation install: host Clang ${host_major} != prebuilt plugin LLVM ${built_major}"
    rebuild=$PREFIX/share/mulation/rebuild-plugin.sh
    if [ -x "$rebuild" ] || [ -f "$rebuild" ]; then
        if PREFIX="$PREFIX" sh "$rebuild"; then
            echo "mulation install: rebuilt plugin for LLVM ${host_major}"
        else
            echo "warning: could not rebuild plugin for Clang ${host_major}" >&2
            echo "  install llvm-${host_major}-dev (or llvm-dev) and re-run, or set CXX=clang++-${built_major}" >&2
        fi
    fi
elif [ -z "$host_major" ]; then
    echo "warning: Clang not found on PATH — the pass plugin needs Clang/LLVM 18+ at runtime"
    echo "  Ubuntu: sudo apt install clang llvm-dev"
fi

case ":${PATH}:" in
*":${PREFIX}/bin:"*) ;;
*)
    echo ""
    echo "Add to PATH:"
    echo "  export PATH=\"${PREFIX}/bin:\$PATH\""
    ;;
esac

if [ -x "${PREFIX}/bin/mulation" ]; then
    "${PREFIX}/bin/mulation" --help >/dev/null 2>&1 || true
fi

echo "== installed ${VERSION} =="
echo "  bin:     ${PREFIX}/bin/mulation"
echo "  lib:     ${PREFIX}/lib/libmulation_plugin.so"
echo "  include: ${PREFIX}/include/mulation/mulation.h"
