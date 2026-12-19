import XCTest
@testable import Neiro

@MainActor
final class SubtitleLibraryStoreTests: XCTestCase {
    private let verse = Data("[00:01.00]First line\n[00:02.00]Second line".utf8)
    private let otherVerse = Data("[00:01.00]Another translation".utf8)

    func testRepairedNamesKeepDistinctEntriesAndPhysicalValidation() async throws {
        let env = try environment(packages: ["names": [
            "RJ01619315/01\u{1}.lrc": verse,
            "RJ01619315/01\u{2}.lrc": otherVerse,
            "RJ01619315/02.lrc": verse
        ]])
        defer { try? FileManager.default.removeItem(at: env.root) }
        _ = try await env.store.importArchive(url: archive("names.zip", token: "names", in: env.root))
        XCTAssertEqual(env.store.snapshot.entries.count, 3)
        XCTAssertEqual(Set(env.store.snapshot.entries.map(\.id)).count, 3)
        let repaired = env.store.snapshot.entries.filter { $0.originalPath == "RJ01619315/01_.lrc" }
        XCTAssertEqual(Set(repaired.map(\.occurrence)), [0, 1])
        let reopened = SubtitleLibraryStore(directory: env.library, importService: env.service)
        XCTAssertNil(reopened.error)
        XCTAssertEqual(reopened.snapshot.entries.count, 3)
    }

    func testDuplicateImportsRepairMissingAssetsAndSurviveOriginalArchiveDeletion() async throws {
        let env = try environment(packages: ["one": ["mp3/01.lrc": verse]])
        defer { try? FileManager.default.removeItem(at: env.root) }
        let input = try archive("RJ01619315.zip", token: "one", in: env.root)
        let first = try await env.store.importArchive(url: input)
        let assetID = try XCTUnwrap(env.store.snapshot.assets.first?.id)
        let assetURL = try localURL(env.store.assetSource(id: assetID))
        let duplicate = try await env.store.importArchive(url: input)
        XCTAssertTrue(duplicate.wasAlreadyImported)
        XCTAssertEqual(duplicate.addedAssets, 0)
        XCTAssertEqual(duplicate.addedEntries, 0)
        XCTAssertEqual(env.store.snapshot.packages.count, 1)
        XCTAssertEqual(env.store.snapshot.entries.count, 1)
        try FileManager.default.removeItem(at: assetURL)
        let repaired = try await env.store.importArchive(url: input)
        XCTAssertEqual(repaired.repairedAssets, 1)
        XCTAssertEqual(try Data(contentsOf: assetURL), verse)
        XCTAssertEqual(repaired.packageID, first.packageID)
        try Data(repeating: 88, count: verse.count).write(to: assetURL)
        let repairedCorruption = try await env.store.importArchive(url: input)
        XCTAssertEqual(repairedCorruption.repairedAssets, 1)
        XCTAssertEqual(try Data(contentsOf: assetURL), verse)
        try FileManager.default.removeItem(at: input)
        let reopened = SubtitleLibraryStore(directory: env.library, importService: env.service)
        XCTAssertNil(reopened.error)
        XCTAssertEqual(try Data(contentsOf: localURL(reopened.assetSource(id: assetID))), verse)
    }

    func testOverlappingSourcesRetainChoicesOnlyForWorksThatStillHaveContributions() async throws {
        let pathA = "RJ01619315/CD1/01.lrc"
        let pathB = "RJ01619316/CD1/01.lrc"
        let env = try environment(packages: [
            "one": [pathA: verse, pathB: verse],
            "two": [pathA: verse, "RJ01619315/CD1/02.lrc": otherVerse]
        ])
        defer { try? FileManager.default.removeItem(at: env.root) }
        let a = reference(73, "RJ01619315")
        let b = reference(99, "RJ01619316")
        try env.store.registerVerifiedWork(a)
        try env.store.registerVerifiedWork(b)
        let first = try await env.store.importArchive(url: archive("collection.zip", token: "one", in: env.root))
        let second = try await env.store.importArchive(url: archive("overlap.7z", token: "two", in: env.root))
        XCTAssertEqual(env.store.snapshot.assets.count, 2)
        XCTAssertEqual(env.store.snapshot.entries.count, 4)
        let contextA = context(a, ["CD1", "01.mp3"])
        let contextB = context(b, ["CD1", "01.mp3"])
        let sharedID = SubtitleContentHash.string(verse)
        XCTAssertEqual(env.store.resolution(for: contextA, remoteURL: nil).candidates.count, 2)
        try env.store.setSelection(.asset(sharedID), for: contextA)
        try env.store.setSelection(.asset(sharedID), for: contextB)
        try env.store.removePackage(id: first.packageID)
        XCTAssertEqual(env.store.resolution(for: contextA, remoteURL: nil).selection, .asset(sharedID))
        XCTAssertNotNil(env.store.resolution(for: contextA, remoteURL: nil).source)
        XCTAssertTrue(env.store.resolution(for: contextB, remoteURL: nil).candidates.isEmpty)
        XCTAssertFalse(env.store.snapshot.bindings.contains { $0.id == contextB.stableKey })
        XCTAssertNoThrow(try env.store.assetSource(id: sharedID))
        try env.store.removePackage(id: second.packageID)
        XCTAssertTrue(env.store.snapshot.entries.isEmpty)
        XCTAssertTrue(env.store.snapshot.assets.isEmpty)
        XCTAssertTrue(env.store.snapshot.bindings.isEmpty)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: env.library.appendingPathComponent("Assets").path).isEmpty)
    }

    func testBatchAssetRemovalCommitsOnceAcrossAllWorksAndReimportRestoresOnlyItsPackage() async throws {
        let keptBytes = Data("[00:01.00]Keep this subtitle".utf8)
        let env = try environment(packages: [
            "one": ["RJ123456/01.lrc": verse, "RJ234567/01.lrc": verse,
                    "RJ123456/02.lrc": otherVerse, "RJ345678/01.lrc": keptBytes],
            "two": ["RJ234567/copy.lrc": verse, "RJ345678/02.lrc": otherVerse]
        ])
        defer { try? FileManager.default.removeItem(at: env.root) }
        let a = reference(73, "RJ123456")
        let b = reference(74, "RJ234567")
        let c = reference(75, "RJ345678")
        for work in [a, b, c] { try env.store.registerVerifiedWork(work) }
        let firstInput = try archive("collection.zip", token: "one", in: env.root)
        let first = try await env.store.importArchive(url: firstInput)
        _ = try await env.store.importArchive(url: archive("overlap.7z", token: "two", in: env.root))
        let firstID = SubtitleContentHash.string(verse)
        let secondID = SubtitleContentHash.string(otherVerse)
        let keptID = SubtitleContentHash.string(keptBytes)
        try env.store.setSelection(.asset(firstID), for: context(a, ["01.mp3"]))
        try env.store.setSelection(.asset(firstID), for: context(b, ["01.mp3"]))
        try env.store.setSelection(.asset(secondID), for: context(c, ["02.mp3"]))
        try env.store.setSelection(.asset(keptID), for: context(c, ["01.mp3"]))
        var writes = 0
        let store = SubtitleLibraryStore(directory: env.library, importService: env.service) { data, url in
            writes += 1
            try data.write(to: url, options: .atomic)
        }
        let beforeRevision = store.revision
        try store.removeAssets(ids: [firstID, secondID])
        XCTAssertEqual(writes, 1)
        XCTAssertEqual(store.revision, beforeRevision + 1)
        XCTAssertEqual(store.snapshot.entries.map(\.assetID), [keptID])
        XCTAssertEqual(store.snapshot.packages.map(\.id), [first.packageID])
        XCTAssertEqual(store.snapshot.groups.count, 1)
        XCTAssertEqual(store.snapshot.bindings.count, 1)
        XCTAssertEqual(store.resolution(for: context(c, ["01.mp3"]), remoteURL: nil).selection, .asset(keptID))
        XCTAssertEqual(try Data(contentsOf: localURL(store.assetSource(id: keptID))), keptBytes)
        XCTAssertThrowsError(try store.assetSource(id: firstID))
        XCTAssertThrowsError(try store.assetSource(id: secondID))

        let restored = try await store.importArchive(url: firstInput)
        XCTAssertTrue(restored.wasAlreadyImported)
        XCTAssertEqual(restored.addedEntries, 3)
        XCTAssertEqual(restored.addedAssets, 2)
        XCTAssertEqual(restored.reusedAssets, 1)
        XCTAssertEqual(store.snapshot.entries.count, 4)
        XCTAssertEqual(store.snapshot.packages.count, 1, "Reimporting one package must not resurrect another package's sources.")
        XCTAssertEqual(store.resolution(for: context(c, ["01.mp3"]), remoteURL: nil).selection, .asset(keptID))
        XCTAssertFalse(store.snapshot.bindings.contains { $0.id == context(a, ["01.mp3"]).stableKey })
    }

    func testBatchEntryRemovalPreservesAnotherPackageAndOnlyUnbindsTheWorkLosingItsLastSource() async throws {
        let env = try environment(packages: [
            "one": ["RJ123456/01.lrc": verse, "RJ234567/01.lrc": verse],
            "two": ["RJ123456/01.lrc": verse]
        ])
        defer { try? FileManager.default.removeItem(at: env.root) }
        let a = reference(73, "RJ123456")
        let b = reference(74, "RJ234567")
        try env.store.registerVerifiedWork(a)
        try env.store.registerVerifiedWork(b)
        let first = try await env.store.importArchive(url: archive("collection.zip", token: "one", in: env.root))
        let second = try await env.store.importArchive(url: archive("duplicate.7z", token: "two", in: env.root))
        let assetID = SubtitleContentHash.string(verse)
        let trackA = context(a, ["01.mp3"])
        let trackB = context(b, ["01.mp3"])
        try env.store.setSelection(.asset(assetID), for: trackA)
        try env.store.setSelection(.asset(assetID), for: trackB)
        let selected = Set(env.store.snapshot.entries.filter { $0.packageID == first.packageID }.map(\.id))
        let revision = env.store.revision
        try env.store.removeEntries(ids: selected)
        XCTAssertEqual(env.store.revision, revision + 1)
        XCTAssertEqual(env.store.snapshot.packages.map(\.id), [second.packageID])
        XCTAssertEqual(env.store.snapshot.entries.count, 1)
        XCTAssertEqual(env.store.snapshot.assets.count, 1)
        XCTAssertEqual(env.store.resolution(for: trackA, remoteURL: nil).selection, .asset(assetID))
        let withoutLocal = env.store.resolution(for: trackB, remoteURL: "https://example.test/01.lrc")
        XCTAssertEqual(withoutLocal.selection, .automatic)
        XCTAssertEqual(withoutLocal.source, .remote("https://example.test/01.lrc"))
        XCTAssertTrue(withoutLocal.candidates.isEmpty)
        XCTAssertEqual(try Data(contentsOf: localURL(env.store.assetSource(id: assetID))), verse)
    }

    func testRemovingOneEntryThenReimportingPreservesRemainingManualAssociationSelectionAndEncoding() async throws {
        let env = try environment(packages: ["one": ["01.lrc": verse, "02.lrc": otherVerse]])
        defer { try? FileManager.default.removeItem(at: env.root) }
        let input = try archive("unlabelled.zip", token: "one", in: env.root)
        _ = try await env.store.importArchive(url: input)
        let groupID = try XCTUnwrap(env.store.snapshot.groups.first?.id)
        let work = reference(73, "RJ123456")
        try env.store.associateGroup(id: groupID, with: work)
        let keptID = SubtitleContentHash.string(verse)
        let keptTrack = context(work, ["01.mp3"])
        try env.store.setSelection(.asset(keptID), for: keptTrack)
        try env.store.setOffset(1.25, for: keptTrack)
        try await env.store.setEncoding(.utf8, assetID: keptID)
        let removed = try XCTUnwrap(env.store.snapshot.entries.first { $0.fileName == "02.lrc" })
        try env.store.removeEntries(ids: [removed.id])
        XCTAssertEqual(env.store.snapshot.entries.count, 1)
        XCTAssertEqual(env.store.snapshot.groups.first?.id, groupID)
        XCTAssertNil(env.store.lastImportReport)
        let restored = try await env.store.importArchive(url: input)
        XCTAssertTrue(restored.wasAlreadyImported)
        XCTAssertEqual(restored.addedEntries, 1)
        XCTAssertEqual(restored.addedAssets, 1)
        XCTAssertEqual(restored.reusedAssets, 1)
        XCTAssertTrue(env.store.snapshot.entries.contains(removed))
        XCTAssertEqual(env.store.snapshot.groups.first?.resolvedWork, work)
        XCTAssertTrue(env.store.snapshot.groups.first?.isManuallyAssociated == true)
        let resolution = env.store.resolution(for: keptTrack, remoteURL: nil)
        XCTAssertEqual(resolution.selection, .asset(keptID))
        XCTAssertEqual(resolution.offset, 1.25)
        XCTAssertEqual(resolution.source?.encoding, .utf8)
        XCTAssertNotNil(env.store.resolution(for: context(work, ["02.mp3"]), remoteURL: nil).source)
        let duplicate = try await env.store.importArchive(url: input)
        XCTAssertEqual(duplicate.addedEntries, 0)
        XCTAssertEqual(duplicate.addedAssets, 0)
        XCTAssertEqual(env.store.snapshot.entries.count, 2)
    }

    func testEveryDeletionScopeKeepsIndexFilesAndBindingsAtomicWhenCommitFails() async throws {
        let env = try environment(packages: ["one": ["01.lrc": verse, "02.lrc": otherVerse]])
        defer { try? FileManager.default.removeItem(at: env.root) }
        let work = reference(73, "RJ123456")
        try env.store.registerVerifiedWork(work)
        let report = try await env.store.importArchive(url: archive("RJ123456.zip", token: "one", in: env.root))
        let chosenID = SubtitleContentHash.string(verse)
        try env.store.setSelection(.asset(chosenID), for: context(work, ["01.mp3"]))
        let before = env.store.snapshot
        let indexURL = env.library.appendingPathComponent("Index/library.json")
        let indexBytes = try Data(contentsOf: indexURL)
        let assets = Set(before.assets.map(\.id))
        let entries = Set(before.entries.map(\.id))
        var reclaimCalls = 0
        let failing = SubtitleLibraryStore(directory: env.library, importService: env.service,
            reclaimAssets: { _, _ in reclaimCalls += 1 },
            writeIndex: { _, _ in throw TestFailure.injectedWrite })
        let operations: [(String, @MainActor () throws -> Void)] = [
            ("assets", { try failing.removeAssets(ids: assets) }),
            ("entries", { try failing.removeEntries(ids: entries) }),
            ("all", { try failing.removeAllSubtitles() }),
            ("package", { try failing.removePackage(id: report.packageID) })
        ]
        for (name, remove) in operations {
            XCTAssertThrowsError(try remove(), name)
            XCTAssertEqual(failing.snapshot.entries, before.entries, name)
            XCTAssertEqual(failing.snapshot.assets, before.assets, name)
            XCTAssertEqual(failing.snapshot.bindings, before.bindings, name)
            XCTAssertEqual(failing.revision, before.revision, name)
            XCTAssertEqual(try Data(contentsOf: indexURL), indexBytes, name)
        }
        XCTAssertEqual(reclaimCalls, 0)
        XCTAssertEqual(try Data(contentsOf: localURL(failing.assetSource(id: chosenID))), verse)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: env.library.appendingPathComponent("Assets").path).count, 2)
    }

    func testCancelledBatchDeletionDoesNotCommitOrReclaimFiles() async throws {
        let env = try environment(packages: ["one": ["01.lrc": verse, "02.lrc": otherVerse]])
        defer { try? FileManager.default.removeItem(at: env.root) }
        _ = try await env.store.importArchive(url: archive("RJ123456.zip", token: "one", in: env.root))
        let before = env.store.snapshot
        let indexURL = env.library.appendingPathComponent("Index/library.json")
        let indexBytes = try Data(contentsOf: indexURL)
        let selected = Set(before.assets.map(\.id))
        let deletion = Task { @MainActor in try env.store.removeAssets(ids: selected) }
        deletion.cancel()
        do {
            try await deletion.value
            XCTFail("An already-cancelled deletion must not enter its atomic commit.")
        } catch is CancellationError {}
        XCTAssertEqual(env.store.snapshot.entries, before.entries)
        XCTAssertEqual(env.store.revision, before.revision)
        XCTAssertEqual(try Data(contentsOf: indexURL), indexBytes)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: env.library.appendingPathComponent("Assets").path).count, 2)
    }

    func testAllDeletionScopesRejectWhileImportIsRunning() async throws {
        let env = try environment(packages: ["one": ["01.lrc": verse]])
        defer { try? FileManager.default.removeItem(at: env.root) }
        let report = try await env.store.importArchive(url: archive("RJ123456.zip", token: "one", in: env.root))
        let slow = SubtitleImportService { _, _, _, _ in
            try await Task.sleep(nanoseconds: 60_000_000_000)
            return SubtitleArchiveExtraction(entries: [], diagnostics: [])
        }
        let busy = SubtitleLibraryStore(directory: env.library, importService: slow)
        let before = busy.snapshot
        let pendingInput = try archive("pending.zip", token: "pending", in: env.root)
        let pending = Task { try await busy.importArchive(url: pendingInput) }
        while !busy.isLoading { await Task.yield() }
        XCTAssertThrowsError(try busy.removeAssets(ids: Set(before.assets.map(\.id))))
        XCTAssertThrowsError(try busy.removeEntries(ids: Set(before.entries.map(\.id))))
        XCTAssertThrowsError(try busy.removePackage(id: report.packageID))
        XCTAssertThrowsError(try busy.removeAllSubtitles())
        XCTAssertEqual(busy.snapshot.entries, before.entries)
        XCTAssertEqual(busy.revision, before.revision)
        busy.cancelImport()
        do {
            _ = try await pending.value
            XCTFail("Cancellation must stop the pending import.")
        } catch is CancellationError {}
        XCTAssertEqual(busy.snapshot.assets, before.assets)
        XCTAssertNoThrow(try busy.assetSource(id: SubtitleContentHash.string(verse)))
    }

    func testClearImportedSubtitlesKeepsOnlineDisabledPreferencesAndUnrelatedFiles() async throws {
        let env = try environment(packages: ["one": ["01.lrc": verse, "02.lrc": otherVerse]])
        defer { try? FileManager.default.removeItem(at: env.root) }
        let work = reference(73, "RJ123456")
        try env.store.registerVerifiedWork(work)
        let input = try archive("RJ123456.zip", token: "one", in: env.root)
        _ = try await env.store.importArchive(url: input)
        let localTrack = context(work, ["01.mp3"])
        let remoteTrack = context(work, ["02.mp3"])
        let disabledTrack = context(work, ["03.mp3"])
        let automaticTrack = context(work, ["04.mp3"])
        try env.store.setSelection(.asset(SubtitleContentHash.string(verse)), for: localTrack)
        try env.store.setSelection(.remote, for: remoteTrack)
        try env.store.setRemoteEncoding(.shiftJIS, for: remoteTrack)
        try env.store.setOffset(1.5, for: remoteTrack)
        try env.store.setSelection(.disabled, for: disabledTrack)
        try env.store.setOffset(-0.5, for: disabledTrack)
        try env.store.setOffset(2.25, for: automaticTrack)
        let audio = env.root.appendingPathComponent("AudioCache/track.pcm")
        let history = env.root.appendingPathComponent("PlaybackHistory.json")
        try FileManager.default.createDirectory(at: audio.deletingLastPathComponent(), withIntermediateDirectories: true)
        let audioBytes = Data([1, 2, 3, 4])
        let historyBytes = Data("protected playback history".utf8)
        try audioBytes.write(to: audio)
        try historyBytes.write(to: history)
        let beforeRevision = env.store.revision
        XCTAssertNotNil(env.store.lastImportReport)
        try env.store.removeAllSubtitles()
        XCTAssertEqual(env.store.revision, beforeRevision + 1)
        XCTAssertTrue(env.store.snapshot.packages.isEmpty)
        XCTAssertTrue(env.store.snapshot.groups.isEmpty)
        XCTAssertTrue(env.store.snapshot.entries.isEmpty)
        XCTAssertTrue(env.store.snapshot.assets.isEmpty)
        XCTAssertEqual(env.store.assetByteCount, 0)
        XCTAssertNil(env.store.lastImportReport)
        XCTAssertEqual(env.store.snapshot.verifiedWorks, [work])
        XCTAssertEqual(Set(env.store.snapshot.bindings.map(\.id)), Set([remoteTrack, disabledTrack, automaticTrack].map(\.stableKey)))
        XCTAssertEqual(try Data(contentsOf: input), Data("one".utf8))
        XCTAssertEqual(try Data(contentsOf: audio), audioBytes)
        XCTAssertEqual(try Data(contentsOf: history), historyBytes)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: env.library.appendingPathComponent("Assets").path).isEmpty)
        let reopened = SubtitleLibraryStore(directory: env.library)
        let online = reopened.resolution(for: remoteTrack, remoteURL: "https://example.test/02.lrc")
        XCTAssertEqual(online.selection, .remote)
        XCTAssertEqual(online.offset, 1.5)
        XCTAssertEqual(online.source?.encoding, .shiftJIS)
        let disabled = reopened.resolution(for: disabledTrack, remoteURL: "https://example.test/03.lrc")
        XCTAssertEqual(disabled.status, .disabled)
        XCTAssertEqual(disabled.offset, -0.5)
        XCTAssertNil(disabled.source)
        XCTAssertEqual(reopened.resolution(for: automaticTrack, remoteURL: nil).offset, 2.25)
    }

    func testReclaimFailureReportsCommittedDeletionAndRestartCollectsOnlyItsOrphans() async throws {
        let env = try environment(packages: ["one": ["01.lrc": verse]])
        defer { try? FileManager.default.removeItem(at: env.root) }
        let input = try archive("RJ123456.zip", token: "one", in: env.root)
        _ = try await env.store.importArchive(url: input)
        let id = SubtitleContentHash.string(verse)
        let assetURL = try localURL(env.store.assetSource(id: id))
        let store = SubtitleLibraryStore(directory: env.library, importService: env.service,
            reclaimAssets: { _, _ in throw TestFailure.injectedCleanup })
        let beforeRevision = store.revision
        XCTAssertNoThrow(try store.removeAssets(ids: [id]))
        XCTAssertEqual(store.revision, beforeRevision + 1)
        XCTAssertTrue(store.snapshot.assets.isEmpty)
        XCTAssertTrue(store.error?.contains("尚未回收") == true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: assetURL.path))
        let recovered = SubtitleLibraryStore(directory: env.library)
        XCTAssertNil(recovered.error)
        XCTAssertTrue(recovered.snapshot.entries.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: assetURL.path))
        XCTAssertEqual(try Data(contentsOf: input), Data("one".utf8))
    }

    func testEmptyOrStaleSelectionsDoNotCommitOrClearOtherSubtitles() async throws {
        let env = try environment(packages: ["one": ["01.lrc": verse]])
        defer { try? FileManager.default.removeItem(at: env.root) }
        _ = try await env.store.importArchive(url: archive("RJ123456.zip", token: "one", in: env.root))
        var writes = 0
        var reclaimCalls = 0
        let store = SubtitleLibraryStore(directory: env.library, importService: env.service,
            reclaimAssets: { _, _ in reclaimCalls += 1 },
            writeIndex: { data, url in
                writes += 1
                try data.write(to: url, options: .atomic)
            })
        let before = store.snapshot
        try store.removeAssets(ids: [])
        try store.removeEntries(ids: ["already-removed-entry"])
        try store.removePackage(id: "already-removed-package")
        XCTAssertEqual(writes, 0)
        XCTAssertEqual(reclaimCalls, 0)
        XCTAssertEqual(store.revision, before.revision)
        XCTAssertEqual(store.snapshot.entries, before.entries)
        XCTAssertNoThrow(try store.assetSource(id: SubtitleContentHash.string(verse)))
    }

    func testSamePathDifferentContentNeedsSelectionAndManualSettingsPersist() async throws {
        let env = try environment(packages: ["one": ["01.lrc": verse], "two": ["01.lrc": otherVerse]])
        defer { try? FileManager.default.removeItem(at: env.root) }
        let work = reference(73, "RJ01619315")
        try env.store.registerVerifiedWork(work)
        let firstInput = try archive("RJ01619315.zip", token: "one", in: env.root)
        _ = try await env.store.importArchive(url: firstInput)
        _ = try await env.store.importArchive(url: archive("RJ01619315.7z", token: "two", in: env.root))
        let track = context(work, ["01.mp3"])
        let unresolved = env.store.resolution(for: track, remoteURL: nil)
        XCTAssertEqual(unresolved.status, .needsSelection)
        XCTAssertNil(unresolved.source)
        XCTAssertEqual(unresolved.candidates.count, 2)
        let selected = SubtitleContentHash.string(verse)
        try env.store.setSelection(.asset(selected), for: track)
        try env.store.setOffset(1.25, for: track)
        try env.store.setRemoteEncoding(.shiftJIS, for: track)
        _ = try await env.store.importArchive(url: firstInput)
        let reopened = SubtitleLibraryStore(directory: env.library, importService: env.service)
        let resolution = reopened.resolution(for: track, remoteURL: "https://example.test/01.lrc")
        XCTAssertEqual(resolution.selection, .asset(selected))
        XCTAssertEqual(resolution.offset, 1.25)
        XCTAssertEqual(resolution.status, .ready)
        try reopened.setSelection(.disabled, for: track)
        let disabled = SubtitleLibraryStore(directory: env.library)
        XCTAssertEqual(disabled.resolution(for: track, remoteURL: "https://example.test/01.lrc").status, .disabled)
        XCTAssertNil(disabled.resolution(for: track, remoteURL: "https://example.test/01.lrc").source)
        try disabled.setSelection(.remote, for: track)
        XCTAssertEqual(disabled.resolution(for: track, remoteURL: "https://example.test/01.lrc").source?.encoding, .shiftJIS)
    }

    func testIdenticalArchiveBytesWithDifferentOuterRJKeepSeparateWorkScopes() async throws {
        let env = try environment(packages: ["same-bytes": ["01.lrc": verse]])
        defer { try? FileManager.default.removeItem(at: env.root) }
        let a = reference(10, "RJ123456")
        let b = reference(20, "RJ234567")
        try env.store.registerVerifiedWork(a)
        try env.store.registerVerifiedWork(b)
        let first = try await env.store.importArchive(url: archive("RJ123456.zip", token: "same-bytes", in: env.root))
        let second = try await env.store.importArchive(url: archive("RJ234567.zip", token: "same-bytes", in: env.root))
        XCTAssertNotEqual(first.packageID, second.packageID)
        XCTAssertEqual(env.store.snapshot.assets.count, 1)
        XCTAssertEqual(env.store.snapshot.groups.count, 2)
        XCTAssertNotNil(env.store.resolution(for: context(a, ["01.mp3"]), remoteURL: nil).source)
        XCTAssertNotNil(env.store.resolution(for: context(b, ["01.mp3"]), remoteURL: nil).source)
    }

    func testRealSourceIDIsRequiredAndCatalogueOrTranslationAmbiguityNeedsConfirmation() async throws {
        let env = try environment(packages: ["one": ["01.lrc": verse]])
        defer { try? FileManager.default.removeItem(at: env.root) }
        _ = try await env.store.importArchive(url: archive("RJ123456.zip", token: "one", in: env.root))
        try env.store.registerVerifiedWork(reference(123456, nil))
        XCTAssertNil(env.store.snapshot.groups.first?.resolvedWork)
        let actual = reference(73, "RJ123456")
        try env.store.registerVerifiedWork(actual)
        XCTAssertEqual(env.store.snapshot.groups.first?.resolvedWork?.workID, 73)
        let alternative = SubtitleWorkReference(catalogueID: "another-service", workID: 73, sourceID: "RJ123456", title: "Other catalogue")
        try env.store.registerVerifiedWork(alternative)
        XCTAssertNil(env.store.snapshot.groups.first?.resolvedWork)
        XCTAssertNotNil(env.store.snapshot.groups.first?.associationIssue)
        let groupID = try XCTUnwrap(env.store.snapshot.groups.first?.id)
        try env.store.associateGroup(id: groupID, with: actual)
        try env.store.registerVerifiedWork(reference(74, "RJ123456"))
        XCTAssertEqual(env.store.snapshot.groups.first?.resolvedWork, actual)
        XCTAssertTrue(env.store.snapshot.groups.first?.isManuallyAssociated == true)
    }

    func testManualAssetSelectionIsNotRevokedByLaterRJLookupAmbiguity() async throws {
        let env = try environment(packages: ["one": ["01.lrc": verse]])
        defer { try? FileManager.default.removeItem(at: env.root) }
        let chosen = reference(73, "RJ123456")
        try env.store.registerVerifiedWork(chosen)
        let report = try await env.store.importArchive(url: archive("RJ123456.zip", token: "one", in: env.root))
        let track = context(chosen, ["01.mp3"])
        let assetID = SubtitleContentHash.string(verse)
        try env.store.setSelection(.asset(assetID), for: track)
        try env.store.registerVerifiedWork(reference(74, "RJ123456"))
        XCTAssertEqual(env.store.snapshot.groups.first?.resolvedWork, chosen)
        XCTAssertEqual(env.store.resolution(for: track, remoteURL: nil).selection, .asset(assetID))
        try env.store.removePackage(id: report.packageID)
        XCTAssertTrue(env.store.snapshot.bindings.isEmpty, "A manual choice is not an independent retained source.")
    }

    func testOuterPackageVersionCluesCannotBeErasedByRJInheritanceOrPackageDeduplication() async throws {
        let env = try environment(packages: ["same": ["01.lrc": verse]])
        defer { try? FileManager.default.removeItem(at: env.root) }
        let work = reference(73, "RJ123456")
        try env.store.registerVerifiedWork(work)
        let se = try await env.store.importArchive(url: archive("RJ123456 SE.zip", token: "same", in: env.root))
        let noSE = try await env.store.importArchive(url: archive("RJ123456 NoSE.zip", token: "same", in: env.root))
        XCTAssertNotEqual(se.packageID, noSE.packageID)
        XCTAssertEqual(env.store.snapshot.assets.count, 1)
        XCTAssertEqual(env.store.snapshot.entries.count, 2)
        let result = env.store.resolution(for: context(work, ["01.mp3"]), remoteURL: nil)
        XCTAssertEqual(result.status, .needsSelection)
        XCTAssertNil(result.source)
        XCTAssertEqual(result.candidates.count, 1)
    }

    func testUnknownWorkAndLegacyEncodingRemainRecoverable() async throws {
        let legacy = try XCTUnwrap("[00:01.00]こんにちは".data(using: .shiftJIS))
        let env = try environment(packages: ["one": ["01.lrc": legacy]])
        defer { try? FileManager.default.removeItem(at: env.root) }
        let input = try archive("unlabelled.zip", token: "one", in: env.root)
        let report = try await env.store.importArchive(url: input)
        XCTAssertTrue(report.diagnostics.isEmpty)
        let assetID = SubtitleContentHash.string(legacy)
        XCTAssertEqual(try Data(contentsOf: localURL(env.store.assetSource(id: assetID))), legacy)
        XCTAssertEqual(env.store.snapshot.assets.first?.encoding, .shiftJIS)
        XCTAssertNil(env.store.snapshot.assets.first?.parseIssue)
        XCTAssertNil(env.store.snapshot.groups.first?.resolvedWork)
        let groupID = try XCTUnwrap(env.store.snapshot.groups.first?.id)
        let work = reference(73, "RJ123456")
        try env.store.associateGroup(id: groupID, with: work)
        try await env.store.setEncoding(.shiftJIS, assetID: assetID)
        _ = try await env.store.importArchive(url: input)
        let reopened = SubtitleLibraryStore(directory: env.library)
        XCTAssertEqual(reopened.snapshot.assets.first?.encoding, .shiftJIS)
        XCTAssertNil(reopened.snapshot.assets.first?.parseIssue)
        XCTAssertTrue(reopened.snapshot.assets.first?.isSynchronized == true)
        XCTAssertEqual(reopened.resolution(for: context(work, ["01.mp3"]), remoteURL: nil).source?.encoding, .shiftJIS)
    }

    func testSameNameServerDirectoriesHaveSeparateSelectionsAndNeverAutoAttachLocalSubtitle() async throws {
        let env = try environment(packages: ["one": ["Disc/01.lrc": verse]])
        defer { try? FileManager.default.removeItem(at: env.root) }
        let work = reference(73, "RJ123456")
        try env.store.registerVerifiedWork(work)
        _ = try await env.store.importArchive(url: archive("RJ123456.zip", token: "one", in: env.root))
        var first = context(work, ["Disc", "01.mp3"])
        first.scopeDisambiguator = "stable-folder-one"
        var second = context(work, ["Disc", "01.mp3"])
        second.scopeDisambiguator = "stable-folder-two"
        XCTAssertNotEqual(first.stableKey, second.stableKey)
        XCTAssertEqual(env.store.resolution(for: first, remoteURL: nil).status, .needsSelection)
        XCTAssertNil(env.store.resolution(for: first, remoteURL: nil).source)
        XCTAssertNil(env.store.resolution(for: second, remoteURL: nil).source)
        let id = SubtitleContentHash.string(verse)
        try env.store.setSelection(.asset(id), for: first)
        try env.store.setSelection(.disabled, for: second)
        let reopened = SubtitleLibraryStore(directory: env.library)
        XCTAssertEqual(reopened.resolution(for: first, remoteURL: nil).selection, .asset(id))
        XCTAssertEqual(reopened.resolution(for: second, remoteURL: nil).status, .disabled)
    }

    func testCorruptIndexNeverBecomesAnEmptyWritableLibrary() throws {
        let env = try environment(packages: [:])
        defer { try? FileManager.default.removeItem(at: env.root) }
        let index = env.library.appendingPathComponent("Index/library.json")
        let corrupt = Data("{ this is not a valid index".utf8)
        try corrupt.write(to: index)
        let store = SubtitleLibraryStore(directory: env.library)
        XCTAssertNotNil(store.error)
        XCTAssertThrowsError(try store.registerVerifiedWork(reference(1, "RJ123456")))
        XCTAssertEqual(try Data(contentsOf: index), corrupt)
    }

    func testDiscardUnreadableLibraryPreservesIndexAsideAndRestoresWritability() async throws {
        let env = try environment(packages: ["one": ["01.lrc": verse]])
        defer { try? FileManager.default.removeItem(at: env.root) }
        _ = try await env.store.importArchive(url: archive("RJ123456.zip", token: "one", in: env.root))
        let assetID = SubtitleContentHash.string(verse)
        let indexDirectory = env.library.appendingPathComponent("Index")
        let indexURL = indexDirectory.appendingPathComponent("library.json")
        let assetsDirectory = env.library.appendingPathComponent("Assets")
        let assetURL = assetsDirectory.appendingPathComponent("\(assetID).lrc")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: assetsDirectory.path), ["\(assetID).lrc"])
        let corrupt = Data("{ this is not a valid index".utf8)
        try corrupt.write(to: indexURL, options: .atomic)

        let broken = SubtitleLibraryStore(directory: env.library, importService: env.service)
        XCTAssertNotNil(broken.error)
        XCTAssertTrue(broken.isStorageUnavailable)
        // 修复前连删除都被只读门槛拒绝，这正是修复入口存在的原因。
        XCTAssertThrowsError(try broken.removeAllSubtitles())
        XCTAssertThrowsError(try broken.registerVerifiedWork(reference(73, "RJ123456")))

        let result = try broken.discardUnreadableLibrary()
        let preserved = try XCTUnwrap(result)
        XCTAssertFalse(broken.isStorageUnavailable)
        XCTAssertNil(broken.error)
        XCTAssertTrue(broken.snapshot.packages.isEmpty)
        XCTAssertTrue(broken.snapshot.entries.isEmpty)
        XCTAssertTrue(broken.snapshot.assets.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: indexURL.path))
        XCTAssertTrue(preserved.lastPathComponent.hasPrefix("library.json.unreadable-"))
        XCTAssertTrue(preserved.path.hasPrefix(indexDirectory.path))
        XCTAssertEqual(try Data(contentsOf: preserved), corrupt)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: indexDirectory.path), [preserved.lastPathComponent])
        // 修复只移动索引：Assets/ 的字节必须原样保留，用户重新导入时可以直接复用。
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: assetsDirectory.path), ["\(assetID).lrc"])
        XCTAssertEqual(try Data(contentsOf: assetURL), verse)

        // 删除与写入重新可用，并且不再被 storageFailure 挡住。
        XCTAssertNoThrow(try broken.removeAllSubtitles())
        XCTAssertNoThrow(try broken.removeEntries(ids: ["already-removed-entry"]))
        let work = reference(73, "RJ123456")
        try broken.registerVerifiedWork(work)
        XCTAssertEqual(broken.snapshot.verifiedWorks, [work])
        let indexFiles = Set(try FileManager.default.contentsOfDirectory(atPath: indexDirectory.path))
        XCTAssertEqual(indexFiles, Set<String>([preserved.lastPathComponent, "library.json"]))
        XCTAssertEqual(try Data(contentsOf: assetURL), verse)
    }

    func testDiscardUnreadableLibraryRefusesWhenIndexIsReadable() async throws {
        let env = try environment(packages: ["one": ["01.lrc": verse]])
        defer { try? FileManager.default.removeItem(at: env.root) }
        _ = try await env.store.importArchive(url: archive("RJ123456.zip", token: "one", in: env.root))
        let indexDirectory = env.library.appendingPathComponent("Index")
        let indexURL = indexDirectory.appendingPathComponent("library.json")
        let indexBytes = try Data(contentsOf: indexURL)
        XCTAssertFalse(env.store.isStorageUnavailable)
        XCTAssertNil(env.store.error)
        do {
            _ = try env.store.discardUnreadableLibrary()
            XCTFail("A healthy library must never be discarded.")
        } catch SubtitleLibraryError.unavailable {
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        XCTAssertEqual(try Data(contentsOf: indexURL), indexBytes)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: indexDirectory.path), ["library.json"])
        XCTAssertEqual(env.store.snapshot.entries.count, 1)
        XCTAssertEqual(env.store.revision, 1)
        XCTAssertEqual(try Data(contentsOf: localURL(env.store.assetSource(id: SubtitleContentHash.string(verse)))), verse)
    }

    func testTemporaryPickerCopyDiscardsOnlyAppOwnedCopies() throws {
        let env = try environment(packages: [:])
        defer { try? FileManager.default.removeItem(at: env.root) }
        let owned = env.root.appendingPathComponent("picker-copy.zip")
        try Data("copy".utf8).write(to: owned)
        XCTAssertTrue(SubtitleArchivePickerTemporaryCopy.discard(owned, temporaryDirectory: env.root))
        XCTAssertFalse(FileManager.default.fileExists(atPath: owned.path))
        XCTAssertFalse(SubtitleArchivePickerTemporaryCopy.discard(owned, temporaryDirectory: env.root),
                       "A missing copy is not an error, only a no-op")

        // 目录本身与目录外的文件（例如文件提供器里的原件）永远不能被删除。
        XCTAssertFalse(SubtitleArchivePickerTemporaryCopy.discard(env.root, temporaryDirectory: env.root))
        XCTAssertTrue(FileManager.default.fileExists(atPath: env.root.path))
        let outsider = env.root.appendingPathComponent("provider-original.zip")
        try Data("original".utf8).write(to: outsider)
        XCTAssertFalse(SubtitleArchivePickerTemporaryCopy.discard(outsider, temporaryDirectory: env.root.appendingPathComponent("Elsewhere")))
        XCTAssertTrue(FileManager.default.fileExists(atPath: outsider.path))
    }

    func testOutOfRangeStoredByteCountsLockIndexWithoutOverflowOrRewritingData() async throws {
        let env = try environment(packages: ["one": ["01.lrc": verse, "02.lrc": otherVerse]])
        defer { try? FileManager.default.removeItem(at: env.root) }
        _ = try await env.store.importArchive(url: archive("RJ123456.zip", token: "one", in: env.root))
        XCTAssertEqual(env.store.assetByteCount, Int64(verse.count + otherVerse.count))
        var invalid = env.store.snapshot
        for (index, count) in [Int64.max, Int64(1)].enumerated() {
            let asset = invalid.assets[index]
            invalid.assets[index] = SubtitleLibraryAsset(id: asset.id, relativeStoragePath: asset.relativeStoragePath,
                byteCount: count, format: asset.format, isSynchronized: asset.isSynchronized)
        }
        let indexURL = env.library.appendingPathComponent("Index/library.json")
        let bytes = try JSONEncoder().encode(invalid)
        try bytes.write(to: indexURL, options: .atomic)
        let rejected = SubtitleLibraryStore(directory: env.library)
        XCTAssertNotNil(rejected.error)
        XCTAssertEqual(rejected.assetByteCount, 0)
        XCTAssertThrowsError(try rejected.registerVerifiedWork(reference(73, "RJ123456")))
        XCTAssertEqual(try Data(contentsOf: indexURL), bytes)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: env.library.appendingPathComponent("Assets").path).count, 2)
    }

    func testFailedCommitPreservesPreviousIndexAssetsAndSelection() async throws {
        let env = try environment(packages: ["one": ["01.lrc": verse], "two": ["02.lrc": otherVerse]])
        defer { try? FileManager.default.removeItem(at: env.root) }
        let work = reference(73, "RJ123456")
        try env.store.registerVerifiedWork(work)
        _ = try await env.store.importArchive(url: archive("RJ123456.zip", token: "one", in: env.root))
        let selected = SubtitleContentHash.string(verse)
        let track = context(work, ["01.mp3"])
        try env.store.setSelection(.asset(selected), for: track)
        let before = try Data(contentsOf: env.library.appendingPathComponent("Index/library.json"))
        let failing = SubtitleLibraryStore(directory: env.library, importService: env.service) { _, _ in throw TestFailure.injectedWrite }
        do {
            _ = try await failing.importArchive(url: archive("RJ123456.7z", token: "two", in: env.root))
            XCTFail("An index write failure must propagate.")
        } catch TestFailure.injectedWrite {}
        XCTAssertEqual(try Data(contentsOf: env.library.appendingPathComponent("Index/library.json")), before)
        XCTAssertEqual(failing.snapshot.assets.count, 1)
        XCTAssertEqual(failing.resolution(for: track, remoteURL: nil).selection, .asset(selected))
        XCTAssertEqual(try Data(contentsOf: localURL(failing.assetSource(id: selected))), verse)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: env.library.appendingPathComponent("Assets").path).count, 1)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: env.library.appendingPathComponent("Imports").path).isEmpty)
    }

    func testRecoveryUsesCommittedIndexInsteadOfManifestPhase() async throws {
        for committed in [false, true] {
            let env = try environment(packages: ["one": ["01.lrc": verse]])
            defer { try? FileManager.default.removeItem(at: env.root) }
            let importID = UUID().uuidString
            let prepared = try await env.service.prepare(
                archiveURL: archive("RJ123456.zip", token: "one", in: env.root), libraryDirectory: env.library,
                importID: importID, existingAssets: [])
            if committed {
                let snapshot = SubtitleLibrarySnapshot(packages: [prepared.package], groups: prepared.groups,
                    assets: prepared.assets.map(\.asset), entries: prepared.entries)
                try JSONEncoder().encode(snapshot).write(to: env.library.appendingPathComponent("Index/library.json"), options: .atomic)
            }
            let recovered = SubtitleLibraryStore(directory: env.library)
            XCTAssertNil(recovered.error)
            XCTAssertEqual(recovered.snapshot.entries.count, committed ? 1 : 0)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: env.library.appendingPathComponent("Assets").path).count,
                           committed ? 1 : 0)
            XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: env.library.appendingPathComponent("Imports").path).isEmpty)
            if committed { XCTAssertNoThrow(try recovered.assetSource(id: SubtitleContentHash.string(verse))) }
        }
    }

    func testCancellationLeavesOriginalAndNoCommittedEntries() async throws {
        let env = try environment(packages: ["one": ["01.lrc": verse]])
        defer { try? FileManager.default.removeItem(at: env.root) }
        let slow = SubtitleImportService { _, _, _, _ in
            try await Task.sleep(nanoseconds: 60_000_000_000)
            return SubtitleArchiveExtraction(entries: [], diagnostics: [])
        }
        let store = SubtitleLibraryStore(directory: env.library, importService: slow)
        let input = try archive("RJ123456.zip", token: "one", in: env.root)
        let task = Task { try await store.importArchive(url: input) }
        while !store.isLoading { await Task.yield() }
        store.cancelImport()
        do {
            _ = try await task.value
            XCTFail("Cancellation must propagate.")
        } catch is CancellationError {}
        XCTAssertTrue(store.snapshot.entries.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: input.path))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: env.library.appendingPathComponent("Imports").path).isEmpty)
    }

    func testSeveralSourceGroupsAssociateInOneCommitAndMissingGroupDoesNotPartiallyChangeThem() async throws {
        let env = try environment(packages: ["collection": ["RJ123456/01.lrc": verse,
            "RJ654321/02.lrc": otherVerse, "RJ777777/03.lrc": verse]])
        defer { try? FileManager.default.removeItem(at: env.root) }
        _ = try await env.store.importArchive(url: archive("collection.zip", token: "collection", in: env.root))
        let untouchedRJ = try XCTUnwrap(SubtitleRJ.normalized("RJ777777"))
        let untouched = try XCTUnwrap(env.store.snapshot.groups.first { $0.detectedSourceID == untouchedRJ })
        let ids = Set(env.store.snapshot.groups.filter { $0.id != untouched.id }.map(\.id))
        let before = env.store.revision
        let work = reference(73, "RJ123456")
        try env.store.associateGroups(ids: ids, with: work)
        XCTAssertEqual(env.store.revision, before + 1)
        XCTAssertTrue(env.store.snapshot.groups.filter { ids.contains($0.id) }.allSatisfy {
            $0.resolvedWork == work && $0.isManuallyAssociated
        })
        XCTAssertEqual(env.store.snapshot.groups.first { $0.id == untouched.id }, untouched)
        let committed = env.store.snapshot
        XCTAssertThrowsError(try env.store.associateGroups(ids: ids.union(["missing"]), with: reference(99, "RJ999999")))
        XCTAssertEqual(env.store.snapshot.groups, committed.groups)
        XCTAssertEqual(env.store.snapshot.verifiedWorks, committed.verifiedWorks)
        XCTAssertEqual(env.store.revision, committed.revision)
    }

    func testWorkFileProjectionDeletesItsSourcesAndPreservesAnotherWorksSharedAsset() async throws {
        let env = try environment(packages: ["one": ["01.lrc": verse], "two": ["01.lrc": verse]])
        defer { try? FileManager.default.removeItem(at: env.root) }
        // Separate archive bytes contribute the same subtitle asset through independent sources.
        for (name, token) in [("RJ123456.zip", "one"), ("RJ123456.7z", "two"), ("RJ654321.zip", "one")] {
            _ = try await env.store.importArchive(url: archive(name, token: token, in: env.root))
        }
        let firstWork = reference(73, "RJ123456"), secondWork = reference(74, "RJ654321")
        try env.store.registerVerifiedWork(firstWork)
        try env.store.registerVerifiedWork(secondWork)
        let projection = SubtitleLibraryBrowseProjection(snapshot: env.store.snapshot)
        let folder = try XCTUnwrap(projection.folders.first { $0.sourceID == "RJ123456" })
        let file = try XCTUnwrap(projection.files(in: folder.groupIDs).first)
        XCTAssertEqual(file.entryIDs.count, 2)
        try env.store.removeEntries(ids: file.entryIDs)
        XCTAssertEqual(env.store.snapshot.entries.count, 1)
        XCTAssertEqual(env.store.snapshot.assets.count, 1)
        XCTAssertEqual(env.store.resolution(for: context(secondWork, ["01.mp3"]), remoteURL: nil).status, .ready)
        XCTAssertEqual(try Data(contentsOf: localURL(env.store.assetSource(id: file.assetID))), verse)
    }

    func testAPlayableSubtitleWithParseWarningsIsNotReportedAsParseFailure() async throws {
        let data = Data("[00:NaN]invalid synthetic timestamp\n[00:01.00]valid synthetic cue".utf8)
        let env = try environment(packages: ["one": ["01.lrc": data]])
        defer { try? FileManager.default.removeItem(at: env.root) }
        let work = reference(73, "RJ123456")
        try env.store.registerVerifiedWork(work)
        _ = try await env.store.importArchive(url: archive("RJ123456.zip", token: "one", in: env.root))
        XCTAssertNotNil(env.store.snapshot.assets.first?.parseIssue)
        let result = env.store.resolution(for: context(work, ["01.mp3"]), remoteURL: nil)
        XCTAssertEqual(result.status, .ready)
        XCTAssertNotNil(result.source)
        XCTAssertNil(result.diagnostic)
    }

    func testReassociationKeepsTheOpenFileScopeAndDeletionPreservesDestinationSources() async throws {
        let env = try environment(packages: ["one": ["01.lrc": verse],
                                             "two": ["01.lrc": verse, "02.lrc": otherVerse]])
        defer { try? FileManager.default.removeItem(at: env.root) }
        let oldWork = reference(73, "RJ123456"), destination = reference(74, "RJ654321")
        for work in [oldWork, destination] { try env.store.registerVerifiedWork(work) }
        _ = try await env.store.importArchive(url: archive("RJ123456.zip", token: "one", in: env.root))
        _ = try await env.store.importArchive(url: archive("RJ654321.zip", token: "two", in: env.root))
        let original = SubtitleLibraryBrowseProjection(snapshot: env.store.snapshot)
        let scope = try XCTUnwrap(original.folders.first { $0.sourceID == oldWork.sourceID }).groupIDs
        let sharedID = SubtitleContentHash.string(verse)
        try env.store.setSelection(.asset(sharedID), for: context(oldWork, ["01.mp3"]))
        try env.store.setSelection(.asset(sharedID), for: context(destination, ["01.mp3"]))

        try env.store.associateGroups(ids: scope, with: destination)
        let projection = SubtitleLibraryBrowseProjection(snapshot: env.store.snapshot)
        XCTAssertEqual(projection.folders.count, 1)
        let opened = try XCTUnwrap(projection.folder(containing: scope))
        XCTAssertEqual(opened.title, destination.title)
        XCTAssertEqual(opened.groupIDs, scope)
        XCTAssertEqual(opened.fileCount, 1)
        XCTAssertEqual(projection.folders.first?.fileCount, 2)
        XCTAssertFalse(env.store.snapshot.bindings.contains { $0.context.workID == oldWork.workID })
        let file = try XCTUnwrap(projection.files(in: opened.groupIDs).first)
        try env.store.removeEntries(ids: file.entryIDs)
        XCTAssertEqual(env.store.snapshot.entries.count, 2)
        XCTAssertEqual(env.store.resolution(for: context(destination, ["01.mp3"]), remoteURL: nil).selection,
                       .asset(sharedID))
        XCTAssertEqual(try Data(contentsOf: localURL(env.store.assetSource(id: sharedID))), verse)
    }

    func testLargeCollectionImportsFourThousandWorksAndBatchesVerifiedLookup() async throws {
        let workCount = 4_000
        var files: [String: Data] = [:]
        for index in 0..<workCount {
            let rj = String(format: "RJ%08d", 1_000_000 + index)
            let shared = Data("[00:01.00]Synthetic work \(index) first cue".utf8)
            files["\(rj)/MP3/01.lrc"] = shared
            files["\(rj)/WAV/01.lrc"] = shared
            files["\(rj)/MP3/02.lrc"] = Data("[00:01.00]Synthetic work \(index) second cue".utf8)
        }
        let env = try environment(packages: ["large": files])
        defer { try? FileManager.default.removeItem(at: env.root) }
        var writes = 0
        let store = SubtitleLibraryStore(directory: env.library, importService: env.service) { data, url in
            writes += 1
            try data.write(to: url, options: .atomic)
        }
        let importStarted = ProcessInfo.processInfo.systemUptime
        let report = try await store.importArchive(url: archive("collection.zip", token: "large", in: env.root))
        let importSeconds = ProcessInfo.processInfo.systemUptime - importStarted
        XCTAssertEqual(report.workGroups, workCount)
        XCTAssertEqual(store.snapshot.entries.count, workCount * 3)
        XCTAssertEqual(store.snapshot.assets.count, workCount * 2)
        XCTAssertEqual(writes, 1)

        var failedRequests = 0
        let lookupPolicy = SubtitleWorkLookup.Policy(minimumRequestInterval: 0, checkpointSize: Int.max)
        let failure = await SubtitleWorkLookup.resolvePending(in: store, policy: lookupPolicy) { _ in
            failedRequests += 1
            throw TestFailure.injectedLookup
        }
        XCTAssertFalse(failure.isEmpty)
        XCTAssertTrue((1...4).contains(failedRequests), "A connection failure must stop the collection-wide request queue")
        XCTAssertEqual(store.snapshot.entries.count, workCount * 3)
        XCTAssertEqual(writes, 1)

        var requests = 0, active = 0, peak = 0
        let lookupStarted = ProcessInfo.processInfo.systemUptime
        let issues = await SubtitleWorkLookup.resolvePending(in: store, policy: lookupPolicy) { identifier in
            requests += 1
            active += 1
            peak = max(peak, active)
            defer { active -= 1 }
            try await Task.sleep(for: .microseconds(250))
            let workID = try XCTUnwrap(Int(identifier.dropFirst(2)))
            return .init(works: [.init(workID: workID, sourceID: identifier,
                                      title: "Synthetic \(identifier)")], hasNextPage: false)
        }
        let lookupSeconds = ProcessInfo.processInfo.systemUptime - lookupStarted
        XCTAssertTrue(issues.isEmpty)
        XCTAssertEqual(requests, workCount)
        XCTAssertLessThanOrEqual(peak, 4)
        XCTAssertGreaterThan(peak, 1)
        XCTAssertEqual(store.snapshot.groups.filter { $0.resolvedWork != nil }.count, workCount)
        XCTAssertEqual(store.snapshot.verifiedWorks.count, workCount)
        XCTAssertEqual(writes, 2, "All confirmed work metadata must be committed together")
        let indexURL = env.library.appendingPathComponent("Index/library.json")
        let indexBytes = try XCTUnwrap(indexURL.resourceValues(forKeys: [.fileSizeKey]).fileSize)
        let reopened = SubtitleLibraryStore(directory: env.library, importService: env.service)
        XCTAssertNil(reopened.error)
        XCTAssertEqual(reopened.snapshot.entries.count, workCount * 3)
        XCTAssertEqual(reopened.snapshot.groups.filter { $0.resolvedWork != nil }.count, workCount)
        print("SUBTITLE_SCALE works=\(workCount) entries=\(store.snapshot.entries.count) assets=\(store.snapshot.assets.count) import_seconds=\(String(format: "%.3f", importSeconds)) lookup_seconds=\(String(format: "%.3f", lookupSeconds)) index_bytes=\(indexBytes) index_writes=\(writes) peak_requests=\(peak)")
    }

    func testRealLargeCollisionArchivePreservesSourcesAndRestoresOnlyTheRemovedOccurrence() async throws {
        let input = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "bulk-name-collisions.zip",
                                                           withExtension: nil, subdirectory: "SubtitleArchives"))
        let env = try environment(packages: [:])
        defer { try? FileManager.default.removeItem(at: env.root) }
        // This integration uses the production ZIP decoder, not the environment's injected extractor.
        let store = SubtitleLibraryStore(directory: env.library)
        let work = reference(77, "RJ777777")
        try store.registerVerifiedWork(work)
        let start = ProcessInfo.processInfo.systemUptime
        let first = try await store.importArchive(url: input)
        let importSeconds = ProcessInfo.processInfo.systemUptime - start
        XCTAssertEqual(first.addedEntries, 20_018)
        XCTAssertEqual(store.snapshot.entries.count, 20_018)
        XCTAssertEqual(store.snapshot.groups.count, 5_005)
        XCTAssertEqual(store.snapshot.assets.count, 12)
        XCTAssertFalse(first.diagnostics.isEmpty)
        let originalIDs = Set(store.snapshot.entries.map(\.id))
        XCTAssertEqual(originalIDs.count, 20_018)
        XCTAssertEqual(Set(store.snapshot.entries.map { Data($0.originalPath.utf8) }).count, 20_014)

        func entries(at path: String) -> [SubtitleLibraryEntry] {
            store.snapshot.entries.filter { $0.originalPath.utf8.elementsEqual(path.utf8) }
                .sorted { $0.occurrence < $1.occurrence }
        }
        let repeated = entries(at: "RJ777777/repeated.lrc")
        XCTAssertEqual(repeated.map(\.occurrence), [0, 1, 2])
        let firstCopy = try XCTUnwrap(repeated.first)
        let secondCopy = try XCTUnwrap(repeated.dropFirst().first)
        let differentCopy = try XCTUnwrap(repeated.last)
        XCTAssertEqual(firstCopy.id, SubtitleContentHash.identity([first.packageID, firstCopy.originalPath]))
        XCTAssertEqual(firstCopy.assetID, secondCopy.assetID)
        XCTAssertNotEqual(firstCopy.assetID, differentCopy.assetID)
        let nfc = try XCTUnwrap(entries(at: "RJ777777/Caf\u{e9}/01.lrc").first)
        let nfd = try XCTUnwrap(entries(at: "RJ777777/Cafe\u{301}/01.lrc").first)
        XCTAssertNotEqual(nfc.id, nfd.id)
        XCTAssertNotEqual(nfc.assetID, nfd.assetID)
        XCTAssertEqual([nfc.occurrence, nfd.occurrence], [0, 1])
        let nested = entries(at: "same.zip/RJ888888/01.lrc")
        XCTAssertEqual(nested.map(\.occurrence), [0, 1, 2])
        XCTAssertEqual(Set(nested.map(\.assetID)).count, 3)
        let resolution = store.resolution(for: context(work, ["Caf\u{e9}", "01.mp3"]), remoteURL: nil)
        XCTAssertEqual(resolution.status, .needsSelection)
        XCTAssertEqual(resolution.candidates.filter(\.isAutomaticMatch).count, 2)

        let rows = store.browseProjection.files(in: [firstCopy.groupID])
        let sharedRow = try XCTUnwrap(rows.first { $0.assetID == firstCopy.assetID })
        XCTAssertEqual(sharedRow.entryIDs, [firstCopy.id, secondCopy.id])
        XCTAssertTrue(rows.contains { $0.assetID == differentCopy.assetID })
        try store.removeEntries(ids: [secondCopy.id])
        XCTAssertEqual(store.snapshot.entries.count, 20_017)
        XCTAssertEqual(store.snapshot.assets.count, 12)
        let reimportStart = ProcessInfo.processInfo.systemUptime
        let restored = try await store.importArchive(url: input)
        let reimportSeconds = ProcessInfo.processInfo.systemUptime - reimportStart
        XCTAssertTrue(restored.wasAlreadyImported)
        XCTAssertEqual(restored.addedEntries, 1)
        XCTAssertEqual(restored.addedAssets, 0)
        XCTAssertEqual(Set(store.snapshot.entries.map(\.id)), originalIDs)
        XCTAssertEqual(store.snapshot.packages.count, 1)
        let reopened = SubtitleLibraryStore(directory: env.library)
        XCTAssertNil(reopened.error)
        XCTAssertEqual(Set(reopened.snapshot.entries.map(\.id)), originalIDs)
        XCTAssertTrue(reopened.snapshot.entries.contains { $0.originalPath.utf8.elementsEqual(nfd.originalPath.utf8) })
        for asset in reopened.snapshot.assets {
            let bytes = try Data(contentsOf: localURL(reopened.assetSource(id: asset.id)))
            XCTAssertEqual(SubtitleContentHash.string(bytes), asset.id)
        }
        print("SUBTITLE_COLLISIONS groups=\(reopened.snapshot.groups.count) entries=\(reopened.snapshot.entries.count) assets=\(reopened.snapshot.assets.count) import_seconds=\(String(format: "%.3f", importSeconds)) reimport_seconds=\(String(format: "%.3f", reimportSeconds)) restored_entries=\(restored.addedEntries)")
    }

    func testLegacyEntryIDsAndNoncontiguousOccurrencesHaveOnePersistentIdentityContract() async throws {
        let packageID = String(repeating: "a", count: 64)
        let path = "RJ123456/Cafe\u{301}/01.lrc"
        let oldID = SubtitleContentHash.identity([packageID, path])
        let legacy: [String: Any] = ["id": oldID, "packageID": packageID, "groupID": String(repeating: "b", count: 64),
                                    "assetID": String(repeating: "c", count: 64), "originalPath": path,
                                    "relativeTrackPath": "Cafe\u{301}/01.lrc"]
        let decoded = try JSONDecoder().decode(SubtitleLibraryEntry.self, from: JSONSerialization.data(withJSONObject: legacy))
        XCTAssertEqual(decoded.occurrence, 0)
        XCTAssertEqual(decoded.id, SubtitleLibraryEntry.stableID(packageID: packageID, originalPath: path))
        let encoded = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(decoded)) as? [String: Any])
        XCTAssertNil(encoded["occurrence"])
        XCTAssertNotEqual(decoded.id, SubtitleLibraryEntry.stableID(packageID: packageID,
                                                                   originalPath: path.precomposedStringWithCanonicalMapping))

        let env = try environment(packages: [:])
        defer { try? FileManager.default.removeItem(at: env.root) }
        let bytes = verse
        let service = SubtitleImportService { _, destination, _, _ in
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
            let file = destination.appendingPathComponent("member-8")
            try bytes.write(to: file)
            return SubtitleArchiveExtraction(entries: [.init(relativePath: "RJ123456/01.lrc", fileURL: file,
                byteCount: Int64(bytes.count), occurrence: 7)], diagnostics: [])
        }
        let store = SubtitleLibraryStore(directory: env.library, importService: service)
        _ = try await store.importArchive(url: archive("gap.zip", token: "synthetic-gap", in: env.root))
        let entry = try XCTUnwrap(store.snapshot.entries.first)
        XCTAssertEqual(entry.occurrence, 7, "Filtered physical members may leave gaps in occurrence numbering")
        XCTAssertEqual(entry.id, SubtitleLibraryEntry.stableID(packageID: entry.packageID,
                                                               originalPath: entry.originalPath, occurrence: 7))
        XCTAssertNil(SubtitleLibraryStore(directory: env.library).error)
        var invalid = store.snapshot
        invalid.entries[0].occurrence = 8
        let corrupted = try JSONEncoder().encode(invalid)
        let indexURL = env.library.appendingPathComponent("Index/library.json")
        try corrupted.write(to: indexURL, options: .atomic)
        let rejected = SubtitleLibraryStore(directory: env.library)
        XCTAssertNotNil(rejected.error)
        XCTAssertEqual(try Data(contentsOf: indexURL), corrupted)
        XCTAssertNoThrow(try store.assetSource(id: entry.assetID))
    }

    func testBackgroundDeletionPreservesConcurrentOffsetsAndSharedSources() async throws {
        let env = try environment(packages: ["one": [
            "RJ123456/01.lrc": verse, "RJ123456/02.lrc": otherVerse, "RJ654321/01.lrc": verse
        ]])
        defer { try? FileManager.default.removeItem(at: env.root) }
        let first = reference(73, "RJ123456"), second = reference(74, "RJ654321")
        try env.store.registerVerifiedWork(first)
        try env.store.registerVerifiedWork(second)
        let input = try archive("collection.zip", token: "one", in: env.root)
        _ = try await env.store.importArchive(url: input)
        let shared = SubtitleContentHash.string(verse)
        let firstContext = context(first, ["01.mp3"]), secondContext = context(second, ["01.mp3"])
        try env.store.setSelection(.asset(shared), for: firstContext)
        try env.store.setSelection(.asset(shared), for: secondContext)
        let removed = Set(env.store.snapshot.entries.filter { $0.originalPath.hasPrefix("RJ123456/") }.map(\.id))
        XCTAssertEqual(removed.count, 2)
        let orphanURL = try localURL(env.store.assetSource(id: SubtitleContentHash.string(otherVerse)))
        let beforeRevision = env.store.revision
        let gate = BackgroundPreparationGate()
        env.store._testBeforeBackgroundPreparation = {
            XCTAssertFalse(Thread.isMainThread)
            await gate.pauseFirst()
        }
        let deletion = Task { try await env.store.removeEntriesInBackground(ids: removed) }
        await gate.waitForEntry()
        defer { Task { await gate.release() } }
        XCTAssertTrue(env.store.isRemoving)
        XCTAssertThrowsError(try env.store.removeAllSubtitles())
        do {
            try await env.store.removeEntriesInBackground(ids: removed)
            XCTFail("Only one deletion may own asset cleanup.")
        } catch is SubtitleLibraryError {}
        do {
            _ = try await env.store.importArchive(url: input)
            XCTFail("An import must not install assets while deletion owns cleanup.")
        } catch is SubtitleLibraryError {}
        try env.store.setOffset(1.25, for: secondContext)
        await gate.release()
        try await deletion.value
        let attempts = await gate.attempts
        XCTAssertEqual(attempts, 2, "A concurrent metadata commit requires fresh background preparation")
        XCTAssertEqual(env.store.revision, beforeRevision + 2)
        XCTAssertFalse(env.store.isRemoving)
        XCTAssertFalse(env.store.snapshot.entries.contains { removed.contains($0.id) })
        XCTAssertEqual(env.store.snapshot.entries.count, 1)
        XCTAssertEqual(env.store.resolution(for: secondContext, remoteURL: nil).offset, 1.25)
        XCTAssertEqual(env.store.resolution(for: secondContext, remoteURL: nil).selection, .asset(shared))
        XCTAssertFalse(env.store.snapshot.bindings.contains { $0.context.workID == first.workID })
        XCTAssertEqual(try Data(contentsOf: localURL(env.store.assetSource(id: shared))), verse)
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphanURL.path))
        XCTAssertEqual(env.store.browseProjection.folders.map(\.fileCount), [1])
        let reopened = SubtitleLibraryStore(directory: env.library)
        XCTAssertEqual(reopened.snapshot.entries, env.store.snapshot.entries)
        XCTAssertEqual(reopened.resolution(for: secondContext, remoteURL: nil).offset, 1.25)
    }

    func testCancelledBackgroundDeletionDoesNotPublishOrReclaim() async throws {
        let env = try environment(packages: ["one": ["01.lrc": verse]])
        defer { try? FileManager.default.removeItem(at: env.root) }
        _ = try await env.store.importArchive(url: archive("RJ123456.zip", token: "one", in: env.root))
        let before = env.store.snapshot
        let indexURL = env.library.appendingPathComponent("Index/library.json")
        let indexBytes = try Data(contentsOf: indexURL)
        let gate = BackgroundPreparationGate()
        env.store._testBeforeBackgroundPreparation = { await gate.pauseFirst() }
        let deletion = Task { try await env.store.removeEntriesInBackground(ids: Set(before.entries.map(\.id))) }
        await gate.waitForEntry()
        deletion.cancel()
        await gate.release()
        do {
            try await deletion.value
            XCTFail("Cancellation during preparation must leave the committed index intact.")
        } catch is CancellationError {}
        XCTAssertFalse(env.store.isRemoving)
        XCTAssertEqual(env.store.revision, before.revision)
        XCTAssertEqual(env.store.snapshot.entries, before.entries)
        XCTAssertEqual(try Data(contentsOf: indexURL), indexBytes)
        XCTAssertNoThrow(try env.store.assetSource(id: SubtitleContentHash.string(verse)))
    }

    func testBackgroundDeletionKeepsCommitFailureAtomicAndCleanupFailureVisible() async throws {
        let env = try environment(packages: ["one": ["01.lrc": verse]])
        defer { try? FileManager.default.removeItem(at: env.root) }
        _ = try await env.store.importArchive(url: archive("RJ123456.zip", token: "one", in: env.root))
        let before = env.store.snapshot
        let selected = Set(before.entries.map(\.id))
        let indexURL = env.library.appendingPathComponent("Index/library.json")
        let indexBytes = try Data(contentsOf: indexURL)
        var reclaimed = 0
        let failing = SubtitleLibraryStore(directory: env.library, importService: env.service,
            reclaimAssets: { _, _ in reclaimed += 1 }, writeIndex: { _, _ in throw TestFailure.injectedWrite })
        do {
            try await failing.removeEntriesInBackground(ids: selected)
            XCTFail("The failed atomic write must propagate.")
        } catch TestFailure.injectedWrite {}
        XCTAssertFalse(failing.isRemoving)
        XCTAssertEqual(failing.snapshot.entries, before.entries)
        XCTAssertEqual(failing.revision, before.revision)
        XCTAssertEqual(reclaimed, 0)
        XCTAssertEqual(try Data(contentsOf: indexURL), indexBytes)
        let assetURL = try localURL(failing.assetSource(id: SubtitleContentHash.string(verse)))
        let cleanupFailure = SubtitleLibraryStore(directory: env.library, importService: env.service,
            reclaimAssets: { _, committed in
                XCTAssertTrue(Thread.isMainThread, "Existing injected cleanup closures keep their actor contract")
                XCTAssertTrue(committed.entries.isEmpty)
                throw TestFailure.injectedCleanup
            })
        try await cleanupFailure.removeEntriesInBackground(ids: selected)
        XCTAssertFalse(cleanupFailure.isRemoving)
        XCTAssertTrue(cleanupFailure.snapshot.entries.isEmpty)
        XCTAssertTrue(cleanupFailure.error?.contains("尚未回收") == true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: assetURL.path))
        let recovered = SubtitleLibraryStore(directory: env.library)
        XCTAssertNil(recovered.error)
        XCTAssertTrue(recovered.snapshot.entries.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: assetURL.path))
    }

    func testBackgroundDeletionOfStaleSelectionsDoesNotWrite() async throws {
        let env = try environment(packages: ["one": ["01.lrc": verse]])
        defer { try? FileManager.default.removeItem(at: env.root) }
        _ = try await env.store.importArchive(url: archive("RJ123456.zip", token: "one", in: env.root))
        var writes = 0, reclaims = 0
        let store = SubtitleLibraryStore(directory: env.library, importService: env.service,
            reclaimAssets: { _, _ in reclaims += 1 }, writeIndex: { _, _ in writes += 1 })
        let before = store.snapshot
        try await store.removeEntriesInBackground(ids: [])
        try await store.removeEntriesInBackground(ids: ["already-removed-entry"])
        XCTAssertFalse(store.isRemoving)
        XCTAssertEqual(writes, 0)
        XCTAssertEqual(reclaims, 0)
        XCTAssertEqual(store.revision, before.revision)
        XCTAssertEqual(store.snapshot.entries, before.entries)
    }

    func testImportCoordinatorContinuesAfterPresentingTaskIsCancelled() async throws {
        let env = try environment(packages: ["one": ["01.lrc": verse]])
        defer { try? FileManager.default.removeItem(at: env.root) }
        let input = try archive("RJ123456.zip", token: "one", in: env.root)
        let gate = BackgroundPreparationGate()
        env.store._testBeforeBackgroundPreparation = { await gate.pauseFirst() }
        let coordinator = env.store.importCoordinator
        let work = reference(73, "RJ123456")
        var lookupCalls = 0
        var operation: Task<Void, Never>?
        let presentingTask = Task { @MainActor in
            operation = coordinator.startImport(url: input, lookup: { library, progress in
                lookupCalls += 1
                XCTAssertFalse(library.isLoading)
                XCTAssertEqual(library.snapshot.entries.count, 1)
                progress?("正在核验测试作品")
                do {
                    try await library.registerVerifiedWorks([work])
                    return []
                } catch { return [error.localizedDescription] }
            })
            do { try await Task.sleep(for: .seconds(60)) } catch is CancellationError { }
            catch { XCTFail("Unexpected presenting task error: \(error)") }
        }
        await gate.waitForEntry()
        presentingTask.cancel()
        await presentingTask.value
        let importTask = try XCTUnwrap(operation)
        XCTAssertTrue(coordinator === env.store.importCoordinator)
        XCTAssertTrue(coordinator.isRunning)
        XCTAssertTrue(env.store.isLoading)
        XCTAssertNil(coordinator.startImport(url: input, lookup: nil), "A reopened page must use the existing task")
        await gate.release()
        await importTask.value
        XCTAssertFalse(coordinator.isRunning)
        XCTAssertNil(coordinator.errorMessage)
        XCTAssertNil(coordinator.statusMessage)
        XCTAssertEqual(lookupCalls, 1)
        XCTAssertEqual(env.store.snapshot.groups.first?.resolvedWork, work)
        XCTAssertFalse(coordinator.hasPendingWorks)
        let reopened = SubtitleLibraryStore(directory: env.library)
        XCTAssertEqual(reopened.snapshot.entries.count, 1)
        XCTAssertEqual(reopened.snapshot.groups.first?.resolvedWork, work)
    }

    func testImportCoordinatorCancellationBeforeCommitLeavesLibraryUnchanged() async throws {
        let env = try environment(packages: ["one": ["01.lrc": verse]])
        defer { try? FileManager.default.removeItem(at: env.root) }
        let input = try archive("RJ123456.zip", token: "one", in: env.root)
        let gate = BackgroundPreparationGate()
        env.store._testBeforeBackgroundPreparation = { await gate.pauseFirst() }
        let coordinator = env.store.importCoordinator
        let operation = try XCTUnwrap(coordinator.startImport(url: input, lookup: nil))
        await gate.waitForEntry()
        coordinator.cancel()
        await gate.release()
        await operation.value
        XCTAssertFalse(coordinator.isRunning)
        XCTAssertFalse(env.store.isLoading)
        XCTAssertTrue(env.store.snapshot.entries.isEmpty)
        XCTAssertNil(env.store.lastImportReport)
        XCTAssertNil(coordinator.errorMessage)
        XCTAssertEqual(coordinator.statusMessage, "导入已取消")
        XCTAssertTrue(SubtitleLibraryStore(directory: env.library).snapshot.entries.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: input.path))
    }

    func testImportCoordinatorCancellationDuringLookupPreservesImportAndAllowsNextTask() async throws {
        let env = try environment(packages: ["one": ["01.lrc": verse]])
        defer { try? FileManager.default.removeItem(at: env.root) }
        let input = try archive("RJ123456.zip", token: "one", in: env.root)
        let gate = BackgroundPreparationGate()
        let coordinator = env.store.importCoordinator
        let operation = try XCTUnwrap(coordinator.startImport(url: input, lookup: { _, progress in
            progress?("等待作品核验")
            await gate.pauseFirst()
            return []
        }))
        await gate.waitForEntry()
        XCTAssertTrue(coordinator.isRunning)
        XCTAssertFalse(env.store.isLoading)
        XCTAssertEqual(env.store.snapshot.entries.count, 1)
        XCTAssertEqual(coordinator.progress, "等待作品核验")
        coordinator.cancel()
        await gate.release()
        await operation.value
        XCTAssertFalse(coordinator.isRunning)
        XCTAssertNil(coordinator.errorMessage)
        XCTAssertEqual(coordinator.statusMessage, "作品匹配已取消，已导入字幕仍保留")
        XCTAssertTrue(coordinator.hasPendingWorks)
        XCTAssertEqual(SubtitleLibraryStore(directory: env.library).snapshot.entries.count, 1)
        let repeated = try XCTUnwrap(coordinator.startImport(url: input, lookup: nil))
        await repeated.value
        XCTAssertFalse(coordinator.isRunning)
        XCTAssertNil(coordinator.errorMessage)
        XCTAssertNil(coordinator.statusMessage)
        XCTAssertTrue(env.store.lastImportReport?.wasAlreadyImported == true)
        XCTAssertEqual(env.store.snapshot.entries.count, 1)
    }

    private actor BackgroundPreparationGate {
        private(set) var attempts = 0
        private var enteredWaiters: [CheckedContinuation<Void, Never>] = []
        private var releaseWaiter: CheckedContinuation<Void, Never>?
        private var released = false

        func pauseFirst() async {
            attempts += 1
            guard attempts == 1 else { return }
            enteredWaiters.forEach { $0.resume() }
            enteredWaiters.removeAll()
            if !released { await withCheckedContinuation { releaseWaiter = $0 } }
        }

        func waitForEntry() async {
            guard attempts == 0 else { return }
            await withCheckedContinuation { enteredWaiters.append($0) }
        }

        func release() {
            released = true
            releaseWaiter?.resume()
            releaseWaiter = nil
        }
    }

    private enum TestFailure: Error { case missingFixture, injectedWrite, injectedCleanup, injectedLookup }

    private struct Environment {
        let root: URL
        let library: URL
        let service: SubtitleImportService
        let store: SubtitleLibraryStore
    }

    private func environment(packages: [String: [String: Data]]) throws -> Environment {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("NeiroSubtitleTests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let service = SubtitleImportService { archive, destination, _, _ in
            let token = String(data: try Data(contentsOf: archive), encoding: .utf8) ?? ""
            guard let files = packages[token] else { throw TestFailure.missingFixture }
            var entries: [SubtitleArchiveEntry] = []
            entries.reserveCapacity(files.count)
            var createdDirectories = Set<URL>()
            for path in files.keys.sorted() {
                try autoreleasepool {
                    let data = files[path]!
                    let url = destination.appendingPathComponent(path)
                    let directory = url.deletingLastPathComponent()
                    if createdDirectories.insert(directory).inserted {
                        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                    }
                    try data.write(to: url)
                    entries.append(SubtitleArchiveEntry(relativePath: path, fileURL: url, byteCount: Int64(data.count)))
                }
            }
            return SubtitleArchiveExtraction(entries: entries, diagnostics: [])
        }
        let library = root.appendingPathComponent("Library")
        return Environment(root: root, library: library, service: service,
                           store: SubtitleLibraryStore(directory: library, importService: service))
    }

    private func archive(_ name: String, token: String, in directory: URL) throws -> URL {
        let url = directory.appendingPathComponent(name)
        try Data(token.utf8).write(to: url)
        return url
    }

    private func reference(_ id: Int, _ source: String?) -> SubtitleWorkReference {
        SubtitleWorkReference(workID: id, sourceID: source, title: "Synthetic work \(id)")
    }

    private func context(_ work: SubtitleWorkReference, _ path: [String]) -> SubtitleTrackContext {
        SubtitleTrackContext(catalogueID: work.catalogueID, workID: work.workID, sourceID: work.sourceID,
                             relativePath: path, trackHash: "same-hash", duration: 60)
    }

    private func localURL(_ source: SubtitleSource) throws -> URL {
        guard case .local(_, let url, _, _) = source else { throw TestFailure.missingFixture }
        return url
    }

    // MARK: - 未收录负缓存

    func testLookupMissedMarkersPersistAcrossReopenAndResetClearsThem() async throws {
        let env = try environment(packages: ["pack": [
            "RJ00000101/01.lrc": Data("[00:01.00]cue".utf8),
            "RJ00000102/01.lrc": Data("[00:01.00]cue".utf8)
        ]])
        let archive = try archive("collection.zip", token: "pack", in: env.root)
        defer { try? FileManager.default.removeItem(at: env.root) }
        _ = try await env.store.importArchive(url: archive)

        try await env.store.markLookupMisses(sourceIDs: ["RJ00000101"])
        XCTAssertEqual(env.store.snapshot.groups.first { $0.detectedSourceID == "RJ00000101" }?.lookupMissed, true)
        XCTAssertEqual(env.store.snapshot.groups.first { $0.detectedSourceID == "RJ00000102" }?.lookupMissed, false)

        let reopened = SubtitleLibraryStore(directory: env.library, importService: env.service)
        XCTAssertEqual(reopened.snapshot.groups.first { $0.detectedSourceID == "RJ00000101" }?.lookupMissed, true,
                       "未收录标记随索引持久化")

        try await reopened.resetLookupMisses()
        XCTAssertTrue(reopened.snapshot.groups.allSatisfy { !$0.lookupMissed })
    }

    func testMarkLookupMissesNeverTouchesResolvedGroups() async throws {
        let env = try environment(packages: ["pack": ["RJ00000101/01.lrc": Data("[00:01.00]cue".utf8)]])
        let archive = try archive("collection.zip", token: "pack", in: env.root)
        defer { try? FileManager.default.removeItem(at: env.root) }
        _ = try await env.store.importArchive(url: archive)
        try await env.store.registerVerifiedWorks([reference(101, "RJ00000101")])

        try await env.store.markLookupMisses(sourceIDs: ["RJ00000101"])
        let group = try XCTUnwrap(env.store.snapshot.groups.first)
        XCTAssertEqual(group.resolvedWork?.workID, 101)
        XCTAssertEqual(group.lookupMissed, false, "已关联作品不受未收录标记影响")
    }

    // MARK: - 非 UTF-8 文件名消毒

    func testSanitizedRelativePathRepairsHostileNamesAndRejectsHopelessOnes() {
        // 控制字符与非盘符冒号规整为下划线。
        let hostile = "05_\u{01}ñR\u{07}:x_lrc.lrc"
        let sanitized = SubtitleImportService.sanitizedRelativePath(hostile)
        XCTAssertEqual(sanitized, "05__ñR__x_lrc.lrc")
        XCTAssertTrue(SubtitleImportService.isSafeRelativePath(sanitized ?? ""))
        // 含反斜杠、盘符或路径遍历的路径不被当作可修复显示名。
        XCTAssertNil(SubtitleImportService.sanitizedRelativePath("05_\u{01}ñR\u{07}:x\\lrc.lrc"))
        XCTAssertNil(SubtitleImportService.sanitizedRelativePath("C:/01.lrc"))
        XCTAssertNil(SubtitleImportService.sanitizedRelativePath("dir/../01.lrc"))
        // 非遍历的点前缀目录组件按安全组件保留。
        let dotted = SubtitleImportService.sanitizedRelativePath("dir/..hidden/01.lrc")
        XCTAssertEqual(dotted, "dir/..hidden/01.lrc")
        // 无合法扩展名或无主干无法挽救。
        XCTAssertNil(SubtitleImportService.sanitizedRelativePath("..."))
        XCTAssertNil(SubtitleImportService.sanitizedRelativePath(".lrc"))
        // 正常路径原样通过消毒且等值。
        XCTAssertEqual(SubtitleImportService.sanitizedRelativePath("RJ01048570/02_MP3/05_歌詞.lrc"),
                       "RJ01048570/02_MP3/05_歌詞.lrc")
    }

    func testHostileArchiveFilenamesImportInsteadOfAborting() async throws {
        let rawHostile = "RJ01048570/05_a\u{01}b:c.lrc"
        let normal = "RJ01048570/01_正常.lrc"
        let env = try environment(packages: ["pack": [
            rawHostile: Data("[00:01.00]cue".utf8),
            normal: Data("[00:01.00]cue".utf8)
        ]])
        let archive = try archive("collection.zip", token: "pack", in: env.root)
        defer { try? FileManager.default.removeItem(at: env.root) }
        let report = try await env.store.importArchive(url: archive)
        XCTAssertEqual(report.addedEntries, 2, "坏名字文件被规整后照常入库，不再中止导入")
        let expectedDiagnostic = String(
            format: NeiroLocalization.string("%lld 个字幕文件名含无法解析的编码，已自动规整后导入。"),
            1
        )
        XCTAssertTrue(report.diagnostics.contains { $0.message == expectedDiagnostic })
        XCTAssertEqual(env.store.snapshot.entries.count, 2)
        XCTAssertTrue(env.store.snapshot.entries.allSatisfy { SubtitleImportService.isSafeRelativePath($0.originalPath) })
    }

    // MARK: - 分片增量入库与取消保留

    func testStreamingPrepareRetainsCommittedSliceAndMarksPartialOnCancel() async throws {
        var files: [String: Data] = [:]
        for index in 0..<1_550 {
            let folder = index < 1_500 ? "RJ00000101" : "RJ00000102"
            files["\(folder)/\(String(format: "%04d", index)).lrc"] = Data("[00:01.00]line \(index)".utf8)
        }
        let env = try environment(packages: ["pack": files])
        let archive = try archive("large-pack.zip", token: "pack", in: env.root)
        defer { try? FileManager.default.removeItem(at: env.root) }

        let tracker = PartialBatchTracker()
        let task = Task {
            try await env.service.prepare(archiveURL: archive, libraryDirectory: env.library,
                                          importID: UUID().uuidString, existingAssets: [],
                                          preservePartialOnCancel: true,
                                          onBatch: { slice in
                let count = tracker.recordBatch()
                if count == 1 {
                    XCTAssertEqual(slice.entries.count, 1_500)
                    tracker.cancel()
                }
            })
        }
        tracker.install(task)
        let prepared = try await task.value
        XCTAssertEqual(tracker.batchCount, 1, "取消发生在首片提交后、次片解码前")
        XCTAssertTrue(prepared.wasPartial, "取消应保留已完成切片并标记 wasPartial")
        XCTAssertEqual(prepared.entries.count, 1_500)
    }

    func testUnresolvedRJManualSelectionAutoAssociatesAndClearTrackBindingsUnbindsCleanly() async throws {
        let env = try environment(packages: ["one": ["01.lrc": verse, "02.lrc": otherVerse]])
        defer { try? FileManager.default.removeItem(at: env.root) }
        _ = try await env.store.importArchive(url: archive("RJ00910003.zip", token: "one", in: env.root))
        let groupID = try XCTUnwrap(env.store.snapshot.groups.first?.id)
        XCTAssertNil(env.store.snapshot.groups.first?.resolvedWork)

        let track = SubtitleTrackContext(workID: 910003, sourceID: "RJ910003",
                                         relativePath: ["01_フリートーク.wav"], trackHash: "910003/1", duration: nil)
        // 未关联状态下也可实时匹配候选，并允许直接手动指定或清除。
        let initial = env.store.resolution(for: track, remoteURL: nil)
        XCTAssertEqual(initial.candidates.count, 2)
        XCTAssertNil(initial.source)

        let secondID = SubtitleContentHash.string(otherVerse)
        try env.store.setSelection(.asset(secondID), for: track)
        XCTAssertEqual(env.store.resolution(for: track, remoteURL: nil).selection, .asset(secondID))
        let bound = env.store.browseProjection.boundTracks(in: [groupID], assetID: secondID)
        XCTAssertEqual(bound.map(\.id), [track.stableKey])

        try env.store.clearTrackBindings(ids: [track.stableKey])
        XCTAssertEqual(env.store.resolution(for: track, remoteURL: nil).selection, .automatic)
        XCTAssertTrue(env.store.browseProjection.boundTracks(in: [groupID], assetID: secondID).isEmpty)
        XCTAssertFalse(env.store.snapshot.bindings.contains { $0.id == track.stableKey })
    }

    @MainActor
    func testCoordinatorCancellationMarksCancelledPausedAndCanBeResumedInSameSession() async throws {
        let env = try environment(packages: ["one": ["01.lrc": verse]])
        defer { try? FileManager.default.removeItem(at: env.root) }
        let input = try archive("RJ00910003.zip", token: "one", in: env.root)
        let coordinator = env.store.importCoordinator
        let (stream, signal) = AsyncStream<Int>.makeStream()
        let firstTask = coordinator.startImport(url: input) { _, _ in
            signal.yield(1)
            signal.finish()
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(20))
            }
            return []
        }
        for await _ in stream { break }
        coordinator.cancel()
        await firstTask?.value
        XCTAssertTrue(coordinator.isCancelledPaused)
        XCTAssertFalse(coordinator.isRunning)
        XCTAssertGreaterThan(env.store.browseProjection.pendingLookupGroupCount, 0)

        let resumeTask = coordinator.startImport(url: input) { _, _ in [] }
        await resumeTask?.value
        XCTAssertFalse(coordinator.isCancelledPaused)
        XCTAssertFalse(coordinator.isRunning)
    }

    func testCompressedIndexPersistsAndReadsLegacyJSONSeamlessly() async throws {
        var files: [String: Data] = [:]
        for index in 0..<24 {
            files[String(format: "RJ00910001/Disc 1/%02d_长文件名用于检验索引压缩率.lrc", index)] = Data(
                "[00:01.00]第 \(index) 轨字幕内容校验 \(String(repeating: "あ", count: 40))".utf8
            )
        }
        let env = try environment(packages: ["pack": files])
        defer { try? FileManager.default.removeItem(at: env.root) }
        _ = try await env.store.importArchive(url: archive("RJ00910001.zip", token: "pack", in: env.root))
        let indexURL = env.library.appendingPathComponent("Index/library.json")
        let storedBytes = try Data(contentsOf: indexURL)
        let rawJSON = try JSONEncoder().encode(env.store.snapshot)
        XCTAssertTrue(storedBytes.starts(with: Data("NEIRO_SUB_IDX_LZFSE_1\n".utf8)))
        XCTAssertLessThan(storedBytes.count, rawJSON.count)

        let reopenedCompressed = SubtitleLibraryStore(directory: env.library)
        XCTAssertNil(reopenedCompressed.error)
        XCTAssertEqual(reopenedCompressed.snapshot.entries.count, 24)
        XCTAssertEqual(reopenedCompressed.snapshot.assets.count, 24)

        // 模拟升级前未压缩的旧版 library.json，确认可无缝读取并在下一次提交后升级为压缩格式。
        try rawJSON.write(to: indexURL, options: .atomic)
        let reopenedLegacy = SubtitleLibraryStore(directory: env.library)
        XCTAssertNil(reopenedLegacy.error)
        XCTAssertEqual(reopenedLegacy.snapshot.entries.count, 24)
        try reopenedLegacy.registerVerifiedWork(reference(910001, "RJ910001"))
        let migratedBytes = try Data(contentsOf: indexURL)
        XCTAssertTrue(migratedBytes.starts(with: Data("NEIRO_SUB_IDX_LZFSE_1\n".utf8)))

        // 损坏的压缩负载必须进入只读恢复路径，不可覆盖或丢弃 Assets。
        var corruptCompressed = Data("NEIRO_SUB_IDX_LZFSE_1\n".utf8)
        corruptCompressed.append(Data("not-valid-lzfse".utf8))
        try corruptCompressed.write(to: indexURL, options: .atomic)
        let broken = SubtitleLibraryStore(directory: env.library)
        XCTAssertTrue(broken.isStorageUnavailable)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: env.library.appendingPathComponent("Assets").path).count, 24)
    }

    @MainActor
    func testDeferredInitialLoadHydratesIndexOffMainAndGuardsConcurrentMutations() async throws {
        let env = try environment(packages: ["one": ["01.lrc": verse, "02.lrc": otherVerse]])
        defer { try? FileManager.default.removeItem(at: env.root) }
        let work = reference(1910002, "RJ01910002")
        try env.store.registerVerifiedWork(work)
        _ = try await env.store.importArchive(url: archive("RJ01910002.zip", token: "one", in: env.root))

        let deferred = SubtitleLibraryStore(directory: env.library, importService: env.service, deferInitialLoad: true)
        XCTAssertTrue(deferred.isHydrating)
        XCTAssertThrowsError(try deferred.removeAllSubtitles(), "异步加载完成前应拒绝同步写入，防止覆盖磁盘索引")

        await deferred.waitForInitialLoadIfNeeded()
        XCTAssertFalse(deferred.isHydrating)
        XCTAssertNil(deferred.error)
        XCTAssertEqual(deferred.snapshot.entries.count, 2)
        XCTAssertEqual(deferred.browseProjection.folders.count, 1)

        let ctx = context(work, ["MP3", "01.mp3"])
        let resolved = deferred.resolution(for: ctx, remoteURL: nil)
        XCTAssertEqual(resolved.status, .ready)
        XCTAssertEqual(resolved.candidates.count, 2)
    }

    @MainActor
    func testRegisterPlaybackWorkIfRelevantSkipsUnsubtitledWorksAndAssociatesMatchingWork() async throws {
        let env = try environment(packages: ["one": ["01.lrc": verse]])
        defer { try? FileManager.default.removeItem(at: env.root) }
        _ = try await env.store.importArchive(url: archive("RJ00910003.zip", token: "one", in: env.root))
        let revisionAfterImport = env.store.revision

        let unsubtitled = reference(9999999, "RJ09999999")
        try await env.store.registerPlaybackWorkIfRelevant(unsubtitled)
        XCTAssertEqual(env.store.revision, revisionAfterImport, "库内没有对应字幕的作品不应触发整库重写")
        XCTAssertTrue(env.store.snapshot.verifiedWorks.isEmpty)

        let matching = reference(910003, "RJ00910003")
        try await env.store.registerPlaybackWorkIfRelevant(matching)
        XCTAssertEqual(env.store.revision, revisionAfterImport + 1)
        XCTAssertEqual(env.store.snapshot.groups.first?.resolvedWork, matching)
        XCTAssertEqual(env.store.browseProjection.scopeCounts(packageID: nil).associated, 1)
        XCTAssertEqual(env.store.browseProjection.scopeCounts(packageID: nil).pending, 0)

        let revisionAfterAssoc = env.store.revision
        try await env.store.registerPlaybackWorkIfRelevant(matching)
        XCTAssertEqual(env.store.revision, revisionAfterAssoc, "已关联且标题一致时重复播放应直接跳过写盘")
    }

    func testResolutionAcceptsSandboxedLocalWorkFileURLsAndRebasesContainerUUID() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("SubtitleFileRoute-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let worksDir = root
            .appendingPathComponent(LocalAudioSource.libraryFolderName, isDirectory: true)
            .appendingPathComponent(LocalAudioSource.worksFolderName, isDirectory: true)
        let workID = UUID()
        let subtitleFile = worksDir
            .appendingPathComponent(workID.uuidString, isDirectory: true)
            .appendingPathComponent("Files", isDirectory: true)
            .appendingPathComponent("01.lrc", isDirectory: false)
        try FileManager.default.createDirectory(at: subtitleFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try verse.write(to: subtitleFile)

        let outsideFile = root.appendingPathComponent("outside.lrc", isDirectory: false)
        try verse.write(to: outsideFile)

        let store = SubtitleLibraryStore(
            directory: root.appendingPathComponent("Subtitles", isDirectory: true),
            importService: SubtitleImportService(),
            localWorksDirectory: worksDir
        )
        let ctx = SubtitleTrackContext(workID: -999, sourceID: nil, relativePath: ["01.wav"], trackHash: "local/h1", duration: 10)

        let staleOldURL = URL(fileURLWithPath: "/var/mobile/Containers/Data/Application/OLD-UUID/Library/Application Support/\(LocalAudioSource.libraryFolderName)/\(LocalAudioSource.worksFolderName)/\(workID.uuidString)/Files/01.lrc").absoluteString
        let resolved = store.resolution(for: ctx, remoteURL: staleOldURL)
        XCTAssertEqual(resolved.status, .ready)
        guard case .remote(let resolvedURL, _) = resolved.source else {
            return XCTFail("本地导入作品的沙盒字幕 file:// 地址应直接解析成功")
        }
        XCTAssertEqual(URL(string: resolvedURL)?.standardizedFileURL.resolvingSymlinksInPath().path,
                       subtitleFile.standardizedFileURL.resolvingSymlinksInPath().path)

        let outside = store.resolution(for: ctx, remoteURL: outsideFile.absoluteString)
        XCTAssertEqual(outside.status, .none)
        XCTAssertNil(outside.source, "Works 沙盒之外的 file:// 地址不得作为字幕源放行")
    }

    @MainActor
    func testManualSelectionAndDirectAssetBindingAcrossNegativeLocalSelfHostedAndCrossEditionWorks() async throws {
        let customDraft = Data("[00:01.00]Custom draft subtitle".utf8)
        let env = try environment(packages: [
            "one": [
                "RJ00910003/01_正篇.lrc": verse,
                "RJ00910003/02_特典.lrc": otherVerse,
                "自制字幕/未标注编号初稿.lrc": customDraft
            ]
        ])
        defer { try? FileManager.default.removeItem(at: env.root) }
        let verified = reference(910003, "RJ00910003")
        try env.store.registerVerifiedWork(verified)
        let imported = try await env.store.importArchive(url: archive("bundle.zip", token: "one", in: env.root))
        let verseID = SubtitleContentHash.string(verse)
        let otherID = SubtitleContentHash.string(otherVerse)
        let customID = SubtitleContentHash.string(customDraft)

        // 1. 同一 RJ 的不同版本（workID 不同）、本地导入（负数 workID）与自建音源均可直接手动选用同 RJ 候选，且不覆盖原组归属。
        let crossEdition = SubtitleTrackContext(catalogueID: "asmr.one", workID: 990003, sourceID: "RJ00910003",
                                                relativePath: ["track.wav"], trackHash: "990003/1", duration: nil)
        let localTrack = SubtitleTrackContext(catalogueID: "local", workID: -501, sourceID: "RJ00910003",
                                              relativePath: ["01.wav"], trackHash: "local/501", duration: nil)
        let selfHostedTrack = SubtitleTrackContext(catalogueID: "selfhosted_home", workID: 77, sourceID: "RJ00910003",
                                                   relativePath: ["01.mp3"], trackHash: "home/77", duration: nil)

        try env.store.setSelection(.asset(otherID), for: crossEdition)
        try env.store.setSelection(.asset(verseID), for: localTrack)
        try env.store.setSelection(.asset(otherID), for: selfHostedTrack)

        XCTAssertEqual(env.store.resolution(for: crossEdition, remoteURL: nil).selection, .asset(otherID))
        XCTAssertEqual(env.store.resolution(for: localTrack, remoteURL: nil).selection, .asset(verseID))
        XCTAssertEqual(env.store.resolution(for: selfHostedTrack, remoteURL: nil).selection, .asset(otherID))
        XCTAssertEqual(env.store.snapshot.groups.first(where: { $0.detectedSourceID == "RJ00910003" })?.resolvedWork, verified)

        // 2. 无 RJ 的自制字幕资产可通过 bindAsset 直接绑定到任意支持的音轨（含无 RJ 的本地导入音轨）。
        let untitledLocal = SubtitleTrackContext(catalogueID: "local", workID: -999, sourceID: nil,
                                                 relativePath: ["custom.wav"], trackHash: "local/999", duration: 120)
        try env.store.bindAsset(customID, to: untitledLocal)
        let directResolved = env.store.resolution(for: untitledLocal, remoteURL: nil)
        XCTAssertEqual(directResolved.selection, .asset(customID))
        XCTAssertEqual(directResolved.status, .ready)
        XCTAssertEqual(directResolved.candidates.first?.assetID, customID)

        // 重新启动后持久化绑定依然生效，clearTrackBindings 可干净解除。
        let reopened = SubtitleLibraryStore(directory: env.library, importService: env.service)
        XCTAssertEqual(reopened.resolution(for: untitledLocal, remoteURL: nil).selection, .asset(customID))
        try reopened.clearTrackBindings(ids: [untitledLocal.stableKey])
        XCTAssertEqual(reopened.resolution(for: untitledLocal, remoteURL: nil).selection, .automatic)
        XCTAssertFalse(reopened.snapshot.bindings.contains { $0.id == untitledLocal.stableKey })

        // 删除字幕包后，跨版本 / 直绑的失效记录应随资产一同清理。
        try reopened.removePackage(id: imported.packageID)
        XCTAssertTrue(reopened.snapshot.bindings.isEmpty)
    }

    @MainActor
    func testRegisterPlaybackWorkIfRelevantDoesNotTriggerCrossCatalogueConflictWhenAlreadyResolved() async throws {
        let env = try environment(packages: ["one": ["RJ00910003/01.lrc": verse]])
        defer { try? FileManager.default.removeItem(at: env.root) }
        let mainWork = reference(910003, "RJ00910003")
        try env.store.registerVerifiedWork(mainWork)
        _ = try await env.store.importArchive(url: archive("pack.zip", token: "one", in: env.root))
        let revisionAfterMain = env.store.revision

        let localWork = SubtitleWorkReference(catalogueID: "local", workID: -301, sourceID: "RJ00910003", title: "本地同号")
        XCTAssertFalse(env.store.browseProjection.hasPendingPlaybackAssociation(for: localWork))
        try await env.store.registerPlaybackWorkIfRelevant(localWork)
        XCTAssertEqual(env.store.revision, revisionAfterMain)
        XCTAssertEqual(env.store.snapshot.groups.first?.resolvedWork, mainWork)
        XCTAssertNil(env.store.snapshot.groups.first?.associationIssue)
    }
}

private final class PartialBatchTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var task: Task<SubtitlePreparedImport, Error>?
    private var requested = false
    private(set) var batchCount = 0

    func install(_ task: Task<SubtitlePreparedImport, Error>) {
        lock.lock()
        self.task = task
        let shouldCancel = requested
        lock.unlock()
        if shouldCancel { task.cancel() }
    }

    func recordBatch() -> Int {
        lock.lock()
        batchCount += 1
        let value = batchCount
        lock.unlock()
        return value
    }

    func cancel() {
        lock.lock()
        requested = true
        let current = task
        lock.unlock()
        current?.cancel()
    }
}
