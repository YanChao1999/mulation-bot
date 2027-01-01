#!/bin/sh
# Build a relocatable install tree and tarball for GitHub Releases.
# Requires a prior `make all` (or builds it). Host Clang must match the plugin LLVM.
set -eu
root=$(CDPATH= cd "$(dirname "$0")/.." && pwd)
cd "$root"

VERSION=${VERSION:-}
if [ -z "$VERSION" ]; then
    if [ -n "${GITHUB_REF_NAME:-}" ] && [ "${GITHUB_REF_TYPE:-}" = "tag" ]; then
        VERSION=$GITHUB_REF_NAME
    else
        VERSION=$(git describe --tags --always --dirty 2>/dev/null || echo 0.0.0-dev)
    fi
fi
VERSION=${VERSION#v}

ARCH=${ARCH:-$(uname -m)}
case "$ARCH" in
x86_64 | amd64) ARCH=x86_64 ;;
aarch64 | arm64) ARCH=aarch64 ;;
esac
OS=${OS:-linux}
PKG_NAME="mulation-bot-${VERSION}-${OS}-${ARCH}"

DIST=${DIST:-dist}
STAGE="$DIST/$PKG_NAME"
rm -rf "$STAGE"
mkdir -p "$DIST"

BUILD=${BUILD:-build}

echo "== package: $PKG_NAME =="
make all BUILD="$BUILD"
make install PREFIX="$root/$STAGE" BUILD="$BUILD"

cp -f README.md LICENSE "$STAGE/"
mkdir -p "$STAGE/share/mulation/plugin" "$STAGE/include/mulation"
cp -f plugin/MulationPass.cpp "$STAGE/share/mulation/plugin/MulationPass.cpp"
cp -f include/mulation/mute_lines.hpp "$STAGE/include/mulation/mute_lines.hpp"
cp -f scripts/detect-llvm.sh scripts/rebuild-plugin.sh scripts/pr-comment-survivors.sh \
    "$STAGE/share/mulation/"
chmod +x "$STAGE/share/mulation/detect-llvm.sh" "$STAGE/share/mulation/rebuild-plugin.sh" \
    "$STAGE/share/mulation/pr-comment-survivors.sh"
if [ -f "$BUILD/mulation_plugin.llvm" ]; then
    cp -f "$BUILD/mulation_plugin.llvm" "$STAGE/lib/mulation_plugin.llvm"
fi
if ls "$BUILD"/libmulation_plugin-*.so >/dev/null 2>&1; then
    cp -f "$BUILD"/libmulation_plugin-*.so "$STAGE/lib/"
fi
LLVM_BUILT=$(cat "$STAGE/lib/mulation_plugin.llvm" 2>/dev/null || echo 18)
cat >"$STAGE/INSTALL.txt" <<EOF
mulation-bot ${VERSION} (${OS}-${ARCH})

Layout:
  bin/mulation, bin/mulation-run
  lib/libmulation_plugin.so, lib/libmulation_plugin-${LLVM_BUILT}.so, lib/libmulation_runtime.a
  include/mulation/mulation.h
  lib/cmake/Mulation/Mulation.cmake
  share/mulation/  (plugin sources; install.sh rebuilds when host Clang != ${LLVM_BUILT})

Requirements:
  - Linux
  - Clang/LLVM 18 or newer (plugin ABI must match the Clang that loads it)
  - Prebuilt plugin in this tarball: LLVM ${LLVM_BUILT}
  - Other Clang majors: install matching llvm-*-dev; install.sh rebuilds the plugin
    (e.g. Ubuntu: sudo apt install clang llvm-dev)

Install:
  tmp=\$(mktemp)
  base=https://github.com/YanChao1999/mulation-bot/releases/download/v${VERSION}
  curl -fsSL "\$base/install.sh" -o "\$tmp"
  curl -fsSL "\$base/install.sh.sha256" -o "\$tmp.sha256"
  (echo "\$(cut -d' ' -f1 "\$tmp.sha256")  \$tmp" | sha256sum -c -)
  MULATION_VERSION=v${VERSION} sh "\$tmp"

Install (tarball):
  tar xf ${PKG_NAME}.tar.gz
  sudo cp -a ${PKG_NAME}/bin/* /usr/local/bin/
  sudo cp -a ${PKG_NAME}/lib/* /usr/local/lib/
  sudo cp -a ${PKG_NAME}/include/mulation /usr/local/include/
  # or: PREFIX=\$HOME/.local and copy into \$PREFIX/{bin,lib,include}

Use:
  CXX="mulation c++" CC="mulation cc" cmake -B build && cmake --build build
  mulation --git-diff --min-score 80 -- ./build/my_tests

Docs: https://yanchao1999.github.io/mulation-bot/
EOF

TARBALL="$DIST/${PKG_NAME}.tar.gz"
tar -C "$DIST" -czf "$TARBALL" "$PKG_NAME"
(
    cd "$DIST"
    sha256sum "$(basename "$TARBALL")" >"${PKG_NAME}.sha256"
)
(
    cd "$root"
    sha256sum scripts/install.sh | awk '{print $1 "  install.sh"}' >"$DIST/install.sh.sha256"
    sha256sum scripts/pr-comment-survivors.sh |
        awk '{print $1 "  pr-comment-survivors.sh"}' >"$DIST/pr-comment-survivors.sh.sha256"
)

echo "wrote $TARBALL"
echo "wrote $DIST/${PKG_NAME}.sha256"
echo "wrote $DIST/install.sh.sha256"
ls -la "$TARBALL" "$DIST/${PKG_NAME}.sha256" "$DIST/install.sh.sha256"
