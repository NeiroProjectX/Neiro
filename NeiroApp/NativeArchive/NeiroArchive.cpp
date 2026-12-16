#include "NeiroArchive.h"
#include "NeiroArchiveMemory.h"
#include <archive.h>
#include <archive_entry.h>
#include "dll.hpp"

#include <algorithm>
#include <array>
#include <atomic>
#include <cerrno>
#include <cctype>
#include <chrono>
#include <cstddef>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fcntl.h>
#include <limits>
#include <memory>
#include <mutex>
#include <stdexcept>
#include <string>
#include <sys/stat.h>
#include <sys/statvfs.h>
#include <unistd.h>
#include <unordered_set>
#include <vector>

using Clock = std::chrono::steady_clock;

struct NeiroArchiveJob {
    explicit NeiroArchiveJob(NeiroArchiveLimits value) : limits(value) {}
    ~NeiroArchiveJob() {
        if (!passphrase.empty()) {
            volatile char *p = const_cast<volatile char *>(passphrase.data());
            for (size_t i = 0; i < passphrase.size(); ++i) p[i] = 0;
        }
    }
    NeiroArchiveLimits limits;
    int mode = NEIRO_ARCHIVE_MODE_SUBTITLES;
    std::string passphrase;
    std::atomic<bool> cancelled{false};
    std::atomic<bool> preserveOnCancel{false};
    bool started = false;
    int allocationFailure = 0;
    uint64_t memoryUsed = 0;
    uint64_t peakMemory = 0;
    uint64_t decoded = 0;
    uint64_t subtitleOutput = 0;
    uint64_t staged = 0;
    uint64_t availableDiskBytes = 0;
    uint64_t diskBytesSinceCheck = 0;
    size_t filesAtDiskCheck = 0;
    bool checkedDisk = false;
    uint64_t lastProgressBytes = 0;
    uint32_t entries = 0;
    Clock::time_point start;
    Clock::time_point lastProgress;
    std::string destination;
    std::string allowedVolumeDir;
    std::string currentPath;
    std::string error;
    std::string errorPath;
    std::vector<std::string> createdNames;
    std::vector<std::string> committedNames;
    NeiroArchiveEvent event = nullptr;
    void *context = nullptr;
    int directoryFD = -1;
};

namespace {
thread_local NeiroArchiveJob *allocationJob = nullptr;
std::timed_mutex decoderMutex; // UnRAR's upstream error state is process global.

struct alignas(std::max_align_t) Allocation {
    size_t size;
    NeiroArchiveJob *owner;
};

struct Failure : std::runtime_error {
    int status;
    Failure(int code, const std::string &message) : std::runtime_error(message), status(code) {}
};

void check(NeiroArchiveJob &job) {
    if (job.cancelled.load(std::memory_order_relaxed)) throw Failure(NEIRO_ARCHIVE_CANCELLED, "Import cancelled");
    if (job.allocationFailure == 1) throw Failure(NEIRO_ARCHIVE_LIMIT, "Decoder memory limit exceeded");
    if (job.allocationFailure == 2) throw Failure(NEIRO_ARCHIVE_LIMIT, "Compression dictionary limit exceeded");
    if (Clock::now() - job.start > std::chrono::seconds(job.limits.maximum_duration_seconds))
        throw Failure(NEIRO_ARCHIVE_LIMIT, "Archive processing time limit exceeded");
}

void emit(NeiroArchiveJob &job, int kind, const std::string &path,
          const std::string &detail = {}, uint64_t bytes = 0) {
    if (!job.event) return;
    int status = job.event(job.context, kind, path.c_str(), detail.c_str(), bytes, job.entries, job.decoded);
    if (status != NEIRO_ARCHIVE_OK)
        throw Failure(status, "Archive member was rejected by the import path validator");
}

void progress(NeiroArchiveJob &job, bool force = false) {
    auto now = Clock::now();
    if (force || job.decoded - job.lastProgressBytes >= 1024 * 1024 ||
        now - job.lastProgress >= std::chrono::milliseconds(100)) {
        emit(job, NEIRO_ARCHIVE_EVENT_PROGRESS, job.currentPath);
        job.lastProgress = now;
        job.lastProgressBytes = job.decoded;
    }
}

void charge(uint64_t &used, uint64_t amount, uint64_t maximum, const char *message) {
    if (used > maximum || amount > maximum - used) throw Failure(NEIRO_ARCHIVE_LIMIT, message);
    used += amount;
}

void requireDiskSpace(NeiroArchiveJob &job, size_t amount) {
    auto refresh = [&] {
        struct statvfs status{};
        if (::fstatvfs(job.directoryFD, &status) != 0)
            throw Failure(NEIRO_ARCHIVE_IO, "Cannot inspect archive staging disk capacity");
        uint64_t blockSize = status.f_frsize ? status.f_frsize : status.f_bsize;
        if (!blockSize || uint64_t(status.f_bavail) > std::numeric_limits<uint64_t>::max() / blockSize)
            throw Failure(NEIRO_ARCHIVE_IO, "Archive staging disk has invalid capacity information");
        job.availableDiskBytes = uint64_t(status.f_bavail) * blockSize;
        job.diskBytesSinceCheck = 0;
        job.filesAtDiskCheck = job.createdNames.size();
        job.checkedDisk = true;
    };
    // Small subtitles consume filesystem blocks too; periodically recheck file-count growth.
    if (!job.checkedDisk || job.diskBytesSinceCheck >= 2 * 1024 * 1024 ||
        job.createdNames.size() - job.filesAtDiskCheck >= 256) refresh();
    auto fits = [&] {
        return job.availableDiskBytes >= job.limits.minimum_free_disk_bytes &&
            uint64_t(amount) <= job.availableDiskBytes - job.limits.minimum_free_disk_bytes;
    };
    if (!fits()) refresh();
    if (!fits()) throw Failure(NEIRO_ARCHIVE_LIMIT, "Not enough free disk space for archive staging reserve");
    job.availableDiskBytes -= amount;
    job.diskBytesSinceCheck += amount;
}

std::string lowerExtension(const std::string &path) {
    auto slash = path.find_last_of('/');
    auto dot = path.find_last_of('.');
    if (dot == std::string::npos || (slash != std::string::npos && dot < slash)) return {};
    auto extension = path.substr(dot + 1);
    std::transform(extension.begin(), extension.end(), extension.begin(), [](unsigned char c) {
        return c >= 'A' && c <= 'Z' ? char(c + 'a' - 'A') : char(c);
    });
    return extension;
}

bool subtitleExtension(const std::string &extension) {
    return extension == "lrc" || extension == "srt" || extension == "vtt" || extension == "txt";
}

bool playableAudioExtension(const std::string &extension) {
    return extension == "mp3" || extension == "wav" || extension == "flac" || extension == "m4a" ||
           extension == "aac" || extension == "alac" || extension == "aiff" || extension == "aif";
}

bool unsupportedAudioExtension(const std::string &extension) {
    return extension == "ogg" || extension == "opus" || extension == "wma";
}

bool artworkExtension(const std::string &extension) {
    return extension == "jpg" || extension == "jpeg" || extension == "png" ||
           extension == "webp" || extension == "bmp";
}

bool isIgnoredArchiveJunkPath(const std::string &path) {
    size_t begin = 0;
    while (begin < path.size()) {
        auto end = path.find('/', begin);
        if (end == std::string::npos) end = path.size();
        auto component = path.substr(begin, end - begin);
        if (component == "__MACOSX" || component == ".DS_Store" ||
            component == "Thumbs.db" || component == "desktop.ini" ||
            (component.size() >= 2 && component[0] == '.' && component[1] == '_')) {
            return true;
        }
        begin = end + 1;
    }
    return false;
}

bool archiveExtension(const std::string &extension, bool localMediaMode = false) {
    if (extension == "zip" || extension == "7z" || extension == "rar") return true;
    if (!localMediaMode) return false;
    return extension == "tar" || extension == "gz" || extension == "tgz" ||
           extension == "xz" || extension == "txz" || extension == "lzma" ||
           extension == "lzh" || extension == "lha" || extension == "cab" ||
           extension == "iso" || extension == "cbz" || extension == "cbr" ||
           extension == "cb7" || extension == "zipx";
}

enum class Format { unknown, zip, sevenZip, rar, splitZip, libarchiveGeneric };

Format signature(const unsigned char *bytes, size_t size) {
    if (size >= 4 && bytes[0] == 'P' && bytes[1] == 'K') {
        if ((bytes[2] == 3 && bytes[3] == 4) || (bytes[2] == 5 && bytes[3] == 6)) return Format::zip;
        if (bytes[2] == 7 && bytes[3] == 8) return Format::splitZip;
    }
    static const unsigned char seven[] = {'7', 'z', 0xbc, 0xaf, 0x27, 0x1c};
    static const unsigned char rar[] = {'R', 'a', 'r', '!', 0x1a, 0x07};
    if (size >= sizeof(seven) && std::memcmp(bytes, seven, sizeof(seven)) == 0) return Format::sevenZip;
    if (size >= 7 && std::memcmp(bytes, rar, sizeof(rar)) == 0 &&
        (bytes[6] == 0 || (size >= 8 && bytes[6] == 1 && bytes[7] == 0))) return Format::rar;
    return Format::unknown;
}

Format prefixSignature(const unsigned char *bytes, size_t size, bool localMediaMode) {
    Format base = signature(bytes, size);
    if (base != Format::unknown) return base;
    if (!localMediaMode) return Format::unknown;
    if (size >= 2 && bytes[0] == 0x1f && bytes[1] == 0x8b) return Format::libarchiveGeneric; // gzip
    if (size >= 6 && bytes[0] == 0xfd && bytes[1] == 0x37 && bytes[2] == 0x7a &&
        bytes[3] == 0x58 && bytes[4] == 0x5a && bytes[5] == 0x00) return Format::libarchiveGeneric; // xz
    if (size >= 4 && bytes[0] == 'M' && bytes[1] == 'S' && bytes[2] == 'C' && bytes[3] == 'F') return Format::libarchiveGeneric; // cab
    if (size >= 7 && bytes[2] == '-' && bytes[3] == 'l' && (bytes[4] == 'h' || bytes[4] == 'z') && bytes[6] == '-') return Format::libarchiveGeneric; // lha/lzh
    return Format::unknown;
}

Format detectLocalMediaFormat(const unsigned char *bytes, size_t size, int fd, const std::string &extension, bool allowExtensionFallback) {
    Format prefixed = prefixSignature(bytes, size, true);
    if (prefixed != Format::unknown) return prefixed;
    std::array<unsigned char, 5> ustar{};
    if (::pread(fd, ustar.data(), ustar.size(), 257) == 5 && std::memcmp(ustar.data(), "ustar", 5) == 0)
        return Format::libarchiveGeneric;
    std::array<unsigned char, 5> iso{};
    if (::pread(fd, iso.data(), iso.size(), 32769) == 5 && std::memcmp(iso.data(), "CD001", 5) == 0)
        return Format::libarchiveGeneric;
    if (allowExtensionFallback &&
        (extension == "tar" || extension == "gz" || extension == "tgz" ||
         extension == "xz" || extension == "txz" || extension == "lzma" ||
         extension == "lzh" || extension == "lha" || extension == "cab" || extension == "iso"))
        return Format::libarchiveGeneric;
    return Format::unknown;
}

std::string parentDirectoryOf(const std::string &path) {
    auto slash = path.find_last_of('/');
    if (slash == std::string::npos) return {};
    return path.substr(0, slash);
}

std::string baseNameOf(const std::string &path) {
    auto slash = path.find_last_of('/');
    if (slash == std::string::npos) return path;
    return path.substr(slash + 1);
}

bool validUTF8(const std::string &text) {
    for (size_t i = 0; i < text.size();) {
        unsigned char first = text[i++];
        if (first < 0x80) {
            if (first < 0x20 || first == 0x7f) return false;
            continue;
        }
        uint32_t value;
        size_t count;
        uint32_t minimum;
        if ((first & 0xe0) == 0xc0) { value = first & 0x1f; count = 1; minimum = 0x80; }
        else if ((first & 0xf0) == 0xe0) { value = first & 0x0f; count = 2; minimum = 0x800; }
        else if ((first & 0xf8) == 0xf0) { value = first & 0x07; count = 3; minimum = 0x10000; }
        else return false;
        if (count > text.size() - i) return false;
        while (count--) {
            unsigned char next = text[i++];
            if ((next & 0xc0) != 0x80) return false;
            value = (value << 6) | (next & 0x3f);
        }
        if (value < minimum || value > 0x10ffff || (value >= 0xd800 && value <= 0xdfff)) return false;
    }
    return true;
}

// Escape undecodable bytes without guessing a legacy charset or changing valid Unicode.
std::string displayNameUTF8(const std::string &raw) {
    static const char hex[] = "0123456789ABCDEF";
    std::string result;
    for (size_t i = 0; i < raw.size();) {
        unsigned char first = raw[i];
        size_t count = first < 0x80 ? 1 : (first & 0xe0) == 0xc0 ? 2
            : (first & 0xf0) == 0xe0 ? 3 : (first & 0xf8) == 0xf0 ? 4 : 0;
        if (count && count <= raw.size() - i && validUTF8(raw.substr(i, count))) {
            result.append(raw, i, count);
            i += count;
        } else {
            result += '~';
            result += hex[first >> 4];
            result += hex[first & 15];
            ++i;
        }
    }
    return result;
}

std::string normalizeLocalMediaMemberPath(std::string raw, bool directory, bool &skipEntry) {
    skipEntry = false;
    std::replace(raw.begin(), raw.end(), '\\', '/');
    while (raw.size() >= 2 && raw[0] == '.' && raw[1] == '/') {
        raw.erase(0, 2);
    }
    if (directory) {
        while (!raw.empty() && raw.back() == '/') raw.pop_back();
    }
    if (raw.empty() || raw == ".") {
        if (directory) {
            skipEntry = true;
            return {};
        }
    }
    return raw;
}

std::string safePath(NeiroArchiveJob &job, std::string path, const std::string &prefix, bool directory) {
    std::replace(path.begin(), path.end(), '\\', '/');
    if (directory && !path.empty() && path.back() == '/') path.pop_back();
    if (path.empty() || path.front() == '/')
        throw Failure(NEIRO_ARCHIVE_UNSAFE_PATH, "Invalid or absolute archive member path");
    if (path.size() > job.limits.maximum_path_bytes)
        throw Failure(NEIRO_ARCHIVE_LIMIT, "Archive member path is too long");
    size_t begin = 0;
    uint32_t components = prefix.empty() ? 0 : 1 + uint32_t(std::count(prefix.begin(), prefix.end(), '/'));
    while (begin < path.size()) {
        auto end = path.find('/', begin);
        if (end == std::string::npos) end = path.size();
        auto component = path.substr(begin, end - begin);
        bool drive = component.size() >= 2 && component[1] == ':'
            && ((component[0] >= 'A' && component[0] <= 'Z') || (component[0] >= 'a' && component[0] <= 'z'));
        if (component.empty() || component == "." || component == ".." || drive)
            throw Failure(NEIRO_ARCHIVE_UNSAFE_PATH, "Unsafe archive member path component");
        if (++components > job.limits.maximum_path_components)
            throw Failure(NEIRO_ARCHIVE_LIMIT, "Archive directory depth limit exceeded");
        begin = end + 1;
    }
    if (path.back() == '/') throw Failure(NEIRO_ARCHIVE_UNSAFE_PATH, "Empty archive path component");
    auto repaired = displayNameUTF8(path);
    std::replace(repaired.begin(), repaired.end(), ':', '_');
    auto full = prefix.empty() ? repaired : prefix + "/" + repaired;
    if (full.size() > job.limits.maximum_path_bytes)
        throw Failure(NEIRO_ARCHIVE_LIMIT, "Archive member path is too long after name repair");
    if (repaired != path)
        emit(job, NEIRO_ARCHIVE_EVENT_DIAGNOSTIC, full, "Undecodable bytes or unsupported filename characters were escaped.");
    return full;
}

void countEntry(NeiroArchiveJob &job, const std::string &path, const std::string &scope, bool directory) {
    check(job);
    job.currentPath = path;
    if (job.entries >= job.limits.maximum_entries)
        throw Failure(NEIRO_ARCHIVE_LIMIT, "Archive directory/file entry count exceeds " + std::to_string(job.limits.maximum_entries));
    ++job.entries;
    emit(job, NEIRO_ARCHIVE_EVENT_PATH, path, scope, directory ? 1 : 0);
    progress(job);
}

struct FD {
    int value = -1;
    explicit FD(int fd = -1) : value(fd) {}
    ~FD() { if (value >= 0) ::close(value); }
    FD(const FD &) = delete;
    FD &operator=(const FD &) = delete;
};

struct PendingArchive {
    std::string diskPath;
    std::string relativePath;
    std::string diskName;
    uint64_t byteCount;
};

struct EntrySink {
    NeiroArchiveJob &job;
    std::string path;
    unsigned depth;
    std::vector<PendingArchive> &pending;
    FD file;
    std::string diskName;
    uint64_t bytes = 0;
    std::array<unsigned char, 8> prefix{};
    size_t prefixSize = 0;
    bool decided = false;
    bool retain = false;
    bool isUnsupportedAudio = false;
    bool isJunk = false;
    bool subtitle = false;
    bool container = false;
    bool tooDeep = false;

    EntrySink(NeiroArchiveJob &j, std::string p, unsigned d, std::vector<PendingArchive> &queue)
        : job(j), path(std::move(p)), depth(d), pending(queue) {}

    void decide() {
        if (decided) return;
        decided = true;
        if (job.mode == NEIRO_ARCHIVE_MODE_LOCAL_MEDIA && isIgnoredArchiveJunkPath(path)) {
            isJunk = true;
            return;
        }
        auto extension = lowerExtension(path);
        bool localMediaMode = job.mode == NEIRO_ARCHIVE_MODE_LOCAL_MEDIA;
        auto format = prefixSignature(prefix.data(), prefixSize, localMediaMode);
        bool extContainer = archiveExtension(extension, localMediaMode);
        container = format != Format::unknown || extContainer;
        subtitle = !container && subtitleExtension(extension);
        if (job.mode == NEIRO_ARCHIVE_MODE_LOCAL_MEDIA) {
            bool audio = !container && playableAudioExtension(extension);
            bool image = !container && artworkExtension(extension);
            isUnsupportedAudio = !container && unsupportedAudioExtension(extension);
            retain = !container && (audio || subtitle || image);
        } else {
            retain = subtitle;
        }
        tooDeep = container && depth >= job.limits.maximum_container_depth;
        if (tooDeep || (!retain && !container)) return;
        requireDiskSpace(job, 0);
        diskName = "member-" + std::to_string(job.createdNames.size() + 1);
        file.value = ::openat(job.directoryFD, diskName.c_str(), O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0600);
        if (file.value < 0) throw Failure(NEIRO_ARCHIVE_IO, "Cannot create archive staging file");
        job.createdNames.push_back(diskName);
    }

    void writeBytes(const unsigned char *data, size_t count) {
        if (file.value < 0) return;
        auto memberLimit = retain ? job.limits.maximum_subtitle_bytes : job.limits.maximum_input_bytes;
        if (bytes > memberLimit) throw Failure(NEIRO_ARCHIVE_LIMIT, retain ? "Archive member size limit exceeded" : "Nested archive size limit exceeded");
        if (retain)
            charge(job.subtitleOutput, count, job.limits.maximum_output_bytes, "Archive output limit exceeded");
        charge(job.staged, count, job.limits.maximum_staging_bytes, "Archive live staging byte limit exceeded");
        requireDiskSpace(job, count);
        while (count) {
            check(job);
            ssize_t written = ::write(file.value, data, count);
            if (written < 0 && errno == EINTR) continue;
            if (written <= 0) throw Failure(NEIRO_ARCHIVE_IO, "Cannot write archive staging file");
            data += written;
            count -= size_t(written);
        }
    }

    void append(const void *buffer, size_t count) {
        check(job);
        charge(job.decoded, count, job.limits.maximum_decoded_bytes, "Archive decoded byte limit exceeded");
        charge(bytes, count, job.limits.maximum_decoded_bytes, "Archive member size is invalid");
        auto data = static_cast<const unsigned char *>(buffer);
        if (!decided) {
            size_t take = std::min(count, prefix.size() - prefixSize);
            std::memcpy(prefix.data() + prefixSize, data, take);
            prefixSize += take;
            data += take;
            count -= take;
            if (prefixSize < prefix.size()) return;
            decide();
            writeBytes(prefix.data(), prefixSize);
        }
        writeBytes(data, count);
        progress(job);
    }

    void finish(uint64_t declaredSize, bool hasDeclaredSize = true) {
        check(job);
        if (hasDeclaredSize && bytes != declaredSize) throw Failure(NEIRO_ARCHIVE_INVALID, "Archive member size does not match its header");
        if (!decided) { decide(); writeBytes(prefix.data(), prefixSize); }
        if (file.value >= 0) {
            if (::close(file.value) != 0) { file.value = -1; throw Failure(NEIRO_ARCHIVE_IO, "Cannot close archive staging file"); }
            file.value = -1;
        }
        auto diskPath = job.destination + "/" + diskName;
        if (tooDeep) emit(job, NEIRO_ARCHIVE_EVENT_DIAGNOSTIC, path,
                          "已达到 " + std::to_string(job.limits.maximum_container_depth) + " 层压缩包上限，请单独导入这个内层压缩包。");
        else if (container) pending.push_back({diskPath, path, diskName, bytes});
        else if (retain) {
            emit(job, NEIRO_ARCHIVE_EVENT_ENTRY, path, diskPath, bytes);
            job.committedNames.push_back(diskName);
        } else if (job.mode == NEIRO_ARCHIVE_MODE_LOCAL_MEDIA) {
            if (isUnsupportedAudio) {
                emit(job, NEIRO_ARCHIVE_EVENT_DIAGNOSTIC, path, "__neiro_unsupported_audio__");
            } else if (isJunk) {
                emit(job, NEIRO_ARCHIVE_EVENT_DIAGNOSTIC, path, "__neiro_junk__");
            }
        } else emit(job, NEIRO_ARCHIVE_EVENT_DIAGNOSTIC, path, "未导入：此文件不是 LRC、SRT、VTT 或 TXT 字幕。");
    }
};

struct ArchiveInput {
    NeiroArchiveJob &job;
    FD file;
    std::array<unsigned char, 131072> buffer{};
    explicit ArchiveInput(NeiroArchiveJob &value, const std::string &path, bool allowEmpty = false)
        : job(value), file(::open(path.c_str(), O_RDONLY | O_NOFOLLOW)) {
        struct stat status{};
        if (file.value < 0 || ::fstat(file.value, &status) != 0 || !S_ISREG(status.st_mode))
            throw Failure(NEIRO_ARCHIVE_IO, "Cannot open a regular archive file");
        if (status.st_size <= 0) {
            if (allowEmpty) { empty = true; return; }
            throw Failure(NEIRO_ARCHIVE_INVALID, "Archive is empty");
        }
        if (uint64_t(status.st_size) > job.limits.maximum_input_bytes)
            throw Failure(NEIRO_ARCHIVE_LIMIT, "Archive input size limit exceeded");
    }
    bool empty = false;
};

la_ssize_t readInput(struct archive *archive, void *context, const void **buffer) {
    auto &input = *static_cast<ArchiveInput *>(context);
    if (neiro_archive_should_stop()) { archive_set_error(archive, ECANCELED, "Archive processing interrupted"); return -1; }
    ssize_t count;
    do { count = ::read(input.file.value, input.buffer.data(), input.buffer.size()); } while (count < 0 && errno == EINTR);
    if (count < 0) archive_set_error(archive, errno, "Cannot read archive input");
    *buffer = input.buffer.data();
    return count;
}

la_int64_t seekInput(struct archive *archive, void *context, la_int64_t offset, int whence) {
    auto &input = *static_cast<ArchiveInput *>(context);
    if (neiro_archive_should_stop()) { archive_set_error(archive, ECANCELED, "Archive processing interrupted"); return ARCHIVE_FATAL; }
    off_t result = ::lseek(input.file.value, offset, whence);
    if (result < 0) archive_set_error(archive, errno, "Cannot seek archive input");
    return result;
}

void archiveResult(NeiroArchiveJob &job, struct archive *archive, int result, bool encryptedArchiveContext = false) {
    check(job);
    if (result == ARCHIVE_OK || result == ARCHIVE_EOF) return;
    const char *detail = archive_error_string(archive);
    std::string message = detail ? detail : "Invalid archive data";
    std::string folded = message;
    std::transform(folded.begin(), folded.end(), folded.begin(), [](unsigned char c) { return char(std::tolower(c)); });
    int status = NEIRO_ARCHIVE_INVALID;
    if (folded.find("unsupported") != std::string::npos || folded.find("not supported") != std::string::npos) {
        status = NEIRO_ARCHIVE_UNSUPPORTED;
    } else if (folded.find("encrypt") != std::string::npos ||
               folded.find("password") != std::string::npos ||
               folded.find("passphrase") != std::string::npos) {
        status = NEIRO_ARCHIVE_ENCRYPTED;
    } else if (folded.find("truncated 7-zip") == std::string::npos &&
               encryptedArchiveContext && !job.passphrase.empty() &&
               archive_errno(archive) != ENOMEM && archive_errno(archive) != EIO) {
        status = NEIRO_ARCHIVE_ENCRYPTED;
    }
    throw Failure(status, message);
}

uint16_t le16(const unsigned char *p) { return uint16_t(p[0]) | uint16_t(p[1]) << 8; }
uint32_t le32(const unsigned char *p) { return uint32_t(le16(p)) | uint32_t(le16(p + 2)) << 16; }

void validateSingleZip(ArchiveInput &input) {
    off_t length = ::lseek(input.file.value, 0, SEEK_END);
    if (length < 22) throw Failure(NEIRO_ARCHIVE_INVALID, "ZIP end record is missing");
    std::vector<unsigned char> tail(size_t(std::min<off_t>(length, 65557 + 20)));
    if (::lseek(input.file.value, length - off_t(tail.size()), SEEK_SET) < 0)
        throw Failure(NEIRO_ARCHIVE_IO, "Cannot inspect ZIP end record");
    size_t offset = 0;
    while (offset < tail.size()) {
        ssize_t count = ::read(input.file.value, tail.data() + offset, tail.size() - offset);
        if (count < 0 && errno == EINTR) continue;
        if (count <= 0) throw Failure(NEIRO_ARCHIVE_IO, "Cannot read ZIP end record");
        offset += size_t(count);
    }
    bool found = false;
    for (size_t pos = tail.size() - 22;; --pos) {
        const auto *p = tail.data() + pos;
        if (le32(p) == 0x06054b50 && pos + 22 + le16(p + 20) == tail.size()) {
            found = true;
            if (le16(p + 4) != 0 || le16(p + 6) != 0 || le16(p + 8) != le16(p + 10))
                throw Failure(NEIRO_ARCHIVE_MULTIVOLUME, "Split ZIP archives are not supported");
            if (pos >= 20 && le32(p - 20) == 0x07064b50 && (le32(p - 16) != 0 || le32(p - 4) != 1))
                throw Failure(NEIRO_ARCHIVE_MULTIVOLUME, "Split ZIP64 archives are not supported");
            break;
        }
        if (pos == 0) break;
    }
    if (!found) throw Failure(NEIRO_ARCHIVE_INVALID, "ZIP end record is missing or truncated");
    if (::lseek(input.file.value, 0, SEEK_SET) < 0) throw Failure(NEIRO_ARCHIVE_IO, "Cannot rewind ZIP archive");
}

void readLibarchive(ArchiveInput &input, Format format, const std::string &prefix, unsigned depth,
                    std::vector<PendingArchive> &pending) {
    auto &job = input.job;
    if (format == Format::zip) validateSingleZip(input);
    std::unique_ptr<struct archive, decltype(&archive_read_free)> reader(archive_read_new(), archive_read_free);
    if (!reader) { check(job); throw Failure(NEIRO_ARCHIVE_LIMIT, "Cannot allocate archive reader"); }
    struct archive *archive = reader.get();
    if (format == Format::libarchiveGeneric) {
        auto enableOptional = [&](int rc) {
            if (rc != ARCHIVE_OK && rc != ARCHIVE_WARN) archiveResult(job, archive, rc);
        };
        enableOptional(archive_read_support_filter_none(archive));
        enableOptional(archive_read_support_filter_gzip(archive));
        enableOptional(archive_read_support_filter_xz(archive));
        enableOptional(archive_read_support_filter_lzma(archive));
        enableOptional(archive_read_support_format_tar(archive));
        enableOptional(archive_read_support_format_lha(archive));
        enableOptional(archive_read_support_format_cab(archive));
        enableOptional(archive_read_support_format_iso9660(archive));
        enableOptional(archive_read_support_format_zip(archive));
        enableOptional(archive_read_support_format_7zip(archive));
    } else {
        archiveResult(job, archive, archive_read_support_filter_none(archive));
        archiveResult(job, archive, format == Format::zip ? archive_read_support_format_zip(archive) : archive_read_support_format_7zip(archive));
    }
    archiveResult(job, archive, archive_read_set_seek_callback(archive, seekInput));
    if (!job.passphrase.empty()) {
        archiveResult(job, archive, archive_read_add_passphrase(archive, job.passphrase.c_str()));
    }
    archiveResult(job, archive, archive_read_open(archive, &input, nullptr, readInput, nullptr));
    bool sawEncrypted = archive_read_has_encrypted_entries(archive) > 0;
    std::array<unsigned char, 65536> bytes{};
    for (;;) {
        check(job);
        struct archive_entry *entry = nullptr;
        int result = archive_read_next_header(archive, &entry);
        if (archive_read_has_encrypted_entries(archive) > 0 || (entry && archive_entry_is_encrypted(entry) == 1)) {
            sawEncrypted = true;
        }
        if (entry && archive_entry_is_encrypted(entry) == 1 && job.passphrase.empty())
            throw Failure(NEIRO_ARCHIVE_ENCRYPTED, "Password-protected archives are not supported");
        // Keep raw bytes only for the narrowly identified filename conversion failure.
        // Other archive errors still abort before any member data is processed.
        const char *errorDetail = archive_error_string(archive);
        bool nameWarning = entry &&
            ((result == ARCHIVE_WARN && archive_errno(archive) == EILSEQ) ||
             (errorDetail && std::strstr(errorDetail,
                                         "Pathname cannot be converted from UTF-8 to current locale")));
        if (!nameWarning) archiveResult(job, archive, result, sawEncrypted);
        if (result == ARCHIVE_EOF) break;
        auto type = archive_entry_filetype(entry);
        const char *name = archive_entry_pathname_utf8(entry);
        if (!name) name = archive_entry_pathname(entry);
        if (!name) throw Failure(NEIRO_ARCHIVE_INVALID, "Archive member has no readable filename");
        std::string memberName = name;
        if (job.mode == NEIRO_ARCHIVE_MODE_LOCAL_MEDIA) {
            bool skipEntry = false;
            memberName = normalizeLocalMediaMemberPath(std::move(memberName), type == AE_IFDIR, skipEntry);
            if (skipEntry) continue;
        }
        job.currentPath = prefix.empty() ? memberName : prefix + "/" + memberName;
        auto path = safePath(job, memberName, prefix, type == AE_IFDIR);
        countEntry(job, path, prefix, type == AE_IFDIR);
        if (archive_entry_symlink(entry) || archive_entry_hardlink(entry) || (type != AE_IFREG && type != AE_IFDIR))
            throw Failure(NEIRO_ARCHIVE_UNSAFE_PATH, "Archive links and special files are not supported");
        if (type == AE_IFDIR) {
            if (archive_entry_size(entry) != 0) throw Failure(NEIRO_ARCHIVE_INVALID, "Archive directory has a data payload");
            auto count = archive_read_data(archive, bytes.data(), bytes.size());
            if (count < 0) archiveResult(job, archive, int(count), sawEncrypted);
            if (count != 0) throw Failure(NEIRO_ARCHIVE_INVALID, "Archive directory has unexpected decoded data");
            continue;
        }
        bool hasSize = archive_entry_size_is_set(entry) != 0;
        la_int64_t declaredSize = hasSize ? archive_entry_size(entry) : 0;
        if (!hasSize && job.mode != NEIRO_ARCHIVE_MODE_LOCAL_MEDIA)
            throw Failure(NEIRO_ARCHIVE_INVALID, "Archive member has no valid size");
        if (declaredSize < 0)
            throw Failure(NEIRO_ARCHIVE_INVALID, "Archive member has no valid size");
        if (hasSize && uint64_t(declaredSize) > job.limits.maximum_decoded_bytes - job.decoded)
            throw Failure(NEIRO_ARCHIVE_LIMIT, "Archive decoded byte limit exceeded");
        EntrySink sink(job, path, depth, pending);
        for (;;) {
            check(job);
            la_ssize_t count = archive_read_data(archive, bytes.data(), bytes.size());
            if (count < 0) {
                if (archive_read_has_encrypted_entries(archive) > 0) sawEncrypted = true;
                archiveResult(job, archive, int(count), sawEncrypted);
            }
            if (count == 0) break;
            sink.append(bytes.data(), size_t(count));
        }
        sink.finish(uint64_t(declaredSize), hasSize);
    }
    if (job.passphrase.empty() && archive_read_has_encrypted_entries(archive) > 0)
        throw Failure(NEIRO_ARCHIVE_ENCRYPTED, "Password-protected archives are not supported");
    archiveResult(job, archive, archive_read_close(archive));
}

std::wstring utf8ToWide(const std::string &text) {
    std::wstring result;
    for (size_t i = 0; i < text.size();) {
        unsigned char first = text[i++];
        uint32_t value = first;
        unsigned count = 0;
        if (first >= 0xf0) { value &= 7; count = 3; }
        else if (first >= 0xe0) { value &= 15; count = 2; }
        else if (first >= 0xc0) { value &= 31; count = 1; }
        while (count-- && i < text.size()) value = value << 6 | (static_cast<unsigned char>(text[i++]) & 63);
        result.push_back(wchar_t(value));
    }
    return result;
}

std::string wideToUTF8(const wchar_t *text) {
    std::string result;
    for (; *text; ++text) {
        uint32_t value = uint32_t(*text);
        // Surrogates and out-of-range values become U+FFFD; the Swift layer sanitizes such names.
        if (value > 0x10ffff || (value >= 0xd800 && value <= 0xdfff)) {
            result.push_back(char(0xef));
            result.push_back(char(0xbf));
            result.push_back(char(0xbd));
            continue;
        }
        if (value < 0x80) result.push_back(char(value));
        else if (value < 0x800) { result.push_back(char(0xc0 | (value >> 6))); result.push_back(char(0x80 | (value & 63))); }
        else if (value < 0x10000) { result.push_back(char(0xe0 | (value >> 12))); result.push_back(char(0x80 | ((value >> 6) & 63))); result.push_back(char(0x80 | (value & 63))); }
        else { result.push_back(char(0xf0 | (value >> 18))); result.push_back(char(0x80 | ((value >> 12) & 63))); result.push_back(char(0x80 | ((value >> 6) & 63))); result.push_back(char(0x80 | (value & 63))); }
    }
    return result;
}

struct RarCallback {
    NeiroArchiveJob &job;
    EntrySink *sink = nullptr;
    bool allowMultiVolume = false;
    int volumeSwitches = 0;
    int passwordAttempts = 0;
    int callbackStatus = NEIRO_ARCHIVE_OK;
    std::string callbackError;
};

int rarCallback(UINT message, LPARAM userData, LPARAM data, LPARAM size) {
    auto &context = *reinterpret_cast<RarCallback *>(userData);
    try {
        check(context.job);
        switch (message) {
        case UCM_PROCESSDATA:
            if (!context.sink || size < 0) throw Failure(NEIRO_ARCHIVE_INVALID, "Unexpected RAR data callback");
            context.sink->append(reinterpret_cast<const void *>(data), size_t(size));
            return 1;
        case UCM_CHANGEVOLUME: case UCM_CHANGEVOLUMEW: {
            if (!context.allowMultiVolume) {
                throw Failure(NEIRO_ARCHIVE_MULTIVOLUME, "Split RAR archives are not supported");
            }
            std::string requestedPath;
            if (message == UCM_CHANGEVOLUMEW && data != 0) {
                requestedPath = wideToUTF8(reinterpret_cast<const wchar_t *>(data));
            } else if (message == UCM_CHANGEVOLUME && data != 0) {
                requestedPath = reinterpret_cast<const char *>(data);
            }
            std::string missingName = baseNameOf(requestedPath);
            if (size == RAR_VOL_NOTIFY) {
                // Allow switching only within the controlled multi-volume staging directory.
                if (missingName.empty() || missingName == "." || missingName == ".." ||
                    parentDirectoryOf(requestedPath) != context.job.allowedVolumeDir) {
                    throw Failure(NEIRO_ARCHIVE_UNSAFE_PATH, "RAR volume path escaped staging directory");
                }
                ++context.volumeSwitches;
                context.passwordAttempts = 0;
                return 1;
            }
            if (!missingName.empty()) {
                context.job.currentPath = missingName;
            }
            throw Failure(NEIRO_ARCHIVE_MULTIVOLUME, "Missing next RAR volume: " + missingName);
        }
        case UCM_NEEDPASSWORD:
            if (context.job.passphrase.empty() || context.passwordAttempts > 0 || size <= 0) {
                throw Failure(NEIRO_ARCHIVE_ENCRYPTED, "Password-protected RAR archives require passphrase");
            }
            ++context.passwordAttempts;
            {
                char *out = reinterpret_cast<char *>(data);
                size_t limit = size_t(size) - 1;
                size_t copyLen = std::min(context.job.passphrase.size(), limit);
                std::memcpy(out, context.job.passphrase.data(), copyLen);
                out[copyLen] = '\0';
            }
            return 1;
        case UCM_NEEDPASSWORDW:
            if (context.job.passphrase.empty() || context.passwordAttempts > 0 || size <= 0) {
                throw Failure(NEIRO_ARCHIVE_ENCRYPTED, "Password-protected RAR archives require passphrase");
            }
            ++context.passwordAttempts;
            {
                auto wide = utf8ToWide(context.job.passphrase);
                wchar_t *out = reinterpret_cast<wchar_t *>(data);
                size_t limit = size_t(size) - 1;
                size_t copyLen = std::min(wide.size(), limit);
                std::memcpy(out, wide.data(), copyLen * sizeof(wchar_t));
                out[copyLen] = L'\0';
            }
            return 1;
        case UCM_LARGEDICT:
            throw Failure(NEIRO_ARCHIVE_LIMIT, "RAR dictionary size limit exceeded");
        default: return 0;
        }
    } catch (const Failure &failure) {
        context.callbackStatus = failure.status;
        context.callbackError = failure.what();
        return -1;
    } catch (const std::bad_alloc &) {
        context.callbackStatus = NEIRO_ARCHIVE_LIMIT;
        context.callbackError = "RAR callback memory allocation failed";
        return -1;
    }
}

void rarResult(RarCallback &context, unsigned result, bool encryptedArchiveContext = false) {
    check(context.job);
    if (context.callbackStatus != NEIRO_ARCHIVE_OK) throw Failure(context.callbackStatus, context.callbackError);
    if (result == ERAR_SUCCESS || result == ERAR_END_ARCHIVE) return;
    int status = NEIRO_ARCHIVE_INVALID;
    if (result == ERAR_MISSING_PASSWORD || result == ERAR_BAD_PASSWORD ||
        (encryptedArchiveContext && !context.job.passphrase.empty() && result == ERAR_BAD_DATA)) status = NEIRO_ARCHIVE_ENCRYPTED;
    else if (result == ERAR_NO_MEMORY || result == ERAR_LARGE_DICT) status = NEIRO_ARCHIVE_LIMIT;
    else if (result == ERAR_UNKNOWN_FORMAT) status = NEIRO_ARCHIVE_UNSUPPORTED;
    else if (result == ERAR_EREFERENCE) status = NEIRO_ARCHIVE_UNSAFE_PATH;
    throw Failure(status, "RAR decoder error " + std::to_string(result));
}

void readRar(NeiroArchiveJob &job, const std::string &archivePath, const std::string &prefix,
             unsigned depth, std::vector<PendingArchive> &pending) {
    auto widePath = utf8ToWide(archivePath);
    bool allowMultiVolume = job.mode == NEIRO_ARCHIVE_MODE_LOCAL_MEDIA && depth == 1 && !job.allowedVolumeDir.empty();
    RarCallback context{job};
    context.allowMultiVolume = allowMultiVolume;
    RAROpenArchiveDataEx open{};
    open.ArcNameW = widePath.data();
    open.OpenMode = RAR_OM_EXTRACT;
    open.Callback = rarCallback;
    open.UserData = reinterpret_cast<LPARAM>(&context);
    context.passwordAttempts = 0;
    std::unique_ptr<void, decltype(&RARCloseArchive)> handle(RAROpenArchiveEx(&open), RARCloseArchive);
    rarResult(context, open.OpenResult);
    if (!handle) throw Failure(NEIRO_ARCHIVE_INVALID, "Cannot open RAR archive");
    if ((open.Flags & ROADF_VOLUME) && !allowMultiVolume)
        throw Failure(NEIRO_ARCHIVE_MULTIVOLUME, "Split RAR archives are not supported");
    if ((open.Flags & ROADF_ENCHEADERS) && job.passphrase.empty()) throw Failure(NEIRO_ARCHIVE_ENCRYPTED, "Encrypted RAR headers are not supported");
    bool sawEncrypted = (open.Flags & ROADF_ENCHEADERS) != 0;
    bool seenAnyEntry = false;
    for (;;) {
        check(job);
        std::array<wchar_t, 4096> fileName{};
        RARHeaderDataEx header{};
        header.FileNameEx = fileName.data();
        header.FileNameExSize = unsigned(fileName.size());
        context.passwordAttempts = 0;
        unsigned result = RARReadHeaderEx(handle.get(), &header);
        rarResult(context, result, sawEncrypted);
        if (result == ERAR_END_ARCHIVE) break;
        auto name = wideToUTF8(fileName.data());
        bool directory = (header.Flags & RHDF_DIRECTORY) != 0;
        if (job.mode == NEIRO_ARCHIVE_MODE_LOCAL_MEDIA) {
            bool skipEntry = false;
            name = normalizeLocalMediaMemberPath(std::move(name), directory, skipEntry);
            if (skipEntry) {
                context.passwordAttempts = 0;
                unsigned skipResult = RARProcessFileW(handle.get(), RAR_SKIP, nullptr, nullptr);
                rarResult(context, skipResult, sawEncrypted);
                continue;
            }
        }
        job.currentPath = prefix.empty() ? name : prefix + "/" + name;
        auto path = safePath(job, name, prefix, directory);
        countEntry(job, path, prefix, directory);
        if (!allowMultiVolume && (header.Flags & (RHDF_SPLITBEFORE | RHDF_SPLITAFTER)))
            throw Failure(NEIRO_ARCHIVE_MULTIVOLUME, "Split RAR members are not supported");
        if (allowMultiVolume && !seenAnyEntry && context.volumeSwitches == 0 && (header.Flags & RHDF_SPLITBEFORE)) {
            job.currentPath.clear();
            throw Failure(NEIRO_ARCHIVE_MULTIVOLUME, "RAR archive started on a continuation volume");
        }
        seenAnyEntry = true;
        if ((header.Flags & RHDF_ENCRYPTED) != 0) sawEncrypted = true;
        if ((header.Flags & RHDF_ENCRYPTED) && job.passphrase.empty()) throw Failure(NEIRO_ARCHIVE_ENCRYPTED, "Password-protected RAR members are not supported");
        unsigned unixType = header.FileAttr & S_IFMT;
        if (header.RedirType != 0 || (header.HostOS == 3 && unixType != 0 && unixType != S_IFREG && unixType != S_IFDIR))
            throw Failure(NEIRO_ARCHIVE_UNSAFE_PATH, "RAR links and special files are not supported");
        if (uint64_t(header.DictSize) * 1024 > job.limits.maximum_dictionary_bytes)
            throw Failure(NEIRO_ARCHIVE_LIMIT, "RAR dictionary size limit exceeded");
        uint64_t declaredSize = uint64_t(header.UnpSize) | uint64_t(header.UnpSizeHigh) << 32;
        if (directory && declaredSize != 0) throw Failure(NEIRO_ARCHIVE_INVALID, "RAR directory has a data payload");
        if (declaredSize > job.limits.maximum_decoded_bytes - job.decoded)
            throw Failure(NEIRO_ARCHIVE_LIMIT, "Archive decoded byte limit exceeded");
        EntrySink sink(job, path, depth, pending);
        context.sink = &sink;
        context.passwordAttempts = 0;
        // TEST still fully decodes every member, checks CRC, and invokes PROCESSDATA.
        // SKIP would hide solid-stream work and prevent reliable cancellation/accounting.
        result = RARProcessFileW(handle.get(), RAR_TEST, nullptr, nullptr);
        context.sink = nullptr;
        rarResult(context, result, sawEncrypted);
        if (!directory) sink.finish(declaredSize);
    }
}

void extractLevel(NeiroArchiveJob &job, const std::string &archivePath, const std::string &prefix, unsigned depth) {
    check(job);
    job.currentPath = prefix;
    bool nestedLocalMedia = job.mode == NEIRO_ARCHIVE_MODE_LOCAL_MEDIA && depth > 1;
    ArchiveInput input(job, archivePath, nestedLocalMedia);
    if (input.empty) {
        emit(job, NEIRO_ARCHIVE_EVENT_DIAGNOSTIC, prefix, "__neiro_junk__");
        return;
    }
    std::array<unsigned char, 8> magic{};
    ssize_t count = ::read(input.file.value, magic.data(), magic.size());
    if (count < 0 || ::lseek(input.file.value, 0, SEEK_SET) < 0) throw Failure(NEIRO_ARCHIVE_IO, "Cannot inspect archive signature");
    const std::string &extensionHintPath = prefix.empty() ? archivePath : prefix;
    const auto ext = lowerExtension(extensionHintPath);
    Format format = job.mode == NEIRO_ARCHIVE_MODE_LOCAL_MEDIA
        ? detectLocalMediaFormat(magic.data(), size_t(count), input.file.value, ext, depth == 1 || ext == "tar" || ext == "lzma")
        : signature(magic.data(), size_t(count));
    if (format == Format::splitZip) throw Failure(NEIRO_ARCHIVE_MULTIVOLUME, "Split ZIP archives are not supported");
    if (format == Format::unknown) {
        if (nestedLocalMedia) {
            emit(job, NEIRO_ARCHIVE_EVENT_DIAGNOSTIC, prefix, "__neiro_junk__");
            return;
        }
        throw Failure(NEIRO_ARCHIVE_UNSUPPORTED, "The file signature is not a supported archive format");
    }
    if (!prefix.empty()) {
        auto extension = lowerExtension(prefix);
        bool mismatch = (extension == "zip" && format != Format::zip) ||
                        (extension == "7z" && format != Format::sevenZip) ||
                        (extension == "rar" && format != Format::rar);
        if (mismatch) emit(job, NEIRO_ARCHIVE_EVENT_DIAGNOSTIC, prefix, "文件扩展名与实际压缩格式不同，已按文件签名读取。");
    }
    std::vector<PendingArchive> pending;
    if (format == Format::rar) readRar(job, archivePath, prefix, depth, pending);
    else readLibarchive(input, format, prefix, depth, pending);
    for (const auto &nested : pending) {
        extractLevel(job, nested.diskPath, nested.relativePath, depth + 1);
        if (::unlinkat(job.directoryFD, nested.diskName.c_str(), 0) != 0)
            throw Failure(NEIRO_ARCHIVE_IO, "Cannot remove nested archive staging file");
        job.staged -= nested.byteCount;
    }
}
} // namespace

extern "C" void *neiro_archive_malloc(size_t size) {
    auto *job = allocationJob;
    if (size > std::numeric_limits<size_t>::max() - sizeof(Allocation) ||
        (job && (size > job->limits.maximum_memory_bytes || job->memoryUsed > job->limits.maximum_memory_bytes - size))) {
        if (job) job->allocationFailure = 1;
        return nullptr;
    }
    auto *allocation = static_cast<Allocation *>(std::malloc(sizeof(Allocation) + size));
    if (!allocation) { if (job) job->allocationFailure = 1; return nullptr; }
    allocation->size = size;
    allocation->owner = job;
    if (job) { job->memoryUsed += size; job->peakMemory = std::max(job->peakMemory, job->memoryUsed); }
    return allocation + 1;
}

extern "C" void neiro_archive_free(void *pointer) {
    if (!pointer) return;
    auto *allocation = static_cast<Allocation *>(pointer) - 1;
    if (allocation->owner) allocation->owner->memoryUsed -= allocation->size;
    std::free(allocation);
}

extern "C" void *neiro_archive_calloc(size_t count, size_t size) {
    if (size && count > std::numeric_limits<size_t>::max() / size) {
        if (allocationJob) allocationJob->allocationFailure = 1;
        return nullptr;
    }
    void *pointer = neiro_archive_malloc(count * size);
    if (pointer) std::memset(pointer, 0, count * size);
    return pointer;
}

extern "C" void *neiro_archive_realloc(void *pointer, size_t size) {
    if (!pointer) return neiro_archive_malloc(size);
    if (!size) { neiro_archive_free(pointer); return nullptr; }
    auto *allocation = static_cast<Allocation *>(pointer) - 1;
    void *replacement = neiro_archive_malloc(size);
    if (!replacement) return nullptr;
    std::memcpy(replacement, pointer, std::min(size, allocation->size));
    neiro_archive_free(pointer);
    return replacement;
}

extern "C" char *neiro_archive_strdup(const char *string) {
    size_t size = std::strlen(string) + 1;
    auto *copy = static_cast<char *>(neiro_archive_malloc(size));
    if (copy) std::memcpy(copy, string, size);
    return copy;
}

extern "C" char *neiro_archive_strndup(const char *string, size_t maximum) {
    size_t size = strnlen(string, maximum);
    auto *copy = static_cast<char *>(neiro_archive_malloc(size + 1));
    if (copy) { std::memcpy(copy, string, size); copy[size] = 0; }
    return copy;
}

extern "C" int neiro_archive_dictionary_allowed(size_t size) {
    if (allocationJob && size > allocationJob->limits.maximum_dictionary_bytes) {
        allocationJob->allocationFailure = 2;
        return 0;
    }
    return 1;
}

extern "C" int neiro_archive_should_stop(void) {
    if (!allocationJob) return 0;
    return allocationJob->cancelled.load(std::memory_order_relaxed) || allocationJob->allocationFailure ||
           Clock::now() - allocationJob->start > std::chrono::seconds(allocationJob->limits.maximum_duration_seconds);
}

extern "C" NeiroArchiveJob *neiro_archive_job_create(NeiroArchiveLimits limits) {
    return new (std::nothrow) NeiroArchiveJob(limits);
}
extern "C" void neiro_archive_job_set_mode(NeiroArchiveJob *job, int mode) {
    if (job) job->mode = mode;
}
extern "C" void neiro_archive_job_set_passphrase(NeiroArchiveJob *job, const char *passphrase) {
    if (!job) return;
    if (passphrase && passphrase[0] != '\0') job->passphrase = passphrase;
    else job->passphrase.clear();
}
extern "C" void neiro_archive_job_set_preserve_on_cancel(NeiroArchiveJob *job, int preserve) {
    if (job) job->preserveOnCancel.store(preserve != 0, std::memory_order_relaxed);
}
extern "C" void neiro_archive_job_cancel(NeiroArchiveJob *job) { if (job) job->cancelled.store(true, std::memory_order_relaxed); }
extern "C" void neiro_archive_job_destroy(NeiroArchiveJob *job) { delete job; }
extern "C" const char *neiro_archive_error(const NeiroArchiveJob *job) { return job ? job->error.c_str() : "Archive job is missing"; }
extern "C" const char *neiro_archive_error_path(const NeiroArchiveJob *job) { return job ? job->errorPath.c_str() : ""; }
extern "C" uint64_t neiro_archive_peak_decoder_memory(const NeiroArchiveJob *job) { return job ? job->peakMemory : 0; }

extern "C" int neiro_archive_extract(NeiroArchiveJob *job, const char *archivePath, const char *destination,
                                     NeiroArchiveEvent event, void *context) {
    if (!job || !archivePath || !destination || job->started) return NEIRO_ARCHIVE_INVALID;
    job->started = true;
    job->start = Clock::now();
    job->lastProgress = job->start;
    int status = NEIRO_ARCHIVE_OK;
    std::unique_lock<std::timed_mutex> lock(decoderMutex, std::defer_lock);
    try {
        while (!lock.try_lock_for(std::chrono::milliseconds(25))) check(*job);
        check(*job);
        job->destination = destination;
        job->allowedVolumeDir = job->mode == NEIRO_ARCHIVE_MODE_LOCAL_MEDIA ? parentDirectoryOf(archivePath) : "";
        job->event = event;
        job->context = context;
        job->directoryFD = ::open(destination, O_RDONLY | O_DIRECTORY | O_NOFOLLOW);
        if (job->directoryFD < 0) throw Failure(NEIRO_ARCHIVE_IO, "Cannot open archive staging directory");
        allocationJob = job;
        extractLevel(*job, archivePath, "", 1);
        check(*job);
        progress(*job, true);
        check(*job);
    } catch (const Failure &failure) {
        status = failure.status;
        job->error = failure.what();
    } catch (const std::bad_alloc &) {
        status = NEIRO_ARCHIVE_LIMIT;
        job->error = "Decoder memory allocation failed";
    } catch (const std::exception &error) {
        status = NEIRO_ARCHIVE_INVALID;
        job->error = error.what();
    }
    allocationJob = nullptr;
    if (status != NEIRO_ARCHIVE_OK) {
        job->errorPath = job->currentPath;
        bool keepCommitted = status == NEIRO_ARCHIVE_CANCELLED &&
            job->preserveOnCancel.load(std::memory_order_relaxed) && !job->committedNames.empty();
        if (keepCommitted) {
            std::unordered_set<std::string> keep(job->committedNames.begin(), job->committedNames.end());
            for (const auto &name : job->createdNames) {
                if (keep.find(name) != keep.end()) continue;
                if (::unlinkat(job->directoryFD, name.c_str(), 0) != 0 && errno != ENOENT)
                    job->error += "; could not remove staging member " + name;
            }
        } else {
            for (const auto &name : job->createdNames) {
                if (::unlinkat(job->directoryFD, name.c_str(), 0) != 0 && errno != ENOENT)
                    job->error += "; could not remove staging member " + name;
            }
        }
    }
    if (job->directoryFD >= 0) { ::close(job->directoryFD); job->directoryFD = -1; }
    return status;
}
