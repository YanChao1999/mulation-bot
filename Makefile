# GNU Make sets builtin CXX=g++ / CC=cc; ?= does not override those defaults.
# Set Clang defaults before llvm-config detection so the plugin matches the loader.
ifeq ($(origin CXX),default)
CXX := clang++
endif
ifeq ($(origin CC),default)
CC := clang
endif
LLVM_CONFIG ?= $(shell sh scripts/detect-llvm.sh)
BUILD ?= build
PREFIX ?= /usr/local
WARNFLAGS ?= -Wall -Wextra -Wpedantic
VERSION ?= 0.0.7
VERSION_FLAGS := -DMULATION_VERSION=\"$(VERSION)\"
LLVM_MAJOR := $(shell $(LLVM_CONFIG) --version 2>/dev/null | cut -d. -f1)

PLUGIN := $(BUILD)/libmulation_plugin.so
PLUGIN_VER := $(BUILD)/libmulation_plugin-$(LLVM_MAJOR).so
PLUGIN_STAMP := $(BUILD)/mulation_plugin.llvmconfig
RUNTIME := $(BUILD)/libmulation_runtime.a
RUNNER := $(BUILD)/mulation-run
MULATION := $(BUILD)/mulation
EXAMPLE := $(BUILD)/compare_tests
DOCTEST_EXAMPLE := $(BUILD)/doctest_compare_tests
UNIT := $(BUILD)/mulation_unit_tests
SELF := $(BUILD)/mulation_self_tests
RUNTIME_TEST := $(BUILD)/runtime_test
PLUGIN_CXX ?= $(CXX)
LLVM_LIBDIR := $(shell $(LLVM_CONFIG) --libdir)
LLVM_LIBS := $(shell $(LLVM_CONFIG) --libs)

PLUGIN_CXXFLAGS := $(shell $(LLVM_CONFIG) --cxxflags) -fPIC -fno-rtti
RUNNER_SRC := runner/main.cpp runner/catalog.cpp runner/process.cpp runner/diff.cpp \
	runner/cli.cpp runner/filter.cpp runner/test_filter.cpp
# Runner library under test. Process + CLI stay uninstrumented in SELF:
# mutating loop indices in the parser hangs and floods timeouts into the score.
# Do not pad assertions to chase 100% — report the score.
UNIT_TEST_SRC := tests/unit_main.cpp tests/catalog_test.cpp tests/diff_test.cpp \
	tests/process_test.cpp tests/cli_test.cpp tests/elf_catalog_test.cpp \
	tests/filter_test.cpp tests/test_filter_test.cpp tests/mute_lines_test.cpp
RUNNER_LIB_SRC := runner/catalog.cpp runner/diff.cpp runner/process.cpp runner/cli.cpp \
	runner/filter.cpp runner/test_filter.cpp
UNIT_SRC := $(UNIT_TEST_SRC) $(RUNNER_LIB_SRC)
# Instrumented SUT for dogfood: catalog + diff only.
SELF_SUT_SRC := runner/catalog.cpp runner/diff.cpp
# Self-mutation suite: skip process_test (timeouts) and instrumented cli.
SELF_TEST_SRC := tests/unit_main.cpp tests/catalog_test.cpp tests/diff_test.cpp \
	tests/cli_test.cpp tests/elf_catalog_test.cpp tests/filter_test.cpp \
	tests/test_filter_test.cpp tests/mute_lines_test.cpp
SELF_PLAIN_SRC := $(SELF_TEST_SRC)

.PHONY: all example test lint tidy format format-check check clean install install-smoke package force

force:

all: $(PLUGIN) $(RUNTIME) $(RUNNER) $(MULATION)

$(BUILD):
	mkdir -p $(BUILD)

# Rewrite the stamp only when llvm-config / plugin compiler actually change.
$(PLUGIN_STAMP): force | $(BUILD)
	@printf '%s\n' '$(LLVM_CONFIG)|$(LLVM_MAJOR)|$(PLUGIN_CXX)' > $@.tmp
	@if ! cmp -s $@.tmp $@; then mv $@.tmp $@; else rm -f $@.tmp; fi

$(PLUGIN): plugin/MulationPass.cpp include/mulation/mute_lines.hpp $(PLUGIN_STAMP) | $(BUILD)
	@test -n "$(LLVM_CONFIG)" || { echo "llvm-config not found (see scripts/detect-llvm.sh)"; exit 1; }
	$(PLUGIN_CXX) -shared -fPIC $(PLUGIN_CXXFLAGS) -Iinclude $< -o $@ \
		-L$(LLVM_LIBDIR) $(LLVM_LIBS) \
		-Wl,-rpath,$(LLVM_LIBDIR)
	@if [ -n "$(LLVM_MAJOR)" ]; then cp -f $@ $(PLUGIN_VER); \
	  printf '%s\n' "$(LLVM_MAJOR)" > $(BUILD)/mulation_plugin.llvm; fi

$(BUILD)/mulation_runtime.o: runtime/mulation_runtime.c include/mulation/mulation.h | $(BUILD)
	$(CC) -std=c11 -c -O2 -fPIC $(WARNFLAGS) -Werror -Iinclude $< -o $@

$(RUNTIME): $(BUILD)/mulation_runtime.o
	ar rcs $@ $<

$(RUNNER): $(RUNNER_SRC) runner/catalog.hpp runner/process.hpp runner/diff.hpp runner/cli.hpp \
		runner/filter.hpp runner/test_filter.hpp | $(BUILD)
	$(CXX) -std=c++17 -O2 $(WARNFLAGS) $(VERSION_FLAGS) -Werror -pthread -Irunner -Iinclude $(RUNNER_SRC) -o $@

$(MULATION): $(RUNNER)
	ln -sfn mulation-run $@

$(UNIT): $(UNIT_SRC) tests/unit_check.hpp include/mulation/mute_lines.hpp \
		runner/catalog.hpp runner/diff.hpp runner/process.hpp \
		runner/cli.hpp runner/filter.hpp runner/test_filter.hpp | $(BUILD)
	$(CXX) -std=c++17 -O2 $(WARNFLAGS) $(VERSION_FLAGS) -Werror -pthread -Irunner -Itests -Iinclude $(UNIT_SRC) -o $@

# Same suite as UNIT; catalog/diff/cli compiled with the pass + runtime (dogfood).
$(BUILD)/self_catalog.o: runner/catalog.cpp $(PLUGIN) | $(BUILD)
	$(CXX) -std=c++17 -O0 -g -fPIC $(WARNFLAGS) -Werror -c \
		-fpass-plugin=$(abspath $(PLUGIN)) -Irunner -Iinclude $< -o $@
$(BUILD)/self_diff.o: runner/diff.cpp $(PLUGIN) | $(BUILD)
	$(CXX) -std=c++17 -O0 -g -fPIC $(WARNFLAGS) -Werror -c \
		-fpass-plugin=$(abspath $(PLUGIN)) -Irunner -Iinclude $< -o $@
$(BUILD)/self_cli.o: runner/cli.cpp | $(BUILD)
	$(CXX) -std=c++17 -O0 -g -fPIC $(WARNFLAGS) $(VERSION_FLAGS) -Werror -c -Irunner $< -o $@
$(BUILD)/self_process.o: runner/process.cpp | $(BUILD)
	$(CXX) -std=c++17 -O0 -g -fPIC $(WARNFLAGS) -Werror -c -Irunner $< -o $@
$(BUILD)/self_unit_main.o: tests/unit_main.cpp | $(BUILD)
	$(CXX) -std=c++17 -O0 -g -fPIC $(WARNFLAGS) -Werror -c -Irunner -Itests $< -o $@
$(BUILD)/self_catalog_test.o: tests/catalog_test.cpp | $(BUILD)
	$(CXX) -std=c++17 -O0 -g -fPIC $(WARNFLAGS) -Werror -c -Irunner -Itests $< -o $@
$(BUILD)/self_diff_test.o: tests/diff_test.cpp | $(BUILD)
	$(CXX) -std=c++17 -O0 -g -fPIC $(WARNFLAGS) -Werror -c -Irunner -Itests $< -o $@
$(BUILD)/self_cli_test.o: tests/cli_test.cpp | $(BUILD)
	$(CXX) -std=c++17 -O0 -g -fPIC $(WARNFLAGS) -Werror -c -Irunner -Itests $< -o $@
$(BUILD)/self_elf_catalog_test.o: tests/elf_catalog_test.cpp | $(BUILD)
	$(CXX) -std=c++17 -O0 -g -fPIC $(WARNFLAGS) -Werror -c -Irunner -Itests $< -o $@
$(BUILD)/self_filter.o: runner/filter.cpp | $(BUILD)
	$(CXX) -std=c++17 -O0 -g -fPIC $(WARNFLAGS) -Werror -c -Irunner $< -o $@
$(BUILD)/self_filter_test.o: tests/filter_test.cpp | $(BUILD)
	$(CXX) -std=c++17 -O0 -g -fPIC $(WARNFLAGS) -Werror -c -Irunner -Itests $< -o $@
$(BUILD)/self_test_filter.o: runner/test_filter.cpp | $(BUILD)
	$(CXX) -std=c++17 -O0 -g -fPIC $(WARNFLAGS) -Werror -c -Irunner $< -o $@
$(BUILD)/self_test_filter_test.o: tests/test_filter_test.cpp | $(BUILD)
	$(CXX) -std=c++17 -O0 -g -fPIC $(WARNFLAGS) -Werror -c -Irunner -Itests $< -o $@
$(BUILD)/self_mute_lines_test.o: tests/mute_lines_test.cpp include/mulation/mute_lines.hpp | $(BUILD)
	$(CXX) -std=c++17 -O0 -g -fPIC $(WARNFLAGS) -Werror -c -Itests -Iinclude $< -o $@

# process.o linked for git_diff_ranges; process_test omitted (timeouts).
$(SELF): $(BUILD)/self_catalog.o $(BUILD)/self_diff.o $(BUILD)/self_cli.o $(BUILD)/self_process.o \
		$(BUILD)/self_filter.o $(BUILD)/self_test_filter.o \
		$(BUILD)/self_unit_main.o $(BUILD)/self_catalog_test.o $(BUILD)/self_diff_test.o \
		$(BUILD)/self_cli_test.o $(BUILD)/self_elf_catalog_test.o $(BUILD)/self_filter_test.o \
		$(BUILD)/self_test_filter_test.o $(BUILD)/self_mute_lines_test.o \
		$(RUNTIME)
	$(CXX) $(BUILD)/self_catalog.o $(BUILD)/self_diff.o $(BUILD)/self_cli.o $(BUILD)/self_process.o \
		$(BUILD)/self_filter.o $(BUILD)/self_test_filter.o \
		$(BUILD)/self_unit_main.o $(BUILD)/self_catalog_test.o $(BUILD)/self_diff_test.o \
		$(BUILD)/self_cli_test.o $(BUILD)/self_elf_catalog_test.o $(BUILD)/self_filter_test.o \
		$(BUILD)/self_test_filter_test.o $(BUILD)/self_mute_lines_test.o \
		$(RUNTIME) -o $@

$(RUNTIME_TEST): tests/runtime_test.c $(RUNTIME) include/mulation/mulation.h | $(BUILD)
	$(CC) -std=c11 -O2 $(WARNFLAGS) -Werror -Iinclude tests/runtime_test.c $(RUNTIME) -o $@

$(BUILD)/compare.o: examples/gtest-ctest/src/compare.cpp examples/gtest-ctest/src/compare.h $(PLUGIN) | $(BUILD)
	$(CXX) -std=c++17 -O0 -g -fPIC $(WARNFLAGS) -Werror -fpass-plugin=$(abspath $(PLUGIN)) \
		-Iexamples/gtest-ctest/src -c $< -o $@

$(BUILD)/compare_test.o: examples/gtest-ctest/tests/compare_test.cpp \
		examples/gtest-ctest/mini_gtest.h examples/gtest-ctest/src/compare.h | $(BUILD)
	$(CXX) -std=c++17 -O0 -g -fPIC $(WARNFLAGS) -Werror -Iexamples/gtest-ctest -Iexamples/gtest-ctest/src -c $< -o $@

$(EXAMPLE): $(BUILD)/compare.o $(BUILD)/compare_test.o $(RUNTIME)
	$(CXX) $^ -o $@

$(BUILD)/doctest_compare.o: examples/doctest/src/compare.cpp examples/doctest/src/compare.h \
		$(PLUGIN) | $(BUILD)
	$(CXX) -std=c++17 -O0 -g -fPIC $(WARNFLAGS) -Werror -fpass-plugin=$(abspath $(PLUGIN)) \
		-Iexamples/doctest/src -c $< -o $@

$(BUILD)/doctest_compare_test.o: examples/doctest/tests/compare_test.cpp \
		examples/doctest/doctest.h examples/doctest/src/compare.h | $(BUILD)
	$(CXX) -std=c++17 -O0 -g -fPIC $(WARNFLAGS) -Werror -Iexamples/doctest \
		-Iexamples/doctest/src -c $< -o $@

$(DOCTEST_EXAMPLE): $(BUILD)/doctest_compare.o $(BUILD)/doctest_compare_test.o $(RUNTIME)
	$(CXX) $^ -o $@

example: $(EXAMPLE) $(DOCTEST_EXAMPLE) $(RUNNER)

test: $(UNIT) $(RUNTIME_TEST) example $(SELF)
	@echo "== runner =="
	$(UNIT)
	@echo "== runtime =="
	@env -u MULATION_MUTANT $(RUNTIME_TEST) 1 0
	@MULATION_MUTANT=42 $(RUNTIME_TEST) 42 1
	@MULATION_MUTANT=42 $(RUNTIME_TEST) 7 0
	@tmp=$$(mktemp); \
	  MULATION_HITLOG=$$tmp env -u MULATION_MUTANT $(RUNTIME_TEST) 1 0 10 20 && \
	  grep -q '^10$$' $$tmp && grep -q '^20$$' $$tmp && rm -f $$tmp
	@echo "[  PASSED  ] runtime"
	@echo "== elf catalog =="
	@MULATION_TEST_ELF=$(EXAMPLE) $(UNIT)
	@echo "== mulation (example) =="
	$(RUNNER) --min-score 0 -j 2 $(EXAMPLE)
	@echo "== mulation (doctest example) =="
	$(RUNNER) --min-score 0 -j 2 $(DOCTEST_EXAMPLE)
	@echo "== mulation (self) =="
	$(RUNNER) --min-score 0 -j 4 --timeout-ms 2000 $(SELF)
	@echo "== cli smoke =="
	sh scripts/run-cli-tests.sh $(RUNNER) $(EXAMPLE)
	@echo "== pr-bot dry-run =="
	@report=$$(mktemp); \
	  $(RUNNER) --min-score 0 -j 2 --json-out $$report $(EXAMPLE) >/dev/null && \
	  MULATION_DRY_RUN=1 sh scripts/pr-comment-survivors.sh $$report | grep -q 'dry-run would comment' && \
	  rm -f $$report
	@echo "[  PASSED  ] pr-bot dry-run"

lint: $(RUNNER) $(UNIT) $(RUNTIME_TEST) tidy
	@echo "== compiler lint (-Wall -Wextra -Wpedantic -Werror) ok =="

tidy:
	sh scripts/run-clang-tidy.sh

format:
	sh scripts/run-clang-format.sh

format-check:
	sh scripts/run-clang-format.sh --check

check: test format-check lint
	@echo "== make check: tests + format + tidy ok =="

install-smoke: all
	sh scripts/install-smoke.sh

package: all
	sh scripts/package-release.sh

clean:
	rm -rf $(BUILD) dist

install: all
	install -d $(DESTDIR)$(PREFIX)/bin $(DESTDIR)$(PREFIX)/lib $(DESTDIR)$(PREFIX)/include/mulation
	install -m 0755 $(RUNNER) $(DESTDIR)$(PREFIX)/bin/mulation-run
	ln -sfn mulation-run $(DESTDIR)$(PREFIX)/bin/mulation
	install -m 0755 $(PLUGIN) $(DESTDIR)$(PREFIX)/lib/libmulation_plugin.so
	@if [ -n "$(LLVM_MAJOR)" ]; then \
	  if [ -f "$(PLUGIN_VER)" ]; then \
	    install -m 0755 $(PLUGIN_VER) $(DESTDIR)$(PREFIX)/lib/libmulation_plugin-$(LLVM_MAJOR).so; \
	  else \
	    install -m 0755 $(PLUGIN) $(DESTDIR)$(PREFIX)/lib/libmulation_plugin-$(LLVM_MAJOR).so; \
	  fi; \
	  printf '%s\n' "$(LLVM_MAJOR)" > $(DESTDIR)$(PREFIX)/lib/mulation_plugin.llvm; \
	elif [ -f "$(BUILD)/mulation_plugin.llvm" ]; then \
	  install -m 0644 $(BUILD)/mulation_plugin.llvm $(DESTDIR)$(PREFIX)/lib/mulation_plugin.llvm; \
	fi
	install -m 0644 $(RUNTIME) $(DESTDIR)$(PREFIX)/lib/libmulation_runtime.a
	install -m 0644 include/mulation/mulation.h $(DESTDIR)$(PREFIX)/include/mulation/mulation.h
	install -m 0644 include/mulation/mute_lines.hpp $(DESTDIR)$(PREFIX)/include/mulation/mute_lines.hpp
	install -d $(DESTDIR)$(PREFIX)/lib/cmake/Mulation
	install -m 0644 cmake/Mulation.cmake $(DESTDIR)$(PREFIX)/lib/cmake/Mulation/Mulation.cmake
	install -d $(DESTDIR)$(PREFIX)/share/mulation/plugin
	install -m 0644 plugin/MulationPass.cpp $(DESTDIR)$(PREFIX)/share/mulation/plugin/MulationPass.cpp
	install -m 0755 scripts/detect-llvm.sh $(DESTDIR)$(PREFIX)/share/mulation/detect-llvm.sh
	install -m 0755 scripts/rebuild-plugin.sh $(DESTDIR)$(PREFIX)/share/mulation/rebuild-plugin.sh
	install -m 0755 scripts/pr-comment-survivors.sh $(DESTDIR)$(PREFIX)/share/mulation/pr-comment-survivors.sh
