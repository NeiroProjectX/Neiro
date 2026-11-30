import Foundation
import XCTest
@testable import Neiro

final class TemporaryStorageCleanerTests: XCTestCase {
    func testOnlyExpiredOrdinaryTemporaryFilesAreRemoved() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("NeiroTemporaryCleanerTests-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let temporary = root.appendingPathComponent("tmp")
        let old = Date(timeIntervalSinceNow: -72 * 3600)
        let cutoff = Date(timeIntervalSinceNow: -24 * 3600)
        let expired = try makeFile(temporary.appendingPathComponent("old.tmp"), date: old)
        let recent = try makeFile(temporary.appendingPathComponent("recent.tmp"), date: Date())
        let active = try makeFile(temporary.appendingPathComponent("recently-read.tmp"), date: old)
        var accessed = URLResourceValues()
        accessed.contentAccessDate = Date()
        var activeURL = active
        try activeURL.setResourceValues(accessed)
        let fallbackCache = try makeFile(temporary.appendingPathComponent("neiro/images/cached"), date: old)
        let openFile = try makeFile(temporary.appendingPathComponent("playing.tmp"), date: old)
        let handle = try FileHandle(forReadingFrom: openFile)
        defer { try? handle.close() }
        let avatar = try makeFile(root.appendingPathComponent("Application Support/Avatars/user.png"), date: old)
        let history = try makeFile(root.appendingPathComponent("Application Support/default.store"), date: old)
        let subtitleDirectory = SubtitleLibraryPaths.directory(in: root.appendingPathComponent("Application Support"))
        let subtitleAsset = try makeFile(subtitleDirectory.appendingPathComponent("Assets/saved.lrc"), date: old)
        let subtitleIndex = try makeFile(subtitleDirectory.appendingPathComponent("Index/library.json"), date: old)
        let preferences = try makeFile(root.appendingPathComponent("Library/Preferences/settings.plist"), date: old)
        let link = temporary.appendingPathComponent("linked-data")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: avatar.deletingLastPathComponent())
        let subtitleLink = temporary.appendingPathComponent("linked-subtitles")
        try FileManager.default.createSymbolicLink(at: subtitleLink, withDestinationURL: subtitleDirectory)

        let removed = try TemporaryStorageCleaner.clearFiles(in: temporary, olderThan: cutoff)
        XCTAssertEqual(removed, 128)
        XCTAssertFalse(FileManager.default.fileExists(atPath: expired.path))
        for kept in [recent, active, openFile, fallbackCache, avatar, history, subtitleAsset, subtitleIndex,
                     preferences, link, subtitleLink] {
            XCTAssertTrue(FileManager.default.fileExists(atPath: kept.path), kept.path)
        }
        XCTAssertEqual(try Data(contentsOf: subtitleAsset), Data(repeating: 0x31, count: 128))
        XCTAssertEqual(try Data(contentsOf: subtitleIndex), Data(repeating: 0x31, count: 128))
        XCTAssertTrue(FileManager.default.fileExists(atPath: temporary.path), "The temporary root itself must never be deleted")
    }

    func testMissingLaunchBoundaryPreservesFiles() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("NeiroTemporaryBoundaryTests-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = try makeFile(root.appendingPathComponent("old.tmp"), date: Date(timeIntervalSince1970: 10))
        let cleaner = TemporaryStorageCleaner(root: root, sessionStartedAt: nil)
        do {
            _ = try await cleaner.clearExpired()
            XCTFail("Missing launch boundary must reject cleanup explicitly")
        } catch {
            XCTAssertTrue(error is ClearError)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
    }

    @discardableResult
    private func makeFile(_ file: URL, date: Date) throws -> URL {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 0x31, count: 128).write(to: file)
        var values = URLResourceValues()
        values.creationDate = date
        values.contentModificationDate = date
        values.contentAccessDate = date
        var url = file
        try url.setResourceValues(values)
        return url
    }
}
