import XCTest
@testable import Neiro

final class SubtitleArchiveReaderTests: XCTestCase {
    private let expected = [
        "RJ01619315/mp3/01 星.lrc": Data("[00:00.00]星の声\n[00:03.20]おやすみ\n".utf8),
        "RJ123456/CD1/02 Rain.srt": Data("1\n00:00:01,000 --> 00:00:02,500\nRain\n".utf8)
    ]

    private func fixture(_ name: String) throws -> URL {
        try XCTUnwrap(Bundle(for: Self.self).url(forResource: name, withExtension: nil, subdirectory: "SubtitleArchives"))
    }

    private func destination() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("SubtitleArchiveTests-\(UUID().uuidString)", isDirectory: true)
    }

    func testFilenameRepairKeepsValidUnicodeAndDuplicateOccurrences() async throws {
        let output = destination()
        defer { try? FileManager.default.removeItem(at: output) }
        let result = try await SubtitleArchiveReader.extract(archiveURL: fixture("filename-repair.zip"), destination: output)
        XCTAssertEqual(result.entries.count, 6)
        XCTAssertTrue(result.entries.contains { $0.relativePath == "RJ01619315/字幕/星.lrc" })
        let collisions = result.entries.filter { $0.relativePath == "RJ01619315/broken~FF.lrc" }
        XCTAssertEqual(Set(collisions.map(\.occurrence)), [0, 1])
        XCTAssertEqual(Set(try collisions.map { try Data(contentsOf: $0.fileURL) }),
                       Set([Data("[00:01]raw-name".utf8), Data("[00:01]literal-name".utf8)]))
        XCTAssertFalse(result.diagnostics.isEmpty)
    }

    func testRealZIP7zRAR4AndRAR5SolidHaveIdenticalPathsAndBytes() async throws {
        for name in ["equivalent.zip", "equivalent-lzma2-solid.7z", "equivalent-rar4-solid.rar", "equivalent-rar5-solid.rar"] {
            let output = destination()
            defer { try? FileManager.default.removeItem(at: output) }
            let result = try await SubtitleArchiveReader.extract(archiveURL: fixture(name), destination: output)
            XCTAssertTrue(result.diagnostics.isEmpty, name)
            XCTAssertEqual(result.entries.count, expected.count, name)
            for entry in result.entries {
                let bytes = try Data(contentsOf: entry.fileURL)
                XCTAssertEqual(bytes, expected[entry.relativePath], name)
                XCTAssertEqual(entry.byteCount, Int64(bytes.count), name)
                XCTAssertEqual(entry.fileURL.deletingLastPathComponent().standardizedFileURL, output.standardizedFileURL)
            }
        }
    }

    func testInputExtensionDoesNotSelectTheDecoder() async throws {
        let root = destination()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let input = root.appendingPathComponent("archive.input")
        try FileManager.default.copyItem(at: fixture("equivalent-lzma2-solid.7z"), to: input)
        let result = try await SubtitleArchiveReader.extract(archiveURL: input,
            destination: root.appendingPathComponent("Extracted"), originalFileName: "RJ01619315.zip")
        XCTAssertEqual(result.entries.count, 2)
        XCTAssertEqual(result.diagnostics.count, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: input.path))
    }

    func testStreamingUTF8DeflatePreservesSyntheticPathsAndBytes() async throws {
        let input = try fixture("streaming-utf8-descriptors.zip")
        let header = try Data(contentsOf: input)
        XCTAssertEqual(Array(header.prefix(10)), [0x50, 0x4b, 0x03, 0x04, 20, 0, 0x08, 0x08, 8, 0],
                       "Fixture must use Deflate with UTF-8 names and streaming data descriptors")
        let expected = [
            "RJ01619315/mp3/01 合成中文.lrc": Data("[00:00.00]synthetic-only-A\n".utf8),
            "RJ01619315/mp3/02 合成テスト.srt": Data("1\n00:00:01,000 --> 00:00:02,000\nsynthetic-only-B\n".utf8),
            "RJ123456/CD1/03 中文テスト.vtt": Data("WEBVTT\n\n00:00:01.000 --> 00:00:02.000\nsynthetic-only-C\n".utf8)
        ]
        let output = destination()
        defer { try? FileManager.default.removeItem(at: output) }
        let result = try await SubtitleArchiveReader.extract(archiveURL: input, destination: output)
        XCTAssertTrue(result.diagnostics.isEmpty)
        XCTAssertEqual(Set(result.entries.map(\.relativePath)), Set(expected.keys))
        for entry in result.entries {
            let bytes = try Data(contentsOf: entry.fileURL)
            XCTAssertEqual(bytes, expected[entry.relativePath])
            XCTAssertEqual(entry.byteCount, Int64(bytes.count))
        }
    }

    func testUnsupportedSignatureKeepsNativeDetailInLocalizedDescription() async throws {
        let output = destination()
        defer { try? FileManager.default.removeItem(at: output) }
        do {
            _ = try await SubtitleArchiveReader.extract(archiveURL: fixture("unknown.bin"), destination: output)
            XCTFail("Synthetic plain text must not be treated as an archive")
        } catch let error as SubtitleArchiveError {
            XCTAssertEqual(error.reason, .unsupported)
            XCTAssertFalse(error.detail.isEmpty)
            XCTAssertTrue(error.localizedDescription.contains(error.detail),
                          "Localization must preserve the native failure detail")
        }
    }

    func testPasswordsVolumesCorruptionAndLinksHaveExplicitFailureReasons() async throws {
        let cases: [(String, SubtitleArchiveError.Reason)] = [
            ("encrypted.zip", .encrypted), ("encrypted.7z", .encrypted),
            ("encrypted-headers.7z", .encrypted), ("encrypted.rar", .encrypted),
            ("encrypted-headers.rar", .encrypted), ("split.zip", .multivolume),
            ("bad-crc.zip", .invalid), ("truncated.7z", .invalid),
            ("traversal.zip", .unsafePath), ("absolute.zip", .unsafePath),
            ("drive-path.zip", .unsafePath), ("symlink.zip", .unsafePath),
            ("large-dictionary.7z", .limit), ("large-dictionary.rar", .limit)
        ]
        for (name, reason) in cases {
            let output = destination()
            defer { try? FileManager.default.removeItem(at: output) }
            do {
                _ = try await SubtitleArchiveReader.extract(archiveURL: fixture(name), destination: output)
                XCTFail("Expected \(reason) for \(name)")
            } catch let error as SubtitleArchiveError {
                XCTAssertEqual(error.reason, reason, "\(name): \(error.detail)")
                XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: output.path).isEmpty)
            }
        }
    }

    func testLogicalNameCollisionsPreserveOriginalEntriesInsteadOfRejectingTheArchive() async throws {
        for name in ["case-collision.zip", "unicode-collision.zip", "unicode-collision.7z",
                     "skipped-case-collision.zip", "duplicate-path.zip"] {
            let output = destination()
            defer { try? FileManager.default.removeItem(at: output) }
            let result = try await SubtitleArchiveReader.extract(archiveURL: fixture(name), destination: output)
            XCTAssertEqual(result.entries.count, name == "skipped-case-collision.zip" ? 1 : 2, name)
            XCTAssertEqual(Set(result.entries.map(\.fileURL)).count, result.entries.count, name)
            XCTAssertTrue(result.diagnostics.contains { $0.message.contains("逻辑名称") }, name)
            if name == "duplicate-path.zip" {
                XCTAssertEqual(result.entries.map(\.occurrence), [0, 1])
                XCTAssertEqual(try result.entries.map { try String(decoding: Data(contentsOf: $0.fileURL), as: UTF8.self) },
                               ["[00:00]one", "[00:00]two"])
            }
        }
    }

    func testLargeLogicalCollisionArchiveRetainsByteExactPathsAndDistinctOccurrences() async throws {
        let output = destination()
        defer { try? FileManager.default.removeItem(at: output) }
        let result = try await SubtitleArchiveReader.extract(archiveURL: fixture("bulk-name-collisions.zip"), destination: output)
        XCTAssertEqual(result.entries.count, 20018)
        XCTAssertEqual(Set(result.entries.map(\.fileURL)).count, result.entries.count)
        let identities = result.entries.map { SubtitleContentHash.identity([$0.relativePath, String($0.occurrence)]) }
        XCTAssertEqual(Set(identities).count, result.entries.count)
        XCTAssertTrue(result.diagnostics.contains { $0.message.contains("逻辑名称") })

        func entries(at path: String) -> [SubtitleArchiveEntry] {
            result.entries.filter { $0.relativePath.utf8.elementsEqual(path.utf8) }
        }
        let repeated = entries(at: "RJ777777/repeated.lrc")
        XCTAssertEqual(repeated.map(\.occurrence), [0, 1, 2])
        XCTAssertEqual(try repeated.map { try String(decoding: Data(contentsOf: $0.fileURL), as: UTF8.self) },
                       ["[00:01.00]Synthetic repeated A\n", "[00:01.00]Synthetic repeated A\n", "[00:01.00]Synthetic repeated B\n"])
        let nested = entries(at: "same.zip/RJ888888/01.lrc")
        XCTAssertEqual(nested.map(\.occurrence), [0, 1, 2])
        XCTAssertEqual(try nested.map { try String(decoding: Data(contentsOf: $0.fileURL), as: UTF8.self) },
                       ["[00:01.00]Synthetic literal directory\n", "[00:01.00]Synthetic nested first\n", "[00:01.00]Synthetic nested second\n"])
        for path in ["RJ777777/Caf\u{00e9}/01.lrc", "RJ777777/Cafe\u{0301}/01.lrc",
                     "RJ777777/Case/02.lrc", "RJ777777/case/02.lrc", "RJ777777/Container.lrc",
                     "RJ777777/Container.lrc/03.lrc", "first.zip/RJ888888/01.lrc", "second.zip/RJ888888/01.lrc"] {
            XCTAssertEqual(entries(at: path).map(\.occurrence), [0], path)
        }
    }

    func testRepeatedExtractionKeepsExactDuplicateSourceOccurrenceOrder() async throws {
        var sources: [[String]] = []
        for _ in 0..<2 {
            let output = destination()
            defer { try? FileManager.default.removeItem(at: output) }
            let result = try await SubtitleArchiveReader.extract(archiveURL: fixture("duplicate-path.zip"), destination: output)
            sources.append(try result.entries.map {
                SubtitleContentHash.identity([$0.relativePath, String($0.occurrence),
                                               SubtitleContentHash.string(try Data(contentsOf: $0.fileURL))])
            })
        }
        XCTAssertEqual(sources[0], sources[1])
        XCTAssertEqual(Set(sources[0]).count, 2)
    }

    func testOriginalNumbered7zVolumeRemainsRecognizableAfterStaging() async throws {
        let output = destination()
        defer { try? FileManager.default.removeItem(at: output) }
        do {
            _ = try await SubtitleArchiveReader.extract(archiveURL: fixture("truncated.7z"),
                destination: output, originalFileName: "RJ01619315.7z.001")
            XCTFail("A 7z volume must be reported as unsupported split input")
        } catch let error as SubtitleArchiveError {
            XCTAssertEqual(error.reason, .multivolume)
        }
    }

    func testPathNormalizationHasAnAggregateMetadataBudget() async throws {
        let output = destination()
        defer { try? FileManager.default.removeItem(at: output) }
        var limits = SubtitleArchiveLimits.default
        limits.maximumPathMetadataBytes = 128
        do {
            _ = try await SubtitleArchiveReader.extract(archiveURL: fixture("equivalent.zip"), destination: output, limits: limits)
            XCTFail("Path metadata should fail before an unbounded directory registry grows")
        } catch let error as SubtitleArchiveError {
            XCTAssertEqual(error.reason, .limit)
            XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: output.path).isEmpty)
        }
    }

    func testNestedContainerScopeAndThirdLayerExtractionByDefault() async throws {
        let output = destination()
        let deepOutput = destination()
        defer {
            try? FileManager.default.removeItem(at: output)
            try? FileManager.default.removeItem(at: deepOutput)
        }
        let nested = try await SubtitleArchiveReader.extract(archiveURL: fixture("nested.zip"), destination: output)
        XCTAssertEqual(Set(nested.entries.map(\.relativePath)), Set(expected.keys.map { "RJ654321.7z/\($0)" }))
        let third = try await SubtitleArchiveReader.extract(archiveURL: fixture("third-layer.zip"), destination: deepOutput)
        XCTAssertEqual(Set(third.entries.map(\.relativePath)),
                       Set(expected.keys.map { "collection.zip/RJ654321.7z/\($0)" }))
        XCTAssertTrue(third.diagnostics.isEmpty)
        for entry in third.entries {
            let originalPath = String(entry.relativePath.dropFirst("collection.zip/RJ654321.7z/".count))
            XCTAssertEqual(try Data(contentsOf: entry.fileURL), expected[originalPath])
        }
    }

    func testExplicitTwoLayerLimitSkipsThirdContainerWithConfiguredDiagnostic() async throws {
        let output = destination()
        defer { try? FileManager.default.removeItem(at: output) }
        var limits = SubtitleArchiveLimits.default
        limits.maximumContainerDepth = 2
        let third = try await SubtitleArchiveReader.extract(
            archiveURL: fixture("third-layer.zip"), destination: output, limits: limits)
        XCTAssertTrue(third.entries.isEmpty)
        XCTAssertEqual(third.diagnostics.count, 1)
        XCTAssertEqual(third.diagnostics.first?.path, "collection.zip/RJ654321.7z")
        XCTAssertTrue(try XCTUnwrap(third.diagnostics.first?.message).contains("2 层"))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: output.path).isEmpty)
    }

    func testAllFormatsCountSkippedDecodedMembersAgainstQuota() async throws {
        var limits = SubtitleArchiveLimits.default
        limits.maximumDecodedBytes = 1024 * 1024
        for name in ["cancellation.zip", "cancellation-solid.7z", "cancellation-rar4-solid.rar", "cancellation-rar5-solid.rar"] {
            let output = destination()
            defer { try? FileManager.default.removeItem(at: output) }
            do {
                _ = try await SubtitleArchiveReader.extract(archiveURL: fixture(name), destination: output, limits: limits)
                XCTFail("Skipped members bypassed decoded quota: \(name)")
            } catch let error as SubtitleArchiveError {
                XCTAssertEqual(error.reason, .limit)
                XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: output.path).isEmpty)
            }
        }
    }

    func testNestedContainersAndSkippedMediaDoNotConsumeSubtitleOutputBudget() async throws {
        var limits = SubtitleArchiveLimits.default
        limits.maximumOutputBytes = expected.values.reduce(Int64(0)) { $0 + Int64($1.count) }
        for name in ["nested.zip", "cancellation.zip"] {
            let output = destination()
            defer { try? FileManager.default.removeItem(at: output) }
            let result = try await SubtitleArchiveReader.extract(archiveURL: fixture(name), destination: output, limits: limits)
            XCTAssertEqual(result.entries.count, expected.count)
            XCTAssertEqual(result.entries.reduce(Int64(0)) { $0 + $1.byteCount }, limits.maximumOutputBytes)
            for entry in result.entries {
                XCTAssertTrue(expected.values.contains(try Data(contentsOf: entry.fileURL)))
            }
        }
    }

    func testCancellationReachesEachDecoderBeforeEndOfSkippedMember() async throws {
        for name in ["cancellation.zip", "cancellation-solid.7z", "cancellation-rar4-solid.rar", "cancellation-rar5-solid.rar"] {
            let output = destination()
            defer { try? FileManager.default.removeItem(at: output) }
            let input = try fixture(name)
            let cancellation = ArchiveTestCancellation()
            let task = Task {
                try await SubtitleArchiveReader.extract(archiveURL: input, destination: output) { progress in
                    if progress.decodedBytes >= 1024 * 1024 { cancellation.cancel() }
                }
            }
            cancellation.install(task)
            do {
                _ = try await task.value
                XCTFail("Cancellation did not reach \(name)")
            } catch is CancellationError {
                XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: output.path).isEmpty)
            }
        }
    }

    func testPreserveOnCancelKeepsAlreadyExtractedSubtitles() async throws {
        let output = destination()
        defer { try? FileManager.default.removeItem(at: output) }
        let input = try fixture("cancellation.zip")
        let cancellation = ArchiveTestCancellation()
        let expectedCount = expected.count
        let task = Task {
            try await SubtitleArchiveReader.extract(archiveURL: input, destination: output,
                                                  preserveOnCancel: true) { progress in
                if progress.entriesProcessed >= expectedCount && progress.decodedBytes >= 1024 * 1024 {
                    cancellation.cancel()
                }
            }
        }
        cancellation.install(task)
        let result = try await task.value
        XCTAssertTrue(result.wasCancelled, "增量保留取消应返回已提取条目并标记 wasCancelled")
        XCTAssertEqual(result.entries.count, expected.count)
        for entry in result.entries {
            XCTAssertTrue(FileManager.default.fileExists(atPath: entry.fileURL.path))
        }
    }
}

private final class ArchiveTestCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var task: Task<SubtitleArchiveExtraction, Error>?
    private var requested = false

    func install(_ task: Task<SubtitleArchiveExtraction, Error>) {
        lock.lock()
        self.task = task
        let cancel = requested
        lock.unlock()
        if cancel { task.cancel() }
    }

    func cancel() {
        lock.lock()
        requested = true
        let current = task
        lock.unlock()
        current?.cancel()
    }
}
