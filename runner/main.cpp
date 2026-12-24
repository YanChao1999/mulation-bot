#include "catalog.hpp"
#include "cli.hpp"
#include "diff.hpp"
#include "filter.hpp"
#include "process.hpp"
#include "test_filter.hpp"

#include <algorithm>
#include <atomic>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <iostream>
#include <libgen.h>
#include <map>
#include <mutex>
#include <set>
#include <string>
#include <thread>
#include <unistd.h>
#include <vector>

namespace {

std::string dirname_of(std::string path) {
    std::vector<char> buf(path.begin(), path.end());
    buf.push_back('\0');
    return dirname(buf.data());
}

std::string basename_of(std::string path) {
    auto slash = path.find_last_of("/\\");
    if (slash != std::string::npos) {
        path = path.substr(slash + 1);
    }
    return path;
}

std::string executable_path(const char *argv0) {
    char buf[4096];
    ssize_t n = readlink("/proc/self/exe", buf, sizeof(buf) - 1);
    if (n > 0) {
        buf[n] = '\0';
        return std::string(buf, static_cast<std::size_t>(n));
    }
    return argv0 ? argv0 : "";
}

std::string join(const std::string &a, const std::string &b) {
    if (a.empty()) {
        return b;
    }
    if (a.back() == '/') {
        return a + b;
    }
    return a + "/" + b;
}

bool file_exists(const std::string &p) {
    return access(p.c_str(), F_OK) == 0;
}

int compiler_major(const std::string &compiler) {
    std::string cmd = compiler + " --version 2>/dev/null";
    FILE *fp = popen(cmd.c_str(), "r");
    if (!fp) {
        return 0;
    }
    char buf[256];
    std::string out;
    while (fgets(buf, sizeof(buf), fp)) {
        out += buf;
        if (out.find('\n') != std::string::npos) {
            break;
        }
    }
    pclose(fp);
    if (out.find("clang") == std::string::npos && out.find("Clang") == std::string::npos) {
        return 0;
    }
    const char *keys[] = {"clang version ", "version "};
    for (const char *key : keys) {
        auto pos = out.find(key);
        if (pos == std::string::npos) {
            continue;
        }
        pos += std::strlen(key);
        int n = 0;
        bool any = false;
        while (pos < out.size() && out[pos] >= '0' && out[pos] <= '9') {
            any = true;
            n = n * 10 + (out[pos] - '0');
            ++pos;
        }
        if (any) {
            return n;
        }
    }
    return 0;
}

std::string find_plugin(const std::string &self, int major) {
    if (const char *e = getenv("MULATION_PLUGIN")) {
        return e;
    }
    std::string dir = dirname_of(self);
    std::vector<std::string> cands;
    if (major > 0) {
        const std::string ver = "libmulation_plugin-" + std::to_string(major) + ".so";
        cands.push_back(ver);
        cands.push_back("../lib/" + ver);
        cands.push_back("../plugin/" + ver);
    }
    cands.push_back("libmulation_plugin.so");
    cands.push_back("../lib/libmulation_plugin.so");
    cands.push_back("../plugin/libmulation_plugin.so");
    for (const std::string &c : cands) {
        std::string p = join(dir, c);
        if (file_exists(p)) {
            return p;
        }
    }
    return join(dir, "libmulation_plugin.so");
}

std::string find_runtime(const std::string &self) {
    if (const char *e = getenv("MULATION_RUNTIME")) {
        return e;
    }
    std::string dir = dirname_of(self);
    const char *cands[] = {"libmulation_runtime.a", "../lib/libmulation_runtime.a"};
    for (const char *c : cands) {
        std::string p = join(dir, c);
        if (file_exists(p)) {
            return p;
        }
    }
    return join(dir, "libmulation_runtime.a");
}

int run_wrapper(const std::string &self, const std::string &compiler,
                std::vector<std::string> args) {
    std::string plugin = find_plugin(self, compiler_major(compiler));
    std::string runtime = find_runtime(self);
    bool compile_only = false;
    bool is_link = true;
    for (const auto &a : args) {
        if (a == "-c" || a == "-S" || a == "-E" || a == "-fsyntax-only") {
            compile_only = true;
            is_link = false;
        }
    }
    std::vector<std::string> cmd;
    cmd.push_back(compiler);
    cmd.push_back("-g");
    cmd.push_back("-fpass-plugin=" + plugin);
    cmd.insert(cmd.end(), args.begin(), args.end());
    if (is_link && !compile_only) {
        cmd.push_back(runtime);
        cmd.push_back("-Wl,--export-dynamic");
    }
    std::vector<char *> cargv;
    for (auto &a : cmd) {
        cargv.push_back(a.data());
    }
    cargv.push_back(nullptr);
    execvp(cargv[0], cargv.data());
    std::cerr << "mulation: failed to exec " << compiler << "\n";
    return 127;
}

bool looks_like_compiler(const std::string &s) {
    auto base = basename_of(s);
    return base == "c++" || base == "cc" || base == "clang" || base == "clang++" || base == "g++" ||
           base == "gcc";
}

std::string compiler_for(const std::string &alias) {
    if (alias == "c++" || alias == "clang++" || alias == "g++") {
        if (const char *e = getenv("CXX")) {
            return e;
        }
        return "clang++";
    }
    if (const char *e = getenv("CC")) {
        return e;
    }
    return "clang";
}

std::set<uint32_t> load_hitlog(const std::string &path) {
    std::set<uint32_t> ids;
    std::ifstream in(path);
    std::string line;
    while (std::getline(in, line)) {
        if (!line.empty()) {
            ids.insert(static_cast<uint32_t>(std::strtoul(line.c_str(), nullptr, 10)));
        }
    }
    return ids;
}

bool is_elf(const std::string &path) {
    std::ifstream in(path, std::ios::binary);
    char mag[4]{};
    in.read(mag, 4);
    return in && mag[0] == 0x7f && mag[1] == 'E' && mag[2] == 'L' && mag[3] == 'F';
}

std::vector<std::string> discover_ctest_binaries(const std::vector<std::string> &cmd) {
    std::vector<std::string> show = cmd;
    show.insert(show.begin() + 1, "--show-only=json-v1");
    std::string json;
    RunResult rr = run_command(show, {}, 60000, &json);
    if (rr.status != RunStatus::Pass) {
        return {};
    }
    return parse_ctest_command_paths(json);
}

} // namespace

int main(int argc, char **argv) {
    if (argc < 2) {
        std::cerr << usage_text(argv[0]);
        return 2;
    }

    std::string self = executable_path(argv[0]);
    if (argc >= 2 && looks_like_compiler(argv[1])) {
        std::vector<std::string> rest;
        for (int i = 2; i < argc; ++i) {
            rest.emplace_back(argv[i]);
        }
        return run_wrapper(self, compiler_for(argv[1]), rest);
    }

    ParseResult parsed = parse_args(argc, argv);
    if (parsed.kind == ParseKind::Help || parsed.kind == ParseKind::Version) {
        std::cout << parsed.message;
        return 0;
    }
    if (parsed.kind == ParseKind::Error) {
        std::cerr << parsed.message;
        return 2;
    }
    Options opt = std::move(parsed.options);
    if (opt.cmd.empty()) {
        std::cerr << usage_text(argv[0]);
        return 2;
    }

    {
        std::string tf_err;
        if (!apply_test_filter(opt, &tf_err)) {
            std::cerr << "mulation: " << tf_err << "\n";
            return 2;
        }
    }

    std::vector<std::string> elfs;
    std::vector<std::vector<Mutant>> groups;
    std::set<std::string> seen_elf;
    auto add_elf = [&](const std::string &p) {
        if (!is_elf(p) || !seen_elf.insert(p).second) {
            return;
        }
        elfs.push_back(p);
    };
    add_elf(opt.cmd[0]);
    if (basename_of(opt.cmd[0]) == "ctest") {
        for (const auto &p : discover_ctest_binaries(opt.cmd)) {
            add_elf(p);
        }
    }
    for (const auto &b : opt.binaries) {
        add_elf(b);
    }
    if (!opt.discover_cmd.empty()) {
        std::string out;
        RunResult dr = run_command({"sh", "-c", opt.discover_cmd}, {}, 60000, &out);
        if (dr.status != RunStatus::Pass) {
            std::cerr << "mulation: --discover-cmd failed (exit " << dr.exit_code << ")\n";
            return 2;
        }
        for (const auto &p : parse_discover_cmd_paths(out)) {
            add_elf(p);
        }
    }
    // Walk a snapshot: discovering linked libs may append more ELF paths.
    for (std::size_t i = 0; i < elfs.size(); ++i) {
        for (const auto &p : discover_linked_mutant_elfs(elfs[i])) {
            add_elf(p);
        }
    }
    for (const auto &p : elfs) {
        groups.push_back(read_elf_catalog(p));
    }
    if (!opt.catalog_dir.empty()) {
        groups.push_back(read_catalog_dir(opt.catalog_dir));
    } else if (const char *e = getenv("MULATION_CATALOG_DIR")) {
        groups.push_back(read_catalog_dir(e));
    }

    std::vector<Mutant> mutants = merge_mutants(std::move(groups));
    if (mutants.empty()) {
        std::cerr << "mulation: no mutants found. Rebuild the SUT with:\n"
                  << "  CXX=\"" << self << " c++\"  (or -fpass-plugin=libmulation_plugin.so -g)\n"
                  << "and link libmulation_runtime.a\n";
        if (basename_of(opt.cmd[0]) == "ctest") {
            std::cerr
                << "For `mulation -- ctest`, test binaries are discovered via "
                   "`ctest --show-only=json-v1`; you can also pass --binary, --catalog-dir, or "
                   "--discover-cmd.\n";
        } else if (!is_elf(opt.cmd[0])) {
            std::cerr << "Command is not an ELF; pass --binary / --catalog-dir / --discover-cmd "
                         "so mutants can be found.\n";
        }
        return 2;
    }

    if (opt.git_diff) {
        std::vector<LineRange> ranges;
        std::string git_err;
        if (!git_diff_ranges(opt.git_base, ranges, &git_err)) {
            std::cerr << "mulation: " << git_err << "\n";
            return 2;
        }
        mutants = filter_by_diff(mutants, ranges);
        if (mutants.empty()) {
            std::cout << "mulation: no mutants on git diff vs " << opt.git_base
                      << "; nothing to prove.\n";
            if (!opt.json_out.empty()) {
                std::ofstream js(opt.json_out);
                js << "{\"killed\":0,\"survived\":0,\"timeout\":0,\"score\":100,\"survivors\":[]}"
                      "\n";
            }
            return 0;
        }
    }

    if (!opt.filter.empty() || !opt.exclude.empty() || !opt.kinds.empty() ||
        !opt.mutant_ids.empty()) {
        MutantFilter mf;
        mf.filter = opt.filter;
        mf.exclude = opt.exclude;
        mf.kinds = opt.kinds;
        mf.mutant_ids = opt.mutant_ids;
        mutants = filter_mutants(mutants, mf);
        if (mutants.empty()) {
            std::cout << "mulation: no mutants left after --filter/--exclude/--kinds/--mutant-id; "
                         "nothing to prove.\n";
            if (!opt.json_out.empty()) {
                std::ofstream js(opt.json_out);
                js << "{\"killed\":0,\"survived\":0,\"timeout\":0,\"score\":100,\"survivors\":[]}"
                      "\n";
            }
            return 0;
        }
    }

    auto run_env = [&](const std::map<std::string, std::string> &base_env, int to_ms) {
        std::map<std::string, std::string> env = base_env;
        if (!opt.test_filter.empty() &&
            (opt.resolved_framework == "custom" || opt.framework == "custom")) {
            env["MULATION_TEST_FILTER"] = opt.test_filter;
        }
        return run_command(opt.cmd, env, to_ms);
    };

    std::cout << "mulation: baseline (mutants off)...\n";
    RunResult base =
        run_env({{"MULATION_MUTANT", ""}}, opt.timeout_ms > 0 ? opt.timeout_ms : 600000);
    if (base.status != RunStatus::Pass) {
        std::cerr << "mulation: original suite is not green (exit " << base.exit_code
                  << "). Mutation is meaningless until tests pass.\n";
        return 1;
    }

    int timeout = opt.timeout_ms;
    if (timeout <= 0) {
        // Keep hangs from dominating wall time; 3x baseline is enough for gtest suites.
        timeout = std::max(1500, base.duration_ms * 3 + 500);
    }

    std::set<uint32_t> covered;
    if (!opt.no_coverage) {
        char tmp[] = "/tmp/mulation-hits-XXXXXX";
        int fd = mkstemp(tmp);
        if (fd >= 0) {
            close(fd);
            RunResult cov = run_env({{"MULATION_MUTANT", ""}, {"MULATION_HITLOG", tmp}}, timeout);
            if (cov.status != RunStatus::Pass) {
                std::cerr << "mulation: coverage baseline failed (exit " << cov.exit_code
                          << "); refusing a partial hit log.\n";
                unlink(tmp);
                return 1;
            }
            covered = load_hitlog(tmp);
            unlink(tmp);
            if (covered.empty()) {
                std::cerr
                    << "mulation: coverage hitlog is empty after a green run.\n"
                    << "  Likely the process skipped atexit (e.g. _exit / posix_exit) so "
                       "MULATION_HITLOG never flushed.\n"
                    << "  Fix the exit path, or pass --allow-empty-coverage to run every mutant, "
                       "or --no-coverage.\n";
                if (!opt.allow_empty_coverage) {
                    return 2;
                }
                std::cerr << "mulation: continuing with all mutants (--allow-empty-coverage).\n";
            }
        }
    }

    int killed = 0, survived = 0, timeout_n = 0;
    std::vector<Mutant> survivors;
    std::vector<Mutant> uncovered;
    std::vector<const Mutant *> todo;
    todo.reserve(mutants.size());

    std::cout << "mulation: " << mutants.size() << " mutants";
    if (!covered.empty()) {
        std::cout << ", " << covered.size() << " sites hit by tests";
    }
    const int jobs = std::max(1, opt.jobs);
    if (jobs > 1) {
        std::cout << ", jobs=" << jobs;
    }
    if (opt.max_survivors > 0) {
        std::cout << ", max-survivors=" << opt.max_survivors;
    }
    std::cout << "\n";

    for (const Mutant &m : mutants) {
        if (!opt.no_coverage && !covered.empty() && !covered.count(m.id)) {
            uncovered.push_back(m);
            continue;
        }
        todo.push_back(&m);
    }

    struct Outcome {
        size_t order = 0;
        const Mutant *m = nullptr;
        const char *cls = "survived";
        bool is_killed = false;
        bool is_timeout = false;
        bool is_survived = false;
        bool ran = false;
    };
    std::vector<Outcome> outcomes(todo.size());
    std::atomic<size_t> next{0};
    std::atomic<int> survivor_hits{0};
    std::atomic<bool> stop_scheduling{false};
    std::mutex print_mu;

    auto worker = [&]() {
        while (true) {
            if (opt.max_survivors > 0 && stop_scheduling.load()) {
                break;
            }
            size_t i = next.fetch_add(1);
            if (i >= todo.size()) {
                break;
            }
            if (opt.max_survivors > 0 && stop_scheduling.load()) {
                break;
            }
            const Mutant *m = todo[i];
            RunResult rr = run_env({{"MULATION_MUTANT", std::to_string(m->id)}}, timeout);
            Outcome o;
            o.order = i;
            o.m = m;
            o.ran = true;
            if (rr.status == RunStatus::Timeout) {
                o.cls = "timeout";
                o.is_timeout = true;
                o.is_killed = true;
            } else if (rr.status == RunStatus::Pass) {
                o.cls = "survived";
                o.is_survived = true;
                const int hit = survivor_hits.fetch_add(1) + 1;
                if (opt.max_survivors > 0 && hit >= opt.max_survivors) {
                    stop_scheduling.store(true);
                }
            } else {
                o.cls = "killed";
                o.is_killed = true;
            }
            outcomes[i] = o;
            std::lock_guard<std::mutex> lock(print_mu);
            std::cout << "  [" << (i + 1) << "/" << todo.size() << "] " << o.cls << "  " << m->file
                      << ":" << m->line << "  [" << m->kind << "] " << m->op << " -> " << m->mut
                      << "\n";
        }
    };

    if (jobs == 1 || todo.size() <= 1) {
        worker();
    } else {
        const size_t n = std::min(static_cast<size_t>(jobs), todo.size());
        std::vector<std::thread> pool;
        pool.reserve(n);
        for (size_t t = 0; t < n; ++t) {
            pool.emplace_back(worker);
        }
        for (auto &th : pool) {
            th.join();
        }
    }

    int ran_n = 0;
    for (const Outcome &o : outcomes) {
        if (!o.m || !o.ran) {
            continue;
        }
        ++ran_n;
        if (o.is_timeout) {
            ++timeout_n;
        }
        if (o.is_killed) {
            ++killed;
        }
        if (o.is_survived) {
            ++survived;
            survivors.push_back(*o.m);
        }
    }

    const bool truncated = opt.max_survivors > 0 && ran_n < static_cast<int>(todo.size());
    // Uncovered sites always count as survived; with --max-survivors they are still
    // listed but early-stop only applies to executed mutants.
    survived += static_cast<int>(uncovered.size());
    // Timeouts are reported but excluded from the score: hang-prone loop mutants
    // otherwise inflate "killed" without proving an assertion caught the fault.
    const int killed_scored = killed - timeout_n;
    const int denom = killed_scored + survived;
    const double score = denom == 0 ? 100.0 : (100.0 * killed_scored / denom);

    std::cout << "\nMulation report\n";
    std::cout << "  mutants:   " << mutants.size() << "\n";
    std::cout << "  killed:    " << killed_scored << "\n";
    std::cout << "  survived:  " << survived << "\n";
    std::cout << "  timeout:   " << timeout_n << " (excluded from score)\n";
    if (!uncovered.empty()) {
        std::cout << "  uncovered: " << uncovered.size() << " (counted as survived)\n";
    }
    if (truncated) {
        std::cout << "  ran:       " << ran_n << "/" << todo.size()
                  << " (stopped early via --max-survivors)\n";
    }
    std::cout << "  score:     " << score << "%\n";

    if (!survivors.empty() || !uncovered.empty()) {
        std::cout << "\nSurvived:\n";
        auto dump = [](const Mutant &m, const char *tag) {
            std::cout << "  " << m.file << ":" << m.line << ":" << m.col << "  [" << m.kind << "] `"
                      << m.op << "` -> `" << m.mut << "`";
            if (tag) {
                std::cout << "  " << tag;
            }
            std::cout << "\n";
        };
        for (const Mutant &m : survivors) {
            dump(m, nullptr);
        }
        for (const Mutant &m : uncovered) {
            dump(m, "[not covered]");
        }
    }

    auto emit_survivor_json = [&](std::ostream &js, const Mutant &m, bool &first) {
        if (!first) {
            js << ",";
        }
        first = false;
        js << "{\"id\":" << m.id << ",\"file\":\"" << json_escape(m.file)
           << "\",\"line\":" << m.line << ",\"kind\":\"" << json_escape(m.kind) << "\",\"op\":\""
           << json_escape(m.op) << "\",\"mut\":\"" << json_escape(m.mut) << "\"}";
    };

    if (!opt.json_out.empty()) {
        std::ofstream js(opt.json_out);
        js << "{\"killed\":" << killed_scored << ",\"survived\":" << survived
           << ",\"timeout\":" << timeout_n << ",\"score\":" << score;
        if (truncated) {
            js << ",\"truncated\":true,\"ran\":" << ran_n << ",\"scheduled\":" << todo.size();
        }
        js << ",\"survivors\":[";
        bool first = true;
        for (const Mutant &m : survivors) {
            emit_survivor_json(js, m, first);
        }
        for (const Mutant &m : uncovered) {
            emit_survivor_json(js, m, first);
        }
        js << "]}\n";
    }

    if (!opt.sarif_out.empty()) {
        char cwd_buf[4096];
        std::string cwd;
        if (getcwd(cwd_buf, sizeof(cwd_buf))) {
            cwd = cwd_buf;
            if (!cwd.empty() && cwd.back() != '/') {
                cwd.push_back('/');
            }
        }
        auto uri_for = [&](std::string path) {
            if (!cwd.empty() && path.rfind(cwd, 0) == 0) {
                path = path.substr(cwd.size());
            }
            return path;
        };
#ifndef MULATION_VERSION
#define MULATION_VERSION "0.0.6"
#endif
        std::ofstream sarif(opt.sarif_out);
        sarif << "{\"$schema\":\"https://json.schemastore.org/sarif-2.1.0.json\",";
        sarif << "\"version\":\"2.1.0\",\"runs\":[{";
        sarif << "\"tool\":{\"driver\":{";
        sarif << "\"name\":\"mulation\",\"version\":\"" << MULATION_VERSION << "\",";
        sarif << "\"informationUri\":\"https://github.com/YanChao1999/mulation-bot\",";
        sarif << "\"rules\":[{\"id\":\"survived-mutant\",";
        sarif << "\"shortDescription\":{\"text\":\"Surviving mutant\"},";
        sarif << "\"fullDescription\":{\"text\":\"A deliberate fault was not detected by the "
                 "test suite.\"},";
        sarif << "\"defaultConfiguration\":{\"level\":\"warning\"}}]}},\"results\":[";
        bool first = true;
        auto emit_sarif = [&](const Mutant &m, const char *extra) {
            if (!first) {
                sarif << ",";
            }
            first = false;
            std::string msg = "[" + m.kind + "] `" + m.op + "` -> `" + m.mut + "`";
            if (extra) {
                msg += " ";
                msg += extra;
            }
            sarif << "{\"ruleId\":\"survived-mutant\",\"level\":\"warning\",";
            sarif << "\"message\":{\"text\":\"" << json_escape(msg) << "\"},";
            sarif << "\"locations\":[{\"physicalLocation\":{";
            sarif << "\"artifactLocation\":{\"uri\":\"" << json_escape(uri_for(m.file)) << "\"},";
            sarif << "\"region\":{\"startLine\":" << (m.line ? m.line : 1);
            if (m.col > 0) {
                sarif << ",\"startColumn\":" << m.col;
            }
            sarif << "}}}]}";
        };
        for (const Mutant &m : survivors) {
            emit_sarif(m, nullptr);
        }
        for (const Mutant &m : uncovered) {
            emit_sarif(m, "[not covered]");
        }
        sarif << "],\"columnKind\":\"utf16CodeUnits\"}]}\n";
    }

    if (opt.min_score_set && score + 1e-9 < opt.min_score) {
        std::cerr << "mulation: score " << score << "% is below --min-score " << opt.min_score
                  << "\n";
        return 1;
    }
    return 0;
}
