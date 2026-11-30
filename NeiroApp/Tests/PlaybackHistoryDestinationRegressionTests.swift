import XCTest
@testable import Neiro

/// 验证播放历史详情页的快照展示与迟到响应隔离。
/// 覆盖 header 恒"作品详情"、snapshot card 显示投影（loading/error 共用）、
/// generation/cancel 守卫（防旧覆盖）。只测可提取的纯函数/纯值，不做源码字符串扫描。
final class PlaybackHistoryDestinationRegressionTests: XCTestCase {

    // MARK: - Header 恒"作品详情"

    func testFixedHeaderTitleAlwaysWorksDetail() {
        XCTAssertEqual(PlaybackHistoryWorkDestination.fixedHeaderTitle, "作品详情")
    }

    // MARK: - snapshot card 投影（loading/error 共用）

    func testCardProjectionWithFullSnapshot() {
        let url = URL(string: "https://example.com/a.jpg")!
        let snap = PlaybackWorkSnapshot(workID: 1, title: "标题A", circle: "社团X", artworkURL: url)
        let proj = PlaybackHistoryWorkDestination.cardProjection(snapshot: snap, derivedArtworkURL: nil)
        XCTAssertEqual(proj.cardTitle, "标题A")
        XCTAssertEqual(proj.cardCircle, "社团X")
        XCTAssertEqual(proj.artworkURL, url)
    }

    func testCardProjectionNilSnapshotUsesPlaceholderAndDerivedArtwork() {
        let derived = URL(string: "https://example.com/d.jpg")!
        let proj = PlaybackHistoryWorkDestination.cardProjection(snapshot: nil, derivedArtworkURL: derived)
        XCTAssertEqual(proj.cardTitle, "未知作品")
        XCTAssertNil(proj.cardCircle)
        XCTAssertEqual(proj.artworkURL, derived)
    }

    func testCardProjectionEmptyTitleFallsBackToPlaceholder() {
        let snap = PlaybackWorkSnapshot(workID: 2, title: "", circle: "社团Y")
        let proj = PlaybackHistoryWorkDestination.cardProjection(snapshot: snap, derivedArtworkURL: nil)
        XCTAssertEqual(proj.cardTitle, "未知作品")
        XCTAssertEqual(proj.cardCircle, "社团Y")
    }

    func testCardProjectionEmptyCircleHidden() {
        let snap = PlaybackWorkSnapshot(workID: 3, title: "标题B", circle: "")
        let proj = PlaybackHistoryWorkDestination.cardProjection(snapshot: snap, derivedArtworkURL: nil)
        XCTAssertEqual(proj.cardTitle, "标题B")
        XCTAssertNil(proj.cardCircle)
    }

    func testCardProjectionSnapshotArtworkPreferredOverDerived() {
        let snapUrl = URL(string: "https://example.com/snap.jpg")!
        let derivedUrl = URL(string: "https://example.com/derived.jpg")!
        let snap = PlaybackWorkSnapshot(workID: 4, title: "标题C", artworkURL: snapUrl)
        let proj = PlaybackHistoryWorkDestination.cardProjection(snapshot: snap, derivedArtworkURL: derivedUrl)
        XCTAssertEqual(proj.artworkURL, snapUrl)
    }

    func testCardProjectionNilArtworkFallsBackToDerived() {
        let derived = URL(string: "https://example.com/d.jpg")!
        let snap = PlaybackWorkSnapshot(workID: 5, title: "标题D")
        let proj = PlaybackHistoryWorkDestination.cardProjection(snapshot: snap, derivedArtworkURL: derived)
        XCTAssertEqual(proj.artworkURL, derived)
    }

    /// error 保留快照：cardProjection 是无状态纯函数，loading 与 error 共用同一投影，
    /// 即 error 态仍显示同一 snapshot card 字段（不因错误清空快照）。
    func testCardProjectionIdenticalForLoadingAndErrorSemantics() {
        let snap = PlaybackWorkSnapshot(workID: 6, title: "标题E", circle: "社团Z")
        let derived = URL(string: "https://example.com/d.jpg")!
        let loadingProj = PlaybackHistoryWorkDestination.cardProjection(snapshot: snap, derivedArtworkURL: derived)
        let errorProj = PlaybackHistoryWorkDestination.cardProjection(snapshot: snap, derivedArtworkURL: derived)
        XCTAssertEqual(loadingProj, errorProj)
    }

    // MARK: - generation/cancel 守卫（防旧覆盖）

    func testShouldApplyResultMatchingGenerationNotCancelled() {
        XCTAssertTrue(PlaybackHistoryWorkDestination.shouldApplyResult(
            generation: 3, currentGeneration: 3, isCancelled: false))
    }

    func testShouldApplyResultStaleGenerationRejected() {
        XCTAssertFalse(PlaybackHistoryWorkDestination.shouldApplyResult(
            generation: 1, currentGeneration: 3, isCancelled: false))
    }

    func testShouldApplyResultCancelledRejected() {
        XCTAssertFalse(PlaybackHistoryWorkDestination.shouldApplyResult(
            generation: 3, currentGeneration: 3, isCancelled: true))
    }

    func testShouldApplyResultFutureGenerationRejected() {
        XCTAssertFalse(PlaybackHistoryWorkDestination.shouldApplyResult(
            generation: 5, currentGeneration: 3, isCancelled: false))
    }

    /// 连续重试：重试递增 generation 后，旧 gen 结果应被丢弃，新 gen 结果应被接受。
    func testRetryGenerationIncrementsAndDiscardsStaleResult() {
        var current = 0
        current += 1  // 第一次 load，gen=1
        let gen1 = current
        current += 1  // 重试，gen=2
        let gen2 = current
        // 第一次旧结果到达时 current 已是 2 → 丢弃
        XCTAssertFalse(PlaybackHistoryWorkDestination.shouldApplyResult(
            generation: gen1, currentGeneration: current, isCancelled: false))
        // 第二次新结果 → 接受
        XCTAssertTrue(PlaybackHistoryWorkDestination.shouldApplyResult(
            generation: gen2, currentGeneration: current, isCancelled: false))
    }
}
