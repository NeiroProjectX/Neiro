#include "NeiroArchive.h"
#include <archive.h>
#include <archive_entry.h>
#include <chrono>
#include <filesystem>
#include <cstdlib>
#include <fstream>
#include <iostream>
#include <locale.h>
#include <limits>
#include <map>
#include <memory>
#include <set>
#include <stdexcept>
#include <string>
#include <vector>
#include <unistd.h>
#ifdef __APPLE__
#include <xlocale.h>
#endif

namespace fs = std::filesystem;
constexpr uint64_t MiB = 1024 * 1024;

static NeiroArchiveLimits limits() {
    return {4096 * MiB, 8 * MiB, 2048 * MiB, 32768 * MiB, 128 * MiB, 64 * MiB,
            8192 * MiB, 64 * MiB, 250000, 8, 32, 4096, 900};
}

static void require(bool condition, const std::string &message) {
    if (!condition) throw std::runtime_error(message);
}

static std::string readFile(const fs::path &path) {
    std::ifstream file(path, std::ios::binary);
    if (!file) throw std::runtime_error("Cannot read extracted fixture " + path.string());
    return {std::istreambuf_iterator<char>(file), std::istreambuf_iterator<char>()};
}

class SyntheticZIP {
    std::unique_ptr<struct archive, decltype(&archive_write_free)> writer{archive_write_new(), archive_write_free};
public:
    explicit SyntheticZIP(const fs::path &path) {
        require(bool(writer), "Cannot allocate synthetic ZIP writer");
        require(archive_write_set_format_zip(writer.get()) == ARCHIVE_OK, "Cannot select synthetic ZIP format");
        require(archive_write_set_format_option(writer.get(), "zip", "compression", "store") == ARCHIVE_OK,
                "Cannot select stored synthetic ZIP members");
        require(archive_write_open_filename(writer.get(), path.string().c_str()) == ARCHIVE_OK,
                "Cannot open synthetic ZIP output");
    }

    void add(const std::string &path, const std::string &contents, bool directory = false) {
        std::unique_ptr<struct archive_entry, decltype(&archive_entry_free)> entry(archive_entry_new(), archive_entry_free);
        require(bool(entry), "Cannot allocate synthetic ZIP entry");
        archive_entry_set_pathname(entry.get(), path.c_str());
        archive_entry_set_filetype(entry.get(), directory ? AE_IFDIR : AE_IFREG);
        archive_entry_set_perm(entry.get(), directory ? 0755 : 0600);
        archive_entry_set_size(entry.get(), contents.size());
        require(archive_write_header(writer.get(), entry.get()) == ARCHIVE_OK, "Cannot write synthetic ZIP header");
        if (!contents.empty())
            require(archive_write_data(writer.get(), contents.data(), contents.size()) == la_ssize_t(contents.size()),
                    "Cannot write synthetic ZIP payload");
        require(archive_write_finish_entry(writer.get()) == ARCHIVE_OK, "Cannot finish synthetic ZIP entry");
    }

    void close() { require(archive_write_close(writer.get()) == ARCHIVE_OK, "Cannot finish synthetic ZIP"); }
};

struct Observation {
    NeiroArchiveJob *job = nullptr;
    std::multimap<std::string, std::string> contents;
    std::set<std::string> outputPaths;
    std::vector<std::string> diagnostics;
    std::vector<std::string> memberPaths;
    std::vector<locale_t> entryLocales;
    std::string rejectedPathSuffix;
    uint64_t decoded = 0;
    uint64_t cancelAfter = 0;
    uint64_t peakMemory = 0;
    int status = -1;
    std::string error;
};

static int event(void *pointer, int kind, const char *path, const char *detail,
                  uint64_t bytes, uint32_t, uint64_t decoded) {
    auto &observation = *static_cast<Observation *>(pointer);
    observation.decoded = decoded;
    if (kind == NEIRO_ARCHIVE_EVENT_PATH) {
        observation.memberPaths.emplace_back(path);
        if (!observation.rejectedPathSuffix.empty() &&
            std::string(path).find(observation.rejectedPathSuffix) != std::string::npos)
            return NEIRO_ARCHIVE_UNSAFE_PATH;
    } else if (kind == NEIRO_ARCHIVE_EVENT_ENTRY) {
        observation.entryLocales.push_back(uselocale(nullptr));
        auto data = readFile(detail);
        require(data.size() == bytes, "Returned byte count differs from disk bytes");
        require(observation.outputPaths.insert(detail).second, "Logical duplicates reused a physical staging file");
        observation.contents.emplace(path, data);
    } else if (kind == NEIRO_ARCHIVE_EVENT_DIAGNOSTIC) {
        observation.diagnostics.emplace_back(std::string(path) + ": " + detail);
    }
    if (observation.cancelAfter && decoded >= observation.cancelAfter)
        neiro_archive_job_cancel(observation.job);
    return NEIRO_ARCHIVE_OK;
}

static Observation extract(const fs::path &fixtures, const fs::path &scratch,
                            const std::string &name, NeiroArchiveLimits config = limits(),
                            uint64_t cancelAfter = 0, bool cancelBefore = false,
                            std::string rejectedPathSuffix = {},
                            std::string passphrase = {}) {
    static unsigned counter = 0;
    fs::path directory = scratch / (std::to_string(::getpid()) + "-" + std::to_string(++counter));
    require(fs::create_directory(directory), "Fixture output directory already exists");
    std::unique_ptr<NeiroArchiveJob, decltype(&neiro_archive_job_destroy)> job(
        neiro_archive_job_create(config), neiro_archive_job_destroy);
    require(bool(job), "Could not create native archive job");
    if (!passphrase.empty()) neiro_archive_job_set_passphrase(job.get(), passphrase.c_str());
    Observation result;
    result.job = job.get();
    result.cancelAfter = cancelAfter;
    result.rejectedPathSuffix = std::move(rejectedPathSuffix);
    if (cancelBefore) neiro_archive_job_cancel(job.get());
    std::string source = (fixtures / name).string();
    std::string output = directory.string();
    result.status = neiro_archive_extract(job.get(), source.c_str(), output.c_str(), event, &result);
    result.error = neiro_archive_error(job.get());
    result.peakMemory = neiro_archive_peak_decoder_memory(job.get());
    require(result.peakMemory <= config.maximum_memory_bytes, "Decoder exceeded its allocation budget");
    if (result.status != NEIRO_ARCHIVE_OK)
        require(fs::is_empty(directory), "Failed extraction left staging files behind");
    result.job = nullptr;
    return result;
}

static const std::multimap<std::string, std::string> expected = {
    {"RJ01619315/mp3/01 星.lrc", "[00:00.00]星の声\n[00:03.20]おやすみ\n"},
    {"RJ123456/CD1/02 Rain.srt", "1\n00:00:01,000 --> 00:00:02,500\nRain\n"}
};
static const std::multimap<std::string, std::string> streamingExpected = {
    {"RJ01619315/mp3/01 合成中文.lrc", "[00:00.00]synthetic-only-A\n"},
    {"RJ01619315/mp3/02 合成テスト.srt", "1\n00:00:01,000 --> 00:00:02,000\nsynthetic-only-B\n"},
    {"RJ123456/CD1/03 中文テスト.vtt", "WEBVTT\n\n00:00:01.000 --> 00:00:02.000\nsynthetic-only-C\n"}
};

int main(int argc, char **argv) {
    if (argc != 3) { std::cerr << "Usage: neiro_archive_tests FIXTURES SCRATCH\n"; return 2; }
    fs::path fixtures = fs::absolute(argv[1]);
    fs::path scratch = fs::absolute(argv[2]);
    fs::create_directories(scratch);
    std::string pattern = (scratch / "run-XXXXXX").string();
    std::vector<char> temporary(pattern.begin(), pattern.end());
    temporary.push_back(0);
    char *runDirectory = ::mkdtemp(temporary.data());
    if (!runDirectory) { std::cerr << "Cannot create unique fixture run directory\n"; return 2; }
    scratch = runDirectory;
    unsigned failures = 0, passed = 0;
    const char *testFilter = std::getenv("NEIRO_ARCHIVE_TEST_FILTER");
    auto test = [&](const std::string &name, const auto &body) {
        if (testFilter && name.find(testFilter) == std::string::npos) return;
        try { body(); ++passed; std::cout << "PASS " << name << '\n'; }
        catch (const std::exception &error) { ++failures; std::cerr << "FAIL " << name << ": " << error.what() << '\n'; }
    };
    for (const auto &name : {"equivalent.zip", "equivalent-lzma2-solid.7z", "equivalent-rar4-solid.rar", "equivalent-rar5-solid.rar"}) {
        test(name, [&] {
            auto result = extract(fixtures, scratch, name);
            require(result.status == NEIRO_ARCHIVE_OK, result.error);
            require(result.contents == expected, "Paths or exact original subtitle bytes differ");
            require(result.diagnostics.empty(), "Unexpected skipped members");
            std::cout << "  peak decoder allocations=" << result.peakMemory << " bytes\n";
        });
    }
    test("filename repair preserves normal names and distinct colliding content", [&] {
        auto result = extract(fixtures, scratch, "filename-repair.zip");
        require(result.status == NEIRO_ARCHIVE_OK, result.error);
        const std::multimap<std::string, std::string> names = {
            {"RJ01619315/normal.lrc", "[00:01]normal"},
            {"RJ01619315/字幕/星.lrc", "[00:01]unicode"},
            {"RJ01619315/broken~FF.lrc", "[00:01]raw-name"},
            {"RJ01619315/broken~FF.lrc", "[00:01]literal-name"},
            {"RJ01619315/control~01.lrc", "[00:01]control"},
            {"RJ01619315/colon_name.lrc", "[00:01]colon"}
        };
        require(result.contents == names, "Filename repair changed content or lost a collision");
        require(!result.diagnostics.empty(), "Repaired filenames must produce diagnostics");
    });
    test("streaming UTF-8 Deflate preserves bytes and caller C locale", [&] {
        struct RestoreLocale {
            std::string value;
            ~RestoreLocale() { setlocale(LC_CTYPE, value.c_str()); }
        } restore{setlocale(LC_CTYPE, nullptr)};
        require(setlocale(LC_CTYPE, "C") != nullptr, "Cannot prepare the built-in C locale");
        const auto threadLocale = uselocale(nullptr);
        require(threadLocale != nullptr, "Cannot query caller thread locale");
        auto result = extract(fixtures, scratch, "streaming-utf8-descriptors.zip");
        require(result.status == NEIRO_ARCHIVE_OK, result.error);
        require(result.contents == streamingExpected, "Synthetic UTF-8 paths or exact bytes changed in C locale");
        require(result.diagnostics.empty(), "Streaming ZIP unexpectedly skipped members");
        require(std::string(setlocale(LC_CTYPE, nullptr)) == "C", "Decoder changed the process C locale");
        require(uselocale(nullptr) == threadLocale, "Decoder changed the caller thread locale");
        require(result.entryLocales.size() == streamingExpected.size(), "Missing entry locale observations");
        for (const auto entryLocale : result.entryLocales)
            require(entryLocale == threadLocale, "Decoder temporarily changed thread locale during callbacks");
    });
    for (const auto &name : {"unicode-collision.zip", "unicode-collision.7z"}) {
        test(std::string("preserve original Unicode spelling for path validation: ") + name, [&] {
            auto result = extract(fixtures, scratch, name);
            require(result.status == NEIRO_ARCHIVE_OK, result.error);
            const std::multimap<std::string, std::string> originalPaths = {
                {"Caf\xc3\xa9/01.lrc", "[00:00]one"},
                {"Cafe\xcc\x81/02.lrc", "[00:00]two"}
            };
            require(result.contents == originalPaths,
                    "Decoder normalized distinct archive spellings before the Swift path validator could inspect them");
        });
    }
    const std::vector<std::pair<std::string, int>> rejected = {
        {"encrypted.zip", NEIRO_ARCHIVE_ENCRYPTED}, {"encrypted.7z", NEIRO_ARCHIVE_ENCRYPTED},
        {"encrypted-headers.7z", NEIRO_ARCHIVE_ENCRYPTED}, {"encrypted.rar", NEIRO_ARCHIVE_ENCRYPTED},
        {"encrypted-headers.rar", NEIRO_ARCHIVE_ENCRYPTED}, {"split.zip", NEIRO_ARCHIVE_MULTIVOLUME},
        {"traversal.zip", NEIRO_ARCHIVE_UNSAFE_PATH}, {"absolute.zip", NEIRO_ARCHIVE_UNSAFE_PATH},
        {"drive-path.zip", NEIRO_ARCHIVE_UNSAFE_PATH}, {"symlink.zip", NEIRO_ARCHIVE_UNSAFE_PATH},
        {"bad-crc.zip", NEIRO_ARCHIVE_INVALID}, {"truncated.7z", NEIRO_ARCHIVE_INVALID},
        {"large-dictionary.7z", NEIRO_ARCHIVE_LIMIT}, {"large-dictionary.rar", NEIRO_ARCHIVE_LIMIT},
        {"unknown.bin", NEIRO_ARCHIVE_UNSUPPORTED}
    };
    for (const auto &testCase : rejected) {
        const auto &name = testCase.first;
        const auto status = testCase.second;
        test(name, [&] {
            auto result = extract(fixtures, scratch, name);
            require(result.status == status, "Expected status " + std::to_string(status) + ", got " +
                    std::to_string(result.status) + ": " + result.error);
        });
    }
    test("nested archive retains its scope", [&] {
        auto result = extract(fixtures, scratch, "nested.zip");
        require(result.status == NEIRO_ARCHIVE_OK, result.error);
        std::multimap<std::string, std::string> nested;
        for (const auto &[path, content] : expected) nested.emplace("RJ654321.7z/" + path, content);
        require(result.contents == nested, "Nested paths lost container scope or original bytes");
    });
    test("20000-plus subtitles retain logical aliases without overwriting physical output", [&] {
        const std::string content = "[00:00.00]Synthetic collection cue\n";
        auto result = extract(fixtures, scratch, "bulk-name-collisions.zip");
        require(result.status == NEIRO_ARCHIVE_OK, result.error);
        require(result.memberPaths.size() == 25024 && result.contents.size() == 20018,
                "Collection directories or subtitle files were dropped");
        require(result.outputPaths.size() == result.contents.size(), "Logical names overwrote physical outputs");
        auto found = result.contents.find("RJ10005000/04.lrc");
        require(found != result.contents.end() && found->second == content, "Last collection member did not survive");
        auto values = [&](const std::string &path) {
            std::vector<std::string> items;
            auto range = result.contents.equal_range(path);
            for (auto member = range.first; member != range.second; ++member) items.push_back(member->second);
            return items;
        };
        require(values("RJ777777/repeated.lrc") == std::vector<std::string>{
            "[00:01.00]Synthetic repeated A\n", "[00:01.00]Synthetic repeated A\n", "[00:01.00]Synthetic repeated B\n"},
            "Exact duplicate entries lost equal or distinct contents");
        require(values("same.zip/RJ888888/01.lrc") == std::vector<std::string>{
            "[00:01.00]Synthetic literal directory\n", "[00:01.00]Synthetic nested first\n", "[00:01.00]Synthetic nested second\n"},
            "Literal and duplicate nested scopes lost their original members");
        require(result.contents.count("RJ777777/Caf\xc3\xa9/01.lrc") == 1 &&
                result.contents.count("RJ777777/Cafe\xcc\x81/01.lrc") == 1 &&
                result.contents.count("RJ777777/Case/02.lrc") == 1 && result.contents.count("RJ777777/case/02.lrc") == 1,
                "Unicode or case spelling was rewritten");
        require(result.contents.count("RJ777777/Container.lrc") == 1 &&
                result.contents.count("RJ777777/Container.lrc/03.lrc") == 1,
                "A logical file/directory alias discarded subtitle data");
        require(result.contents.count("first.zip/RJ888888/01.lrc") == 1 &&
                result.contents.count("second.zip/RJ888888/01.lrc") == 1, "Distinct nested scopes were combined");
        auto restricted = limits();
        restricted.maximum_entries = 10000;
        require(extract(fixtures, scratch, "bulk-name-collisions.zip", restricted).status == NEIRO_ARCHIVE_LIMIT,
                "Configured entry limits must still stop extraction and remove partial output");
    });
    test("100000 subtitle members cross the ZIP64 entry-count boundary", [&] {
        constexpr unsigned count = 100000;
        const std::string name = "hundred-thousand-subtitles.zip";
        const std::string content = "[00:01.00]Synthetic ZIP64 collection cue\n";
        SyntheticZIP writer(scratch / name);
        writer.add("RJ10000000/", "", true);
        for (unsigned index = 0; index < count; ++index)
            writer.add("RJ10000000/" + std::to_string(index) + ".lrc", content);
        writer.close();
        require(readFile(scratch / name).find(std::string("PK\x06\x06", 4)) != std::string::npos,
                "The collection fixture must exercise a ZIP64 central directory");
        const auto started = std::chrono::steady_clock::now();
        auto result = extract(scratch, scratch, name);
        require(result.status == NEIRO_ARCHIVE_OK, result.error);
        require(result.memberPaths.size() == count + 1 && result.contents.size() == count,
                "The ZIP64 collection lost directory or subtitle entries");
        require(result.outputPaths.size() == count, "The ZIP64 collection reused a staging file");
        const auto last = result.contents.find("RJ10000000/99999.lrc");
        require(last != result.contents.end() && last->second == content,
                "The last ZIP64 subtitle did not retain its contents");
        const auto elapsed = std::chrono::duration<double>(std::chrono::steady_clock::now() - started).count();
        std::cout << "SUBTITLE_NATIVE_SCALE entries=" << result.memberPaths.size()
                  << " subtitles=" << result.contents.size() << " seconds=" << elapsed
                  << " peak_decoder_bytes=" << result.peakMemory << '\n';
    });
    test("nested containers use live staging space instead of subtitle output quota", [&] {
        const auto nestedBytes = readFile(fixtures / "equivalent-lzma2-solid.7z");
        SyntheticZIP writer(scratch / "two-nested-synthetic.zip");
        writer.add("first.7z", nestedBytes);
        writer.add("second.7z", nestedBytes);
        writer.close();
        uint64_t subtitles = 0;
        for (const auto &[path, contents] : expected) subtitles += contents.size();
        auto config = limits();
        config.maximum_output_bytes = 2 * subtitles;
        config.maximum_staging_bytes = 2 * nestedBytes.size() + subtitles;
        auto result = extract(scratch, scratch, "two-nested-synthetic.zip", config);
        require(result.status == NEIRO_ARCHIVE_OK && result.contents.size() == 4,
                "Nested staging was charged as subtitle output or not reclaimed: " + result.error);
        --config.maximum_staging_bytes;
        require(extract(scratch, scratch, "two-nested-synthetic.zip", config).status == NEIRO_ARCHIVE_LIMIT,
                "Live staging limit did not constrain the peak intermediate files");
    });
    test("container depth opens third layer by default and honors explicit limits", [&] {
        auto result = extract(fixtures, scratch, "third-layer.zip");
        require(result.status == NEIRO_ARCHIVE_OK, result.error);
        std::multimap<std::string, std::string> nested;
        for (const auto &[path, content] : expected) nested.emplace("collection.zip/RJ654321.7z/" + path, content);
        require(result.contents == nested && result.diagnostics.empty(),
                "The default depth discarded third-layer subtitles or changed their paths/bytes");
        auto restricted = limits();
        restricted.maximum_container_depth = 2;
        auto skipped = extract(fixtures, scratch, "third-layer.zip", restricted);
        require(skipped.status == NEIRO_ARCHIVE_OK, skipped.error);
        require(skipped.contents.empty() && skipped.diagnostics.size() == 1 &&
                skipped.diagnostics.front().find("collection.zip/RJ654321.7z") != std::string::npos &&
                skipped.diagnostics.front().find("2 层") != std::string::npos,
                "An explicit two-layer limit must skip the third container with its configured limit");
    });
    test("container depth retains eighth layer and skips ninth with cumulative quotas", [&] {
        const std::string content = "[00:01.00]Synthetic depth boundary cue\n";
        std::string payload;
        uint64_t decodedThroughEighth = 0;
        for (unsigned depth = 9; depth > 0; --depth) {
            const std::string name = "depth-" + std::to_string(depth) + ".zip";
            SyntheticZIP writer(scratch / name);
            writer.add("cue.lrc", content);
            if (!payload.empty()) writer.add("depth-" + std::to_string(depth + 1) + ".zip", payload);
            writer.close();
            if (depth <= 8) decodedThroughEighth += content.size() + payload.size();
            payload = readFile(scratch / name);
        }
        std::multimap<std::string, std::string> retained;
        std::string prefix;
        for (unsigned depth = 1; depth <= 8; ++depth) {
            retained.emplace(prefix + "cue.lrc", content);
            if (depth < 8) prefix += "depth-" + std::to_string(depth + 1) + ".zip/";
        }
        auto result = extract(scratch, scratch, "depth-1.zip");
        require(result.status == NEIRO_ARCHIVE_OK, result.error);
        require(result.contents == retained && result.memberPaths.size() == 16,
                "The eighth layer was skipped or the ninth layer was opened");
        require(result.diagnostics.size() == 1 &&
                result.diagnostics.front().find(prefix + "depth-9.zip") != std::string::npos &&
                result.diagnostics.front().find("8 层") != std::string::npos,
                "The skipped ninth container must report the configured eight-layer limit");
        require(result.decoded == decodedThroughEighth, "Decoded payload accounting changed across nested layers");
        auto restricted = limits();
        restricted.maximum_decoded_bytes = decodedThroughEighth - 1;
        require(extract(scratch, scratch, "depth-1.zip", restricted).status == NEIRO_ARCHIVE_LIMIT,
                "Deeper containers must remain inside the cumulative decoded-byte budget");
    });
    test("empty ZIP is a valid empty archive", [&] {
        auto result = extract(fixtures, scratch, "empty.zip");
        require(result.status == NEIRO_ARCHIVE_OK && result.contents.empty(), result.error);
    });
    for (const auto &name : {"cancellation.zip", "cancellation-solid.7z", "cancellation-rar4-solid.rar", "cancellation-rar5-solid.rar"}) {
        test(std::string("large skipped media does not consume subtitle output quota ") + name, [&] {
            auto config = limits();
            config.maximum_output_bytes = 0;
            for (const auto &[path, contents] : expected) config.maximum_output_bytes += contents.size();
            config.maximum_staging_bytes = config.maximum_output_bytes;
            auto result = extract(fixtures, scratch, name, config);
            require(result.status == NEIRO_ARCHIVE_OK && result.contents == expected, result.error);
            require(result.decoded > 19 * MiB, "Skipped media was not actually decoded and verified");
        });
        test(std::string("cancel while decoding ") + name, [&] {
            auto result = extract(fixtures, scratch, name, limits(), MiB);
            require(result.status == NEIRO_ARCHIVE_CANCELLED, "Cancellation did not reach decoder: " + result.error);
            require(result.decoded >= MiB && result.decoded < 19 * MiB, "Decoder ignored cancellation until completion");
        });
        test(std::string("skipped members count toward quota ") + name, [&] {
            auto config = limits();
            config.maximum_decoded_bytes = MiB;
            auto result = extract(fixtures, scratch, name, config);
            require(result.status == NEIRO_ARCHIVE_LIMIT, "Skipped audio bypassed decoded-byte quota: " + result.error);
        });
    }
    test("cancel before starting", [&] {
        require(extract(fixtures, scratch, "equivalent.zip", limits(), 0, true).status == NEIRO_ARCHIVE_CANCELLED,
                "Cancelled task entered decoder");
    });
    test("path validator can reject after earlier output and cleanup is complete", [&] {
        auto result = extract(fixtures, scratch, "equivalent.zip", limits(), 0, false, "02 Rain.srt");
        require(result.status == NEIRO_ARCHIVE_UNSAFE_PATH, "Path callback rejection was ignored");
        require(result.memberPaths.size() == 2, "Member path events were not delivered");
    });
    test("input quota", [&] {
        auto config = limits(); config.maximum_input_bytes = 1;
        require(extract(fixtures, scratch, "equivalent.zip", config).status == NEIRO_ARCHIVE_LIMIT, "Input quota ignored");
    });
    test("entry quota shared by nested archives", [&] {
        auto config = limits(); config.maximum_entries = 2;
        require(extract(fixtures, scratch, "nested.zip", config).status == NEIRO_ARCHIVE_LIMIT, "Nested quota reset");
    });
    test("individual subtitle quota", [&] {
        auto config = limits(); config.maximum_subtitle_bytes = 8;
        require(extract(fixtures, scratch, "equivalent.zip", config).status == NEIRO_ARCHIVE_LIMIT, "Subtitle quota ignored");
    });
    test("aggregate output quota", [&] {
        auto config = limits(); config.maximum_output_bytes = 8;
        require(extract(fixtures, scratch, "equivalent.zip", config).status == NEIRO_ARCHIVE_LIMIT, "Output quota ignored");
    });
    test("free disk reserve is checked before retaining output", [&] {
        auto config = limits(); config.minimum_free_disk_bytes = std::numeric_limits<uint64_t>::max();
        auto result = extract(fixtures, scratch, "equivalent.zip", config);
        require(result.status == NEIRO_ARCHIVE_LIMIT, "Free disk reserve was ignored: " + result.error);
    });
    test("memory denied before allocation", [&] {
        auto config = limits(); config.maximum_memory_bytes = 16 * 1024;
        auto result = extract(fixtures, scratch, "equivalent-lzma2-solid.7z", config);
        require(result.status == NEIRO_ARCHIVE_LIMIT, "Memory quota ignored: " + result.error);
    });
    test("encrypted 7z data and headers unlock with correct passphrase and reject wrong passphrase", [&] {
        for (const auto &name : {"encrypted.7z", "encrypted-headers.7z"}) {
            auto unlocked = extract(fixtures, scratch, name, limits(), 0, false, {}, "fixture-only");
            require(unlocked.status == NEIRO_ARCHIVE_OK, std::string(name) + " failed with valid passphrase: " + unlocked.error);
            require(unlocked.contents == expected, std::string(name) + " unlocked content mismatch");
            auto wrong = extract(fixtures, scratch, name, limits(), 0, false, {}, "wrong-passphrase");
            require(wrong.status == NEIRO_ARCHIVE_ENCRYPTED, std::string(name) + " wrong passphrase status=" + std::to_string(wrong.status));
        }
    });
    test("local media mode extracts audio subtitles artwork skips non-media and survives zero-byte nested archive", [&] {
        const std::string zipName = "local-media-synthetic.zip";
        SyntheticZIP writer(scratch / zipName);
        writer.add("RJ01010101/", "", true);
        writer.add("RJ01010101/01_track.mp3", "ID3\x03\x00SYNTHETIC_AUDIO");
        writer.add("RJ01010101/01_track.lrc", "[00:00.00]line\n");
        writer.add("RJ01010101/02_script.txt", "[00:01.00]script\n");
        writer.add("RJ01010101/cover.png", "\x89PNG\r\n\x1a\n");
        writer.add("RJ01010101/notes.nfo", "ignored non-media metadata");
        writer.add("__MACOSX/._cover.png", "junk resource fork");
        writer.add("RJ01010101/empty_nested.zip", "");
        writer.close();

        fs::path directory = scratch / ("local-media-" + std::to_string(::getpid()));
        require(fs::create_directory(directory), "Cannot create local-media output dir");
        std::unique_ptr<NeiroArchiveJob, decltype(&neiro_archive_job_destroy)> job(
            neiro_archive_job_create(limits()), neiro_archive_job_destroy);
        require(bool(job), "Could not create local media archive job");
        neiro_archive_job_set_mode(job.get(), NEIRO_ARCHIVE_MODE_LOCAL_MEDIA);
        Observation result;
        result.job = job.get();
        result.status = neiro_archive_extract(job.get(), (scratch / zipName).string().c_str(),
                                              directory.string().c_str(), event, &result);
        result.error = neiro_archive_error(job.get());
        require(result.status == NEIRO_ARCHIVE_OK, "local media extract failed: " + result.error);
        require(result.contents.count("RJ01010101/01_track.mp3") == 1, "Audio entry missing");
        require(result.contents.count("RJ01010101/01_track.lrc") == 1, "Subtitle entry missing");
        require(result.contents.count("RJ01010101/02_script.txt") == 1, "TXT subtitle entry missing");
        require(result.contents.count("RJ01010101/cover.png") == 1, "Artwork entry missing");
        require(result.contents.count("RJ01010101/notes.nfo") == 0, "Non-media metadata should be skipped");
        require(result.contents.count("__MACOSX/._cover.png") == 0, "macOS junk entry should be skipped");
        require(!result.diagnostics.empty(), "Zero-byte nested container should emit a diagnostic instead of failing");

        fs::path cancelDir = scratch / ("local-media-cancel-" + std::to_string(::getpid()));
        require(fs::create_directory(cancelDir), "Cannot create cancel output dir");
        std::unique_ptr<NeiroArchiveJob, decltype(&neiro_archive_job_destroy)> cancelJob(
            neiro_archive_job_create(limits()), neiro_archive_job_destroy);
        neiro_archive_job_set_mode(cancelJob.get(), NEIRO_ARCHIVE_MODE_LOCAL_MEDIA);
        neiro_archive_job_cancel(cancelJob.get());
        Observation cancelled;
        cancelled.job = cancelJob.get();
        cancelled.status = neiro_archive_extract(cancelJob.get(), (scratch / zipName).string().c_str(),
                                                 cancelDir.string().c_str(), event, &cancelled);
        require(cancelled.status == NEIRO_ARCHIVE_CANCELLED, "Cancelled local media job must return CANCELLED");
        require(fs::is_empty(cancelDir), "Cancelled local media job left staging files behind");
    });
    std::cout << passed << " passed; " << failures << " failed\n";
    if (!passed && !failures) { std::cerr << "No archive tests matched the configured filter\n"; return 1; }
    return failures ? 1 : 0;
}
