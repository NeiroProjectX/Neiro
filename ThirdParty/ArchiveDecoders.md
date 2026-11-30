# Subtitle archive decoders

The application compiles upstream decoder sources into its own iOS executable.
No desktop archive executable or prebuilt UnrarKit binary is used by the app.

| Component | Source | Pinned release | Use |
|---|---|---|---|
| libarchive | https://www.libarchive.org/ | 3.8.9 | ZIP and 7z container readers, CRC validation, PPMd |
| liblzma | https://tukaani.org/xz/ | XZ 5.8.2 | LZMA/LZMA2 and 7z filters |
| zlib | https://zlib.net/ | 1.3.1 | ZIP and 7z Deflate |
| UnRAR | https://www.rarlab.com/rar_add.htm | unrarsrc 7.2.4, UnRAR 7.20 | RAR4/RAR5, including solid decoding |

`archive-sources.lock.json` contains complete upstream release URLs and SHA-256
digests. The release archives are verified before extraction. Network or digest
failures stop the build. No dependency is downloaded by the running application.
Upstream licenses are included in `NeiroApp/Resources/ArchiveLicenses` and therefore
in the application bundle. Only liblzma is compiled from XZ; its GPL shell scripts
and command-line programs are neither built nor bundled.

## Reproducible builds

XcodeGen's `NeiroArchiveDependencies` target runs
`tools/build_archive_dependencies.sh` before both application targets. It requires
Xcode, CMake 3.20 or later, and Python 3.11 or later. Source downloads, configuration,
object files, and merged libraries remain in Xcode's target temporary directory;
each SDK and architecture has its own directory. CMake compiles the exact same
sources for `tools/test_archive_native.sh` on macOS/Linux.

The CMake discovery adapters provide pinned codec headers during libarchive's
configuration, then link the actual zlib/liblzma targets. This avoids testing an
unbuilt library while probing unrelated libc symbols. There is no alternative
decoder implementation in the adapters.

## Local source changes

`tools/prepare_archive_sources.py` applies exact-match, build-time changes after
SHA-256 verification. A changed upstream source rejects a stale patch:

- Libarchive, liblzma, and zlib C allocations use a per-job counting allocator.
- LZMA/LZMA2 and PPMd dictionary sizes are checked before allocation.
- Unicode decoding into UTF-8/UTF-16 retains the archive's original spelling.
  Libarchive's default NFC/NFD conversion is disabled on this read path because
  the Swift registry must distinguish aliases before it compares normalized keys.
- UnRAR's data-dependent vectors and strings use the same allocator; dictionary,
  PPM, and fragmented buffers use it as well. Fixed-size C++ objects remain normal
  allocations. No application-wide `operator new` or libc symbols are replaced.
- UnRAR's existing `Wait()` checkpoints consult the cancellation/deadline flag.
  Its worker threads are disabled, so the allocator context is confined to one
  thread. A mutex serializes UnRAR's upstream global error state.
- Oversized UnRAR names fail instead of being silently truncated by its DLL API.

## Import contract

`SubtitleArchiveLimits.default` configures the archive reader. The native job
receives these limits from Swift; `SubtitleLibraryStore` separately bounds its
serialized index. The current limits are:

| Resource | Limit | Accounting |
|---|---:|---|
| Archive input | 4 GiB | Each outer or nested archive |
| One subtitle member | 8 MiB | Decoded member bytes |
| Subtitle output | 2 GiB | Cumulative retained subtitle bytes across the entire import, before asset deduplication |
| Decoded work | 32 GiB | All decoded members, including skipped media and nested archive payloads |
| Live native staging | 8 GiB | Retained subtitles and nested archives that have not yet been removed |
| Free disk reserve | 64 MiB | Checked during copy, native output and index publication; actual writes can still fail |
| Decoder allocations | 128 MiB | Tracked variable decoder allocations |
| One compression dictionary | 64 MiB | Checked before allocation |
| Archive entries | 250,000 | Directory, file and nested-container headers share one counter |
| Swift path registry | 128 MiB | Accounted original/folded paths, alternate UTF-8 spellings and per-record overhead |
| Container layers | 8 | Includes the outer archive |
| Member path | 32 components / 4,096 UTF-8 bytes | Includes the container prefix |
| Native processing time | 900 seconds | Whole native job, including waiting for the decoder lock |
| Serialized library index | 128 MiB | Checked when reading and publishing the JSON index |

These are independent limits. A compressed archive below 4 GiB can still exceed
the decoded, subtitle, staging, entry or metadata budgets. The Swift-owned input
copy is additional to native staging. Decoder allocation and path-registry
budgets are not whole-process RSS limits; Swift models, encoded index data and
other application state also occupy memory. Device measurements of total RSS,
elapsed time, cancellation latency and audio continuity remain necessary when
extending the supported scale.

The Swift boundary registers every member and its parent directories, retaining
the original UTF-8 path including its container prefix. Unicode NFC/case-fold
aliases, exact duplicate paths and logical file/directory aliases produce bounded
diagnostics instead of aborting the collection. Every retained member has an
exclusive numeric staging file, so logical names cannot overwrite filesystem
destinations. A byte-exact path occurrence distinguishes repeated members; the
first occurrence keeps its existing persistent ID, and later occurrences have
separate IDs. Equal content shares one stored asset while different content stays
available for explicit selection. The registry has a separate 128 MiB metadata
budget; skipped members are included. The private libarchive build uses UTF-8 as its
default string-conversion charset, matching the bridge contract without loading
POSIX locale files or changing the process or worker locale. Explicit archive
header encodings still pass through the upstream converters. This is applied by
the same exact-source hook mechanism as original Unicode spelling preservation.

All regular members are decoded and CRC checked, including members not retained as
subtitles. This preserves solid-stream behavior and charges skipped audio to the
decoded-byte budget. Cancellable native reads/checkpoints run between output blocks.
Nested archive payloads count toward decoded work and live staging, but not
subtitle output. After a nested archive has been processed successfully, its
temporary file is unlinked and its bytes are released from live staging. The
decoded-work counter is cumulative and is not released. Native disk capacity is
refreshed after each MiB written or 64 newly created files, and when the cached
capacity cannot satisfy a write. The Swift input copier and index publisher also
check their actual additional space requirements plus the reserve.

Only LRC/SRT/VTT/TXT members are retained. The default reader opens up to eight
archive container layers, including the outer archive.
Directories are metadata; output uses exclusive numeric staging file names. Member
paths never become filesystem destinations. Absolute paths, parent traversal,
links, special files, invalid Unicode, and paths exceeding the component/byte
limits fail the whole job. When another container would exceed the configured depth, its
enclosing archive still decodes and CRC checks that member's payload. The nested
contents are not opened. A diagnostic reports the configured layer limit and
identifies the skipped container, which can be imported separately. This does
not itself fail other valid members. Deeper containers share all existing resource
budgets; raising the depth does not reset their accounting.
If no usable subtitles remain, the Swift import layer reports an error.

On failure, native cleanup attempts to unlink every file created by the job.
Unlink failures are appended to the returned error instead of being reported as
successful cleanup. The Swift import manifest and committed index determine
subsequent recovery; uncommitted files never become visible library entries.
Verified subtitle files are moved or replaced within the library volume before
one atomic index publication, avoiding a second complete subtitle copy. Failed
publication preserves the previous index and triggers import cleanup.

Password-protected and split archives are explicitly unsupported. RAR and ZIP use
structural volume flags; numbered 7z input is identified from the original selected
file name because 7z part one has no separate split flag. Unsupported compression
methods produce an explicit error rather than empty success. This build includes
the common Store/Deflate/LZMA/LZMA2/PPMd paths; optional libarchive codecs such as
BZip2/Zstandard are not enabled.

## Fixture provenance and validation

`NeiroApp/Tests/Resources/SubtitleArchives` contains only synthetic authored text and
generated archive data, with original bytes and hashes in `manifest.json`.
`tools/generate_archive_fixtures.py` documents reproduction with Python zipfile,
py7zr 1.0.0, RAR 6.24, and Bandizip for encrypted ZIP. The RAR writer is a contributor
tool, is not shipped, and is not needed to build or test the app. The older writer
is used only because it can create RAR4 fixtures; production decoding uses UnRAR
7.20. No application code from GPL or noncommercial reference apps is incorporated.

`tools/archive_native_tests.cpp` exercises the production C++ code against actual
ZIP, 7z LZMA2 solid, RAR4 solid, and RAR5 solid files, verifies exact paths/bytes,
and covers cancellation, skipped-member quotas, nested scopes, invalid CRC,
encryption, split ZIP, unsafe paths, and allocation/dictionary limits.
`SubtitleArchiveReaderTests.swift` covers the public asynchronous Swift boundary
and its resource integration on an iOS simulator.
Depth regressions extract the existing third-layer fixture under the default
limit and preserve skip diagnostics under an explicit two-layer limit. A small
runtime-generated nine-layer ZIP retains the eighth layer, skips the ninth, and
checks cumulative decoded-byte accounting. Set `NEIRO_ARCHIVE_TEST_FILTER` to a
test-name substring for a targeted local run; an unmatched filter fails the run.

Historical local validation on 2026-10-08: all 37 portable native cases passed using Zig
0.14.1/Clang 19 cross-compilation and a WSL Linux runner. Zig uses UnRAR's existing
portable CPU path because its cross runtime lacks GCC's CPU probe symbol. Peak
tracked allocations for the equivalent fixtures were 322,338 bytes (ZIP),
16,900,360 bytes (7z), and 1,151,240 bytes (each RAR variant). These are allocator
measurements for small synthetic packs, not iOS resident-memory measurements.

The Unicode regression adds ZIP and 7z fixtures with NFC/NFD parent directories.
Their original path bytes are verified in native callbacks; the iOS tests require
the shared Swift registry to preserve the distinct source members. The collection
fixture contains 20,018 subtitles with Unicode/case aliases, repeated paths,
file/directory aliases and duplicate nested archive names. Its Store integration
covers content reuse, ambiguous matches, deletion of one occurrence, reimport and
reopening the persisted index. These are synthetic fixtures, not user archives.
The native runner also generates a 100,000-subtitle ZIP64 archive at runtime to
exercise the central-directory entry-count boundary without committing another
large binary fixture. The browse projection has a separate in-memory regression
for 30,000 works and 180,000 entries; it does not establish that a complete
30,000-work library fits the serialized index or a particular device's memory.

CI validation passed 47/47 portable native tests and 65/65 targeted XCTest cases. The native
suite includes a real synthetic ZIP containing 4,000 work directories and 12,000
subtitle files, or 16,000 archive entries. It verifies complete extraction and
rejection when the old 10,000-entry limit is deliberately restored.

A separate Store integration test uses an injected synthetic extractor and
simulated search responses. Its 4,000 works, 12,000 entries and 8,000 distinct
assets took 40.063 seconds to import and 3.003 seconds to associate; the resulting
index was 8,392,354 bytes, with two total index writes and at most four concurrent
searches. These timings describe that Store fixture. They do not measure native
ZIP extraction or real API latency. Neither test is a 30,000-work device test.
