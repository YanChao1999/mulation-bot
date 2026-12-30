#!/bin/sh
# Rebuild libmulation_plugin-<N>.so against the host Clang/LLVM.
# Used by install.sh when the prebuilt plugin's LLVM major does not match.
set -eu

PREFIX=${PREFIX:-${HOME}/.local}
SRC_ROOT=${MULATION_SRC:-}
if [ -z "$SRC_ROOT" ]; then
    if [ -f "$PREFIX/share/mulation/plugin/MulationPass.cpp" ]; then
        SRC_ROOT=$PREFIX/share/mulation
    else
        echo "rebuild-plugin: plugin sources not found (set MULATION_SRC)" >&2
        exit 1
    fi
fi

detect=$SRC_ROOT/detect-llvm.sh
[ -x "$detect" ] || detect=$(CDPATH= cd "$(dirname "$0")" && pwd)/detect-llvm.sh
LLVM_CONFIG=${LLVM_CONFIG:-$(sh "$detect")}
major=$("$LLVM_CONFIG" --version | cut -d. -f1)

# Refuse to rebuild against a different LLVM major than the host Clang.
host_major=
for cc in "${CXX:-}" "${CC:-}" clang++ clang; do
    [ -n "$cc" ] || continue
    # shellcheck disable=SC2086
    set -- $cc
    tok=${1:-}
    case "$(basename "$tok")" in
    mulation | mulation-run | "") continue ;;
    esac
    command -v "$tok" >/dev/null 2>&1 || continue
    host_major=$("$tok" --version 2>/dev/null | head -n 1 |
        sed -n 's/.*clang version \([0-9][0-9]*\).*/\1/p; s/.*version \([0-9][0-9]*\)\..*/\1/p' |
        head -n 1)
    [ -n "$host_major" ] && break
done
if [ -n "$host_major" ] && [ "$host_major" != "$major" ]; then
    echo "rebuild-plugin: llvm-config is LLVM ${major} but host Clang is ${host_major}" >&2
    echo "  install llvm-${host_major}-dev (or set LLVM_CONFIG to the matching llvm-config)" >&2
    exit 1
fi

cxx=${PLUGIN_CXX:-}
if [ -z "$cxx" ]; then
    if command -v "clang++-${major}" >/dev/null 2>&1; then
        cxx=clang++-${major}
    else
        cxx=${CXX:-clang++}
    fi
fi

inc=
for cand in "$SRC_ROOT/../../include" "$PREFIX/include" "$SRC_ROOT/include"; do
    if [ -f "$cand/mulation/mute_lines.hpp" ]; then
        inc=$cand
        break
    fi
done
[ -n "$inc" ] || {
    echo "rebuild-plugin: mute_lines.hpp not found" >&2
    exit 1
}

plugin_src=$SRC_ROOT/plugin/MulationPass.cpp
[ -f "$plugin_src" ] || plugin_src=$SRC_ROOT/MulationPass.cpp
[ -f "$plugin_src" ] || {
    echo "rebuild-plugin: MulationPass.cpp not found" >&2
    exit 1
}

libdir=${LIBDIR:-$PREFIX/lib}
mkdir -p "$libdir"
out=$libdir/libmulation_plugin-${major}.so

cxxflags=$("$LLVM_CONFIG" --cxxflags)
libdir_llvm=$("$LLVM_CONFIG" --libdir)
libs=$("$LLVM_CONFIG" --libs)

echo "== rebuild mulation plugin: LLVM ${major} with ${cxx} =="
# shellcheck disable=SC2086
"$cxx" -shared -fPIC $cxxflags -fno-rtti -I"$inc" "$plugin_src" -o "$out" \
    -L"$libdir_llvm" $libs -Wl,-rpath,"$libdir_llvm"

cp -f "$out" "$libdir/libmulation_plugin.so"
printf '%s\n' "$major" >"$libdir/mulation_plugin.llvm"
echo "wrote $out"
