"""Compile the production filename/path helpers without archive decoder dependencies.

Usage: python tools/test_archive_paths.py --compiler /path/to/clang++
Zig is also accepted. This checks portable helpers, not the full iOS decoder.
"""
import argparse
from pathlib import Path
import subprocess
import sys
import tempfile


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--compiler", required=True)
    args = parser.parse_args()
    root = Path(__file__).resolve().parents[1]
    source = (root / "NeiroApp/NativeArchive/NeiroArchive.cpp").read_text(encoding="utf-8")
    helpers = source[source.index("bool validUTF8("):source.index("void countEntry(")]
    encoder = source[source.index("std::string wideToUTF8("):source.index("struct RarCallback")]
    harness = r'''
#include <algorithm>
#include <cctype>
#include <cstdint>
#include <stdexcept>
#include <string>
#include <vector>
#include <iostream>
enum { NEIRO_ARCHIVE_UNSAFE_PATH = 1, NEIRO_ARCHIVE_LIMIT = 2, NEIRO_ARCHIVE_EVENT_DIAGNOSTIC = 3 };
struct Failure : std::runtime_error {
    int status;
    Failure(int status, const std::string &message) : std::runtime_error(message), status(status) {}
};
struct NeiroArchiveJob {
    struct { size_t maximum_path_bytes = 8192; uint32_t maximum_path_components = 128; } limits;
    std::vector<std::string> diagnostics;
};
void emit(NeiroArchiveJob &job, int, const std::string &path, const std::string &) { job.diagnostics.push_back(path); }
''' + helpers + encoder + r'''
int main() {
    NeiroArchiveJob job;
    unsigned checks = 0;
    auto require = [&](bool result) { ++checks; if (!result) throw std::runtime_error("Check " + std::to_string(checks) + " failed"); };
    require(wideToUTF8(L"字幕/星.lrc") == "字幕/星.lrc");
    require(wideToUTF8(L"Café.lrc") == "Café.lrc");
    require(validUTF8(wideToUTF8(L"耳かき/01.srt")));
    if (sizeof(wchar_t) >= 4) {
        wchar_t supplementary[] = {static_cast<wchar_t>(0x1f31f), 0};
        require(wideToUTF8(supplementary) == "\xf0\x9f\x8c\x9f");
    }
    require(safePath(job, "RJ123456/字幕/星.lrc", "", false) == "RJ123456/字幕/星.lrc");
    require(job.diagnostics.empty());
    require(safePath(job, std::string("RJ123456/bad") + char(0xff) + ".lrc", "", false) == "RJ123456/bad~FF.lrc");
    require(safePath(job, std::string("RJ123456/control") + char(1) + ".lrc", "", false) == "RJ123456/control~01.lrc");
    require(safePath(job, "RJ123456/colon:name.lrc", "", false) == "RJ123456/colon_name.lrc");
    require(job.diagnostics.size() == 3);
    for (const auto &path : {"../escape.lrc", "/absolute.lrc", "C:\\escape.lrc", "one/../escape.lrc", "one//two.lrc", "one/./two.lrc"}) {
        bool rejected = false;
        try { safePath(job, path, "", false); }
        catch (const Failure &error) { rejected = error.status == NEIRO_ARCHIVE_UNSAFE_PATH; }
        require(rejected);
    }
    job.limits.maximum_path_components = 2;
    bool depthRejected = false;
    try { safePath(job, "01.lrc", "outer.zip/disc", false); }
    catch (const Failure &error) { depthRejected = error.status == NEIRO_ARCHIVE_LIMIT; }
    require(depthRejected);
    std::cout << checks << " production archive path/Unicode checks passed; full decoder not tested.\n";
}
'''
    with tempfile.TemporaryDirectory(prefix="neiro-archive-paths-") as directory:
        directory = Path(directory)
        cpp = directory / "archive_paths.cpp"
        executable = directory / ("archive_paths.exe" if __import__("os").name == "nt" else "archive_paths")
        cpp.write_text(harness, encoding="utf-8")
        command = [args.compiler]
        if Path(args.compiler).stem.lower() == "zig":
            command.append("c++")
        if sys.platform == "darwin":
            sdk = Path(subprocess.check_output(
                ["xcrun", "--sdk", "macosx", "--show-sdk-path"], text=True).strip())
            command += ["-isysroot", str(sdk)]
            headers = sdk / "usr/include/c++/v1"
            if headers.is_dir():
                command += ["-isystem", str(headers)]
        result = subprocess.run(command + ["-std=c++17", "-Wall", "-Wextra", "-Werror", str(cpp), "-o", str(executable)],
                                stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        log = root / "build/archive-path-check/compiler.log"
        log.parent.mkdir(parents=True, exist_ok=True)
        log.write_bytes(result.stdout)
        if result.stdout:
            print(f"Compiler diagnostics saved to {log}")
        if result.returncode:
            print(result.stdout.decode("utf-8", errors="replace")[-8000:])
            raise subprocess.CalledProcessError(result.returncode, command)
        subprocess.run([str(executable)], check=True)


if __name__ == "__main__":
    main()
