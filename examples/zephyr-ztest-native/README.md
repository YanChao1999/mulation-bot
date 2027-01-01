# Zephyr + ZTEST + mulation (`native_sim`)

Small advantage over gtest-only mutation tools: the same Valgrind-style gate works on
**Zephyr ZTEST** when you run on a **host** board (`native_sim` / historically `native_posix`).

mulation does not replace ZTEST or Twister. It wraps the host ELF Twister/`west` already produces.

```text
west build -b native_sim/native/64   # prefer 64-bit when available
./build/zephyr/zephyr.exe            # ZTEST must exit 0
mulation --git-diff -j 4 -- ./build/zephyr/zephyr.exe
```

QEMU / hardware targets are out of scope for this MVP (cross-plugin + per-mutant target runs).

## Prerequisites

- Zephyr SDK / workspace (`ZEPHYR_BASE`)
- **LLVM/Clang 18** as the Zephyr toolchain (`ZEPHYR_TOOLCHAIN_VARIANT=llvm` or equivalent)
- mulation installed ([install.sh](https://github.com/YanChao1999/mulation-bot/releases/download/v0.0.7/install.sh))

```bash
tmp=$(mktemp)
base=https://github.com/YanChao1999/mulation-bot/releases/download/v0.0.7
curl -fsSL "$base/install.sh" -o "$tmp"
curl -fsSL "$base/install.sh.sha256" -o "$tmp.sha256"
echo "$(cut -d' ' -f1 "$tmp.sha256")  $tmp" | sha256sum -c -
MULATION_VERSION=v0.0.7 sh "$tmp"
export PATH="$HOME/.local/bin:$PATH"
```

## Layout (copy into your app)

| File | Role |
|------|------|
| [`CMakeLists.txt`](CMakeLists.txt) | Zephyr app; pass plugin only on SUT sources |
| [`prj.conf`](prj.conf) | Enable ZTEST |
| [`src/compare.c`](src/compare.c) / [`compare.h`](src/compare.h) | Product code (instrumented) |
| [`src/compare_test.c`](src/compare_test.c) | ZTEST suite (not instrumented; keep `*_test.c` naming) |
| [`mulation-gate.yml`](mulation-gate.yml) | CI snippet — set `TEST_BINARY` to `zephyr.exe` |

## Build & gate

Prefer the 64-bit host board when your Zephyr tree provides it:

```bash
export ZEPHYR_TOOLCHAIN_VARIANT=llvm   # must be Clang for -fpass-plugin
west build -p always -b native_sim/native/64 \
  -d build-native \
  examples/zephyr-ztest-native

# Unit tests (ZTEST) — must stay green
./build-native/zephyr/zephyr.exe

# Mutation gate (same binary)
mulation --git-diff --min-score 80 -j 4 -- \
  ./build-native/zephyr/zephyr.exe
```

If you only have classic `-b native_sim` (often **32-bit**), that still works: the runner
reads both ELFCLASS64 and ELFCLASS32 `mulation_mutants` sections.

Adjust `-d` / paths to match your west workspace. Some trees name the binary
`zephyr.elf` instead of `zephyr.exe` — point `mulation` at whichever host ELF you get.

Pass ZTEST selection through as trailing args when useful:

```bash
mulation -- ./build-native/zephyr/zephyr.exe -test=compare::adult_boundary
```

## Intentionally weak ZTEST

[`src/compare_test.c`](src/compare_test.c) only checks `is_adult(20)`. Expect survivors such as
`>=` → `>` until you add boundary asserts (see [weak → strong](../../docs/weak-to-strong.md)):

```c
ZTEST(compare, adult_boundary) {
  zassert_true(is_adult(18));
  zassert_false(is_adult(17));
}
```

## Twister

Host cases that exec the same instrumented `native_sim` binary can be gated the same way:

```bash
mulation --git-diff -j 4 --min-score 80 -- \
  ./build-native/zephyr/zephyr.exe
```

Do **not** point mulation at a QEMU-wrapped Twister invocation unless every mutant still runs as a host process with a clear exit code.

## Pitfalls

1. **GCC Zephyr toolchain** — no Clang pass; switch to LLVM.
2. **Instrumenting all of Zephyr** — too slow / noisy; only SUT `.c` via `set_source_files_properties` (see CMakeLists), or `mulation_instrument_sources(app SOURCES ...)` when using installed `Mulation.cmake`. Paths under `/zephyr/` and `/ztest/` are also skipped by the pass when using `CXX="mulation c++"`.
3. **Always-zero exit** — if the runner swallows ZTEST failures, fix that before mutation.
4. **C++ apps** — same pattern; use `mulation c++` / `.cpp` sources with the pass plugin.
5. **Coverage / `atexit`** — if the host binary exits via `_exit` without flushing `MULATION_HITLOG`, coverage filtering falls back to all mutants; prefer a normal `exit` path.
