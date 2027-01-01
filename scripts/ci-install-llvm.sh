#!/bin/sh
# Install Clang/LLVM <major> for CI. Prefer distro packages; fall back to apt.llvm.org.
set -eu

n=${1:?usage: ci-install-llvm.sh <llvm-major>}
case "$n" in
18 | 19 | 20 | 21 | 22 | 23) ;;
*)
    echo "ci-install-llvm: unsupported LLVM major: $n" >&2
    exit 1
    ;;
esac

# Pin apt.llvm.org/llvm.sh so a compromised or silently updated installer cannot
# run as root in CI. Refresh this digest when intentionally bumping the script.
LLVM_SH_SHA256=03878e08f47b66cc95bc4b544b0db3c6d9ce8d60e6cf2492ae357984330a9eae

sudo apt-get update -qq

have_pkg() {
    apt-cache show "$1" >/dev/null 2>&1
}

if have_pkg "clang-$n" && have_pkg "llvm-$n-dev"; then
    sudo apt-get install -y "clang-$n" "llvm-$n-dev"
else
    echo "ci-install-llvm: distro packages missing for LLVM $n; using apt.llvm.org"
    tmp=$(mktemp)
    trap 'rm -f "$tmp"' EXIT
    wget -qO "$tmp" https://apt.llvm.org/llvm.sh
    printf '%s  %s\n' "$LLVM_SH_SHA256" "$tmp" | sha256sum -c -
    chmod +x "$tmp"
    # llvm.sh is bash (`set -o pipefail`); do not invoke it with dash via `sh`.
    sudo bash "$tmp" "$n" all
    sudo apt-get install -y "clang-$n" "llvm-$n-dev"
fi

command -v "clang++-$n" >/dev/null
command -v "clang-$n" >/dev/null
test -x "/usr/lib/llvm-$n/bin/llvm-config"
"clang++-$n" --version | head -n 1
"/usr/lib/llvm-$n/bin/llvm-config" --version
