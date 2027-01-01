#include "catalog.hpp"

#include <algorithm>
#include <cctype>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <dirent.h>
#include <elf.h>
#include <fstream>
#include <limits>
#include <set>
#include <sstream>
#include <unistd.h>
#include <vector>

std::string json_escape(const std::string &s) {
    std::string o;
    o.reserve(s.size() + 8);
    for (unsigned char c : s) {
        switch (c) {
        case '"':
            o += "\\\"";
            break;
        case '\\':
            o += "\\\\";
            break;
        case '\n':
            o += "\\n";
            break;
        case '\r':
            o += "\\r";
            break;
        case '\t':
            o += "\\t";
            break;
        default:
            if (c < 0x20) {
                o += "\\u00";
                const char *hex = "0123456789abcdef";
                o.push_back(hex[c >> 4]);
                o.push_back(hex[c & 0xf]);
            } else {
                o.push_back(static_cast<char>(c));
            }
        }
    }
    return o;
}

std::vector<std::string> parse_ctest_command_paths(const std::string &json) {
    std::vector<std::string> paths;
    const std::string key = "\"command\"";
    std::size_t pos = 0;
    while ((pos = json.find(key, pos)) != std::string::npos) {
        std::size_t i = pos + key.size();
        while (i < json.size() &&
               (std::isspace(static_cast<unsigned char>(json[i])) || json[i] == ':')) {
            ++i;
        }
        if (i >= json.size() || json[i] != '[') {
            pos = i;
            continue;
        }
        ++i;
        while (i < json.size() && json[i] != ']') {
            while (i < json.size() &&
                   (std::isspace(static_cast<unsigned char>(json[i])) || json[i] == ',')) {
                ++i;
            }
            if (i >= json.size() || json[i] == ']') {
                break;
            }
            if (json[i] != '"') {
                ++i;
                continue;
            }
            ++i;
            std::string val;
            while (i < json.size() && json[i] != '"') {
                if (json[i] == '\\' && i + 1 < json.size()) {
                    val.push_back(json[i + 1]);
                    i += 2;
                } else {
                    val.push_back(json[i++]);
                }
            }
            if (i < json.size() && json[i] == '"') {
                ++i;
            }
            if (!val.empty()) {
                paths.push_back(std::move(val));
            }
        }
        pos = i;
    }
    return paths;
}

static std::string json_string_field(const std::string &line, const char *key) {
    std::string pat = std::string("\"") + key + "\":\"";
    auto p = line.find(pat);
    if (p == std::string::npos) {
        return {};
    }
    p += pat.size();
    std::string out;
    while (p < line.size() && line[p] != '"') {
        if (line[p] == '\\' && p + 1 < line.size()) {
            char n = line[++p];
            if (n == 'n') {
                out += '\n';
            } else if (n == 't') {
                out += '\t';
            } else {
                out += n;
            }
        } else {
            out += line[p];
        }
        ++p;
    }
    return out;
}

static unsigned json_uint_field(const std::string &line, const char *key) {
    std::string pat = std::string("\"") + key + "\":";
    auto p = line.find(pat);
    if (p == std::string::npos) {
        return 0;
    }
    p += pat.size();
    return static_cast<unsigned>(std::strtoul(line.c_str() + p, nullptr, 10));
}

std::vector<Mutant> parse_ndjson(const std::string &text) {
    std::vector<Mutant> out;
    std::string line;
    std::istringstream in(text);
    while (std::getline(in, line)) {
        if (line.empty() || line[0] == '\0' || line[0] != '{') {
            continue;
        }
        Mutant m;
        m.id = json_uint_field(line, "id");
        m.file = json_string_field(line, "file");
        m.line = json_uint_field(line, "line");
        m.col = json_uint_field(line, "col");
        m.kind = json_string_field(line, "kind");
        m.op = json_string_field(line, "op");
        m.mut = json_string_field(line, "mut");
        if (m.id != 0 && !m.file.empty()) {
            out.push_back(std::move(m));
        }
    }
    return out;
}

static constexpr uint64_t kMaxElfBytes = 256ull * 1024 * 1024;
static constexpr std::size_t kMaxShnum = 4096;
static constexpr std::size_t kMaxPhnum = 256;
static constexpr uint64_t kMaxSectionBytes = 16ull * 1024 * 1024;
static constexpr uint64_t kMaxStrsz = 4ull * 1024 * 1024;
static constexpr std::size_t kMaxNeeded = 256;
static constexpr std::size_t kMaxNdjsonBytes = 8u * 1024 * 1024;
static constexpr std::size_t kMaxNdyn = 4096;

static bool elf_file_size(std::ifstream &in, uint64_t &sz) {
    const std::streampos cur = in.tellg();
    in.clear();
    in.seekg(0, std::ios::end);
    const std::streampos end = in.tellg();
    if (end < 0) {
        return false;
    }
    sz = static_cast<uint64_t>(end);
    if (sz > kMaxElfBytes) {
        return false;
    }
    if (cur >= 0) {
        in.seekg(cur);
    } else {
        in.clear();
        in.seekg(0);
    }
    return true;
}

static bool range_ok(uint64_t off, uint64_t len, uint64_t filesz) {
    return off <= filesz && len <= filesz - off;
}

static bool read_at(std::ifstream &in, uint64_t off, void *dst, uint64_t len, uint64_t filesz) {
    if (!range_ok(off, len, filesz)) {
        return false;
    }
    if (off > static_cast<uint64_t>(std::numeric_limits<std::streamoff>::max())) {
        return false;
    }
    in.clear();
    in.seekg(static_cast<std::streamoff>(off));
    if (!in) {
        return false;
    }
    if (len == 0) {
        return true;
    }
    in.read(static_cast<char *>(dst), static_cast<std::streamsize>(len));
    return static_cast<bool>(in) && static_cast<uint64_t>(in.gcount()) == len;
}

static bool section_name_eq(const std::string &shstr, uint32_t name_off, const char *want) {
    if (name_off >= shstr.size()) {
        return false;
    }
    const char *nm = shstr.c_str() + name_off;
    const std::size_t maxn = shstr.size() - name_off;
    for (std::size_t i = 0; i < maxn; ++i) {
        if (nm[i] != want[i]) {
            return false;
        }
        if (want[i] == '\0') {
            return true;
        }
    }
    return false;
}

static std::string read_file_capped(const std::string &path, std::size_t max_bytes) {
    std::ifstream in(path, std::ios::binary);
    if (!in) {
        return {};
    }
    in.seekg(0, std::ios::end);
    const std::streampos end = in.tellg();
    if (end < 0 || static_cast<uint64_t>(end) > max_bytes) {
        return {};
    }
    in.seekg(0);
    std::string out(static_cast<std::size_t>(end), '\0');
    if (!out.empty()) {
        in.read(out.data(), static_cast<std::streamsize>(out.size()));
        if (!in) {
            return {};
        }
    }
    return out;
}

template <typename Ehdr, typename Shdr>
static std::vector<Mutant> read_elf_catalog_typed(std::ifstream &in, const Ehdr &eh,
                                                  uint64_t filesz) {
    if (eh.e_shnum == 0 || eh.e_shnum > kMaxShnum || eh.e_shentsize != sizeof(Shdr) ||
        eh.e_shoff == 0 || eh.e_shstrndx >= eh.e_shnum) {
        return {};
    }
    const uint64_t table_bytes = static_cast<uint64_t>(eh.e_shnum) * sizeof(Shdr);
    std::vector<Shdr> sh(eh.e_shnum);
    if (!read_at(in, static_cast<uint64_t>(eh.e_shoff), sh.data(), table_bytes, filesz)) {
        return {};
    }
    const Shdr &strsh = sh[eh.e_shstrndx];
    if (strsh.sh_size == 0 || strsh.sh_size > kMaxSectionBytes) {
        return {};
    }
    std::string shstr(static_cast<std::size_t>(strsh.sh_size), '\0');
    if (!read_at(in, static_cast<uint64_t>(strsh.sh_offset), shstr.data(),
                 static_cast<uint64_t>(strsh.sh_size), filesz)) {
        return {};
    }

    std::string blob;
    for (const Shdr &s : sh) {
        if (!section_name_eq(shstr, s.sh_name, "mulation_mutants")) {
            continue;
        }
        if (s.sh_size == 0 || s.sh_size > kMaxSectionBytes) {
            continue;
        }
        if (blob.size() + static_cast<std::size_t>(s.sh_size) + 1 > kMaxNdjsonBytes) {
            return {};
        }
        std::string chunk(static_cast<std::size_t>(s.sh_size), '\0');
        if (!read_at(in, static_cast<uint64_t>(s.sh_offset), chunk.data(),
                     static_cast<uint64_t>(s.sh_size), filesz)) {
            return {};
        }
        blob += chunk;
        blob += '\n';
    }
    return parse_ndjson(blob);
}

std::vector<Mutant> read_elf_catalog(const std::string &binary) {
    std::ifstream in(binary, std::ios::binary);
    if (!in) {
        return {};
    }
    unsigned char ident[EI_NIDENT]{};
    in.read(reinterpret_cast<char *>(ident), EI_NIDENT);
    if (!in || ident[EI_MAG0] != ELFMAG0 || ident[EI_MAG1] != ELFMAG1 ||
        ident[EI_MAG2] != ELFMAG2 || ident[EI_MAG3] != ELFMAG3) {
        return {};
    }
    uint64_t filesz = 0;
    if (!elf_file_size(in, filesz) || filesz < sizeof(Elf32_Ehdr)) {
        return {};
    }
    in.seekg(0);
    if (ident[EI_CLASS] == ELFCLASS64) {
        Elf64_Ehdr eh{};
        if (filesz < sizeof(eh) || !read_at(in, 0, &eh, sizeof(eh), filesz)) {
            return {};
        }
        return read_elf_catalog_typed<Elf64_Ehdr, Elf64_Shdr>(in, eh, filesz);
    }
    if (ident[EI_CLASS] == ELFCLASS32) {
        Elf32_Ehdr eh{};
        if (!read_at(in, 0, &eh, sizeof(eh), filesz)) {
            return {};
        }
        return read_elf_catalog_typed<Elf32_Ehdr, Elf32_Shdr>(in, eh, filesz);
    }
    return {};
}

std::vector<Mutant> read_catalog_dir(const std::string &dir) {
    std::vector<Mutant> all;
    DIR *d = opendir(dir.c_str());
    if (!d) {
        return all;
    }
    while (dirent *ent = readdir(d)) {
        std::string n = ent->d_name;
        if (n.size() < 8 || n.substr(n.size() - 7) != ".ndjson") {
            continue;
        }
        auto part = parse_ndjson(read_file_capped(dir + "/" + n, kMaxNdjsonBytes));
        all.insert(all.end(), part.begin(), part.end());
    }
    closedir(d);
    return all;
}

std::vector<Mutant> merge_mutants(std::vector<std::vector<Mutant>> groups) {
    std::vector<Mutant> all;
    std::set<uint32_t> seen;
    for (auto &g : groups) {
        for (auto &m : g) {
            if (seen.insert(m.id).second) {
                all.push_back(std::move(m));
            }
        }
    }
    std::sort(all.begin(), all.end(), [](const Mutant &a, const Mutant &b) {
        if (a.file != b.file) {
            return a.file < b.file;
        }
        if (a.line != b.line) {
            return a.line < b.line;
        }
        return a.id < b.id;
    });
    return all;
}

namespace {

std::string dirname_of_path(std::string path) {
    auto slash = path.find_last_of('/');
    if (slash == std::string::npos) {
        return ".";
    }
    if (slash == 0) {
        return "/";
    }
    return path.substr(0, slash);
}

std::string expand_origin(std::string token, const std::string &origin) {
    const std::string key = "$ORIGIN";
    std::size_t pos = 0;
    while ((pos = token.find(key, pos)) != std::string::npos) {
        token.replace(pos, key.size(), origin);
        pos += origin.size();
    }
    return token;
}

bool soname_ok(const std::string &soname) {
    if (soname.empty() || soname.size() > 255 || soname == "." || soname == "..") {
        return false;
    }
    for (unsigned char c : soname) {
        if (!(std::isalnum(c) || c == '.' || c == '_' || c == '+' || c == '-')) {
            return false;
        }
    }
    return soname.find("..") == std::string::npos;
}

std::vector<std::string> split_colon(const std::string &s) {
    std::vector<std::string> out;
    std::string cur;
    for (char c : s) {
        if (c == ':') {
            if (!cur.empty()) {
                out.push_back(cur);
                cur.clear();
            }
            continue;
        }
        cur.push_back(c);
    }
    if (!cur.empty()) {
        out.push_back(cur);
    }
    return out;
}

template <typename Ehdr, typename Phdr, typename Dyn>
static bool read_dynamic_needed(std::ifstream &in, const Ehdr &eh, uint64_t filesz,
                                std::vector<std::string> &needed, std::string &runpath,
                                std::string &rpath) {
    if (eh.e_phoff == 0 || eh.e_phnum == 0 || eh.e_phnum > kMaxPhnum ||
        eh.e_phentsize != sizeof(Phdr)) {
        return false;
    }
    const uint64_t table_bytes = static_cast<uint64_t>(eh.e_phnum) * sizeof(Phdr);
    std::vector<Phdr> ph(eh.e_phnum);
    if (!read_at(in, static_cast<uint64_t>(eh.e_phoff), ph.data(), table_bytes, filesz)) {
        return false;
    }
    const Phdr *dynph = nullptr;
    for (const Phdr &p : ph) {
        if (p.p_type == PT_DYNAMIC) {
            dynph = &p;
            break;
        }
    }
    if (!dynph || dynph->p_filesz < sizeof(Dyn)) {
        return false;
    }
    const std::size_t ndyn = static_cast<std::size_t>(dynph->p_filesz / sizeof(Dyn));
    if (ndyn == 0 || ndyn > kMaxNdyn) {
        return false;
    }
    const uint64_t dyn_bytes = static_cast<uint64_t>(ndyn) * sizeof(Dyn);
    std::vector<Dyn> dyn(ndyn);
    if (!read_at(in, static_cast<uint64_t>(dynph->p_offset), dyn.data(), dyn_bytes, filesz)) {
        return false;
    }

    uint64_t strtab_vaddr = 0;
    uint64_t strsz = 0;
    std::vector<uint64_t> needed_offs;
    for (const Dyn &d : dyn) {
        if (d.d_tag == DT_NULL) {
            break;
        }
        if (d.d_tag == DT_STRTAB) {
            strtab_vaddr = static_cast<uint64_t>(d.d_un.d_ptr);
        } else if (d.d_tag == DT_STRSZ) {
            strsz = static_cast<uint64_t>(d.d_un.d_val);
        } else if (d.d_tag == DT_NEEDED) {
            if (needed_offs.size() >= kMaxNeeded) {
                return false;
            }
            needed_offs.push_back(static_cast<uint64_t>(d.d_un.d_val));
        }
    }
    if (strtab_vaddr == 0 || strsz == 0 || strsz > kMaxStrsz) {
        return false;
    }

    // Map virtual address of strtab to file offset via PT_LOAD.
    uint64_t strtab_off = 0;
    uint64_t load_remain = 0;
    bool mapped = false;
    for (const Phdr &p : ph) {
        if (p.p_type != PT_LOAD) {
            continue;
        }
        const uint64_t vaddr = static_cast<uint64_t>(p.p_vaddr);
        const uint64_t load_filesz = static_cast<uint64_t>(p.p_filesz);
        if (strtab_vaddr >= vaddr && (strtab_vaddr - vaddr) < load_filesz) {
            const uint64_t delta = strtab_vaddr - vaddr;
            strtab_off = static_cast<uint64_t>(p.p_offset) + delta;
            load_remain = load_filesz - delta;
            mapped = true;
            break;
        }
    }
    if (!mapped || strsz > load_remain || !range_ok(strtab_off, strsz, filesz)) {
        return false;
    }
    std::string strtab(static_cast<std::size_t>(strsz), '\0');
    if (!read_at(in, strtab_off, strtab.data(), strsz, filesz)) {
        return false;
    }

    auto at = [&](uint64_t off) -> std::string {
        if (off >= strtab.size()) {
            return {};
        }
        const char *start = strtab.c_str() + off;
        const std::size_t maxn = strtab.size() - static_cast<std::size_t>(off);
        std::size_t n = 0;
        while (n < maxn && start[n] != '\0') {
            ++n;
        }
        return std::string(start, n);
    };
    for (const Dyn &d : dyn) {
        if (d.d_tag == DT_NULL) {
            break;
        }
        if (d.d_tag == DT_RUNPATH) {
            runpath = at(static_cast<uint64_t>(d.d_un.d_val));
        } else if (d.d_tag == DT_RPATH) {
            rpath = at(static_cast<uint64_t>(d.d_un.d_val));
        }
    }
    for (uint64_t off : needed_offs) {
        std::string n = at(off);
        if (soname_ok(n)) {
            needed.push_back(std::move(n));
        }
    }
    return !needed.empty();
}

static std::string resolve_needed(const std::string &soname, const std::string &origin,
                                  const std::string &runpath, const std::string &rpath) {
    if (!soname_ok(soname)) {
        return {};
    }
    std::vector<std::string> dirs;
    dirs.push_back(origin);
    for (const std::string &tok : split_colon(runpath.empty() ? rpath : runpath)) {
        dirs.push_back(expand_origin(tok, origin));
    }
    for (const std::string &dir : dirs) {
        if (dir.empty()) {
            continue;
        }
        std::string cand = dir;
        if (cand.back() != '/') {
            cand.push_back('/');
        }
        cand += soname;
        if (access(cand.c_str(), F_OK) == 0) {
            return cand;
        }
    }
    return {};
}

} // namespace

std::vector<std::string> discover_linked_mutant_elfs(const std::string &binary) {
    std::vector<std::string> out;
    std::ifstream in(binary, std::ios::binary);
    if (!in) {
        return out;
    }
    unsigned char ident[EI_NIDENT]{};
    in.read(reinterpret_cast<char *>(ident), EI_NIDENT);
    if (!in || ident[EI_MAG0] != ELFMAG0 || ident[EI_MAG1] != ELFMAG1 ||
        ident[EI_MAG2] != ELFMAG2 || ident[EI_MAG3] != ELFMAG3) {
        return out;
    }
    uint64_t filesz = 0;
    if (!elf_file_size(in, filesz) || filesz < sizeof(Elf32_Ehdr)) {
        return out;
    }
    in.seekg(0);
    std::vector<std::string> needed;
    std::string runpath;
    std::string rpath;
    if (ident[EI_CLASS] == ELFCLASS64) {
        Elf64_Ehdr eh{};
        if (filesz < sizeof(eh) || !read_at(in, 0, &eh, sizeof(eh), filesz) ||
            !read_dynamic_needed<Elf64_Ehdr, Elf64_Phdr, Elf64_Dyn>(in, eh, filesz, needed, runpath,
                                                                    rpath)) {
            return out;
        }
    } else if (ident[EI_CLASS] == ELFCLASS32) {
        Elf32_Ehdr eh{};
        if (!read_at(in, 0, &eh, sizeof(eh), filesz) ||
            !read_dynamic_needed<Elf32_Ehdr, Elf32_Phdr, Elf32_Dyn>(in, eh, filesz, needed, runpath,
                                                                    rpath)) {
            return out;
        }
    } else {
        return out;
    }

    const std::string origin = dirname_of_path(binary);
    std::set<std::string> seen;
    for (const std::string &soname : needed) {
        std::string path = resolve_needed(soname, origin, runpath, rpath);
        if (path.empty() || !seen.insert(path).second) {
            continue;
        }
        if (!read_elf_catalog(path).empty()) {
            out.push_back(std::move(path));
        }
    }
    return out;
}

std::vector<std::string> parse_discover_cmd_paths(const std::string &stdout_text) {
    std::vector<std::string> out;
    std::istringstream in(stdout_text);
    std::string line;
    while (std::getline(in, line)) {
        while (!line.empty() &&
               (line.back() == '\r' || line.back() == ' ' || line.back() == '\t')) {
            line.pop_back();
        }
        std::size_t start = 0;
        while (start < line.size() && (line[start] == ' ' || line[start] == '\t')) {
            ++start;
        }
        if (start > 0) {
            line = line.substr(start);
        }
        if (line.empty() || line[0] == '#') {
            continue;
        }
        out.push_back(std::move(line));
    }
    return out;
}
