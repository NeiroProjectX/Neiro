import XCTest
@testable import Neiro

@MainActor
final class SubtitleImportNoticeTests: XCTestCase {
    func testDismissedNoticeDoesNotReplayAndKeepsImportDiagnostics() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("Library")
        let store = SubtitleLibraryStore(directory: directory)
        let input = try copyFixture("equivalent-lzma2-solid.7z", named: "synthetic-notice.zip", to: root)
        let report = try await store.importArchive(url: input)
        let noticeID = try XCTUnwrap(store.pendingImportNoticeID)
        XCTAssertFalse(report.diagnostics.isEmpty, "合成7z的扩展名差异应留下可检查的诊断。")

        store.dismissImportNotice(id: noticeID)
        store.dismissImportNotice(id: noticeID)
        XCTAssertNil(store.pendingImportNoticeID)
        XCTAssertEqual(store.lastImportReport?.diagnostics, report.diagnostics)
        XCTAssertEqual(store.lastImportReport?.packageID, report.packageID)

        let reopened = SubtitleLibraryStore(directory: directory)
        XCTAssertNil(reopened.error)
        XCTAssertNil(reopened.pendingImportNoticeID)
        XCTAssertEqual(reopened.snapshot.assets.count, store.snapshot.assets.count)
    }

    func testReimportGetsANewNoticeAndAnOldDismissalCannotConsumeIt() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SubtitleLibraryStore(directory: root.appendingPathComponent("Library"))
        let input = try copyFixture("equivalent.zip", named: "synthetic-notice.zip", to: root)
        let first = try await store.importArchive(url: input)
        let firstID = try XCTUnwrap(store.pendingImportNoticeID)
        store.dismissImportNotice(id: firstID)

        let second = try await store.importArchive(url: input)
        let secondID = try XCTUnwrap(store.pendingImportNoticeID)
        XCTAssertEqual(first.packageID, second.packageID)
        XCTAssertTrue(second.wasAlreadyImported)
        XCTAssertNotEqual(firstID, secondID)
        store.dismissImportNotice(id: firstID)
        XCTAssertEqual(store.pendingImportNoticeID, secondID, "旧页面或旧计时器不能清掉这次导入的提示。")
        store.dismissImportNotice(id: secondID)
        XCTAssertNil(store.pendingImportNoticeID)
    }

    func testFailedCommitDoesNotPublishASuccessNotice() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SubtitleLibraryStore(directory: root.appendingPathComponent("Library"),
            writeIndex: { _, _ in throw NoticeFixtureError.indexWrite })
        let input = try copyFixture("equivalent.zip", named: "synthetic-notice.zip", to: root)
        do {
            _ = try await store.importArchive(url: input)
            XCTFail("注入的索引写入失败必须向调用方抛出。")
        } catch NoticeFixtureError.indexWrite {}
        XCTAssertNil(store.pendingImportNoticeID)
        XCTAssertNil(store.lastImportReport)
        XCTAssertNotNil(store.error)
        XCTAssertTrue(store.snapshot.assets.isEmpty)
    }

    private enum NoticeFixtureError: Error { case indexWrite }

    private func temporaryDirectory() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("SubtitleImportNoticeTests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func copyFixture(_ name: String, named fileName: String, to root: URL) throws -> URL {
        let source = try XCTUnwrap(Bundle(for: Self.self).url(
            forResource: name, withExtension: nil, subdirectory: "SubtitleArchives"))
        let destination = root.appendingPathComponent(fileName)
        try FileManager.default.copyItem(at: source, to: destination)
        return destination
    }
}
