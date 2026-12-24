#!/bin/sh
# Install Clang/LLVM <major> for CI. Prefer distro packages; fall back to apt.llvm.org.
set -eu

n=${1:?usage: ci-install-llvm.sh <llvm-major>}

sudo apt-get update -qq

have_pkg() {
    apt-cache show "$1" >/dev/null 2>&1
}

if have_pkg "clang-$n" && have_pkg "llvm-$n-dev"; then
    sudo apt-get install -y "clang-$n" "llvm-$n-dev"
else
    echo "ci-install-llvm: distro packages missing for LLVM $n; using apt.llvm.org"
    wget -qO /tmp/llvm.sh https://apt.llvm.org/llvm.sh
    chmod +x /tmp/llvm.sh
    sudo /tmp/llvm.sh "$n" all
    sudo apt-get install -y "clang-$n" "llvm-$n-dev"
fi

command -v "clang++-$n" >/dev/null
command -v "clang-$n" >/dev/null
test -x "/usr/lib/llvm-$n/bin/llvm-config"
"clang++-$n" --version | head -n 1
"/usr/lib/llvm-$n/bin/llvm-config" --version
