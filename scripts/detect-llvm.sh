#!/bin/sh
# Print an llvm-config path that matches the Clang used to load the pass plugin.
# Preference: $LLVM_CONFIG, then the major version of $CXX/$CC, then llvm-config,
# then llvm-config-23 .. llvm-config-18.
set -eu

if [ -n "${LLVM_CONFIG:-}" ] && [ -x "$LLVM_CONFIG" ]; then
    echo "$LLVM_CONFIG"
    exit 0
fi
if [ -n "${LLVM_CONFIG:-}" ] && command -v "$LLVM_CONFIG" >/dev/null 2>&1; then
    command -v "$LLVM_CONFIG"
    exit 0
fi

clang_major() {
    cc=$1
    command -v "$cc" >/dev/null 2>&1 || return 1
    ver=$("$cc" --version 2>/dev/null | head -n 1 || true)
    # "Ubuntu clang version 18.1.8" / "clang version 22.1.2"
    echo "$ver" | sed -n 's/.*clang version \([0-9][0-9]*\).*/\1/p; s/.*version \([0-9][0-9]*\)\..*/\1/p' | head -n 1
}

try_config() {
    cand=$1
    if [ -x "$cand" ]; then
        echo "$cand"
        exit 0
    fi
    if command -v "$cand" >/dev/null 2>&1; then
        command -v "$cand"
        exit 0
    fi
    return 1
}

major=
for cc in "${PLUGIN_CXX:-}" "${CXX:-}" clang++ clang++; do
    [ -n "$cc" ] || continue
    major=$(clang_major "$cc" || true)
    [ -n "$major" ] && break
done

if [ -n "$major" ]; then
    try_config "/usr/lib/llvm-${major}/bin/llvm-config" || true
    try_config "llvm-config-${major}" || true
fi

try_config llvm-config || true

# Newest first so a host with several LLVM installs prefers a recent one.
n=24
while [ "$n" -ge 18 ]; do
    try_config "/usr/lib/llvm-${n}/bin/llvm-config" || true
    try_config "llvm-config-${n}" || true
    n=$((n - 1))
done

echo "detect-llvm: no llvm-config found (install llvm-*-dev matching your Clang)" >&2
exit 1
