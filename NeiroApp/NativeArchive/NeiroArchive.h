#ifndef NEIRO_ARCHIVE_H
#define NEIRO_ARCHIVE_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct NeiroArchiveJob NeiroArchiveJob;

typedef struct {
    uint64_t maximum_input_bytes;
    uint64_t maximum_subtitle_bytes;
    // Retained output bytes (subtitles in SUBTITLES mode; audio/subtitles/artwork in LOCAL_MEDIA mode);
    // nested containers use the live staging budget.
    uint64_t maximum_output_bytes;
    // All decoded bytes, including skipped media and nested container payloads.
    uint64_t maximum_decoded_bytes;
    uint64_t maximum_memory_bytes;
    uint64_t maximum_dictionary_bytes;
    uint64_t maximum_staging_bytes;
    uint64_t minimum_free_disk_bytes;
    uint32_t maximum_entries;
    uint32_t maximum_container_depth;
    uint32_t maximum_path_components;
    uint32_t maximum_path_bytes;
    uint32_t maximum_duration_seconds;
} NeiroArchiveLimits;

enum NeiroArchiveStatus {
    NEIRO_ARCHIVE_OK = 0,
    NEIRO_ARCHIVE_CANCELLED = 1,
    NEIRO_ARCHIVE_INVALID = 2,
    NEIRO_ARCHIVE_UNSUPPORTED = 3,
    NEIRO_ARCHIVE_ENCRYPTED = 4,
    NEIRO_ARCHIVE_MULTIVOLUME = 5,
    NEIRO_ARCHIVE_UNSAFE_PATH = 6,
    NEIRO_ARCHIVE_LIMIT = 7,
    NEIRO_ARCHIVE_IO = 8
};

enum NeiroArchiveMode {
    NEIRO_ARCHIVE_MODE_SUBTITLES = 0,
    NEIRO_ARCHIVE_MODE_LOCAL_MEDIA = 1
};

enum NeiroArchiveEventKind {
    NEIRO_ARCHIVE_EVENT_ENTRY = 1,
    NEIRO_ARCHIVE_EVENT_DIAGNOSTIC = 2,
    NEIRO_ARCHIVE_EVENT_PROGRESS = 3,
    // detail is the container scope; entry_bytes is 1 for a directory, 0 for a file.
    NEIRO_ARCHIVE_EVENT_PATH = 4
};

// Strings remain valid only during this callback. No archive paths are used as disk paths.
// Return NEIRO_ARCHIVE_OK to continue, or an error status to reject a member.
typedef int (*NeiroArchiveEvent)(void *context, int kind, const char *relative_path,
                                 const char *disk_path_or_message, uint64_t entry_bytes,
                                 uint32_t entries_processed, uint64_t decoded_bytes);

NeiroArchiveJob *neiro_archive_job_create(NeiroArchiveLimits limits);
void neiro_archive_job_set_mode(NeiroArchiveJob *job, int mode);
void neiro_archive_job_set_passphrase(NeiroArchiveJob *job, const char *passphrase);
void neiro_archive_job_set_preserve_on_cancel(NeiroArchiveJob *job, int preserve);
void neiro_archive_job_cancel(NeiroArchiveJob *job);
void neiro_archive_job_destroy(NeiroArchiveJob *job);

// Blocking: call on a worker queue. The destination must be an empty, owned directory.
// A failed run removes every staging file it created, except committed entries kept when
// preserve_on_cancel is enabled and status is NEIRO_ARCHIVE_CANCELLED.
int neiro_archive_extract(NeiroArchiveJob *job, const char *archive_path,
                          const char *destination, NeiroArchiveEvent event, void *context);
const char *neiro_archive_error(const NeiroArchiveJob *job);
const char *neiro_archive_error_path(const NeiroArchiveJob *job);
uint64_t neiro_archive_peak_decoder_memory(const NeiroArchiveJob *job);

#ifdef __cplusplus
}
#endif
#endif
