import XCTest
import SwiftUI
@testable import Neiro

/// 摘要卡测试：空封面状态、布局策略与代表记录选择。
/// 纯逻辑测试，不扫描源码字符串，不渲染 SwiftUI。
final class ListeningSummaryHeroTests: XCTestCase {

    // MARK: - 封面状态

    func testRemoteImageNilURLReturnsStaticPlaceholder() {
        // nil URL → staticPlaceholder（无 Spinner、无请求），不得标记 failed 或 loading
        let state = RemoteImagePresentationState.resolve(hasURL: false, hasImage: false, failed: false)
        XCTAssertEqual(state, .staticPlaceholder, "nil URL 应为静态占位")
    }

    func testRemoteImageNilURLNotFailedEvenIfFailedFlagStale() {
        // nil URL 即使 failed 标记残留也不应标记 failed（失败须由真实加载触发）
        let state = RemoteImagePresentationState.resolve(hasURL: false, hasImage: false, failed: true)
        XCTAssertEqual(state, .staticPlaceholder, "nil URL 不得标记 failed")
    }

    func testRemoteImageHasURLNoImageNotFailedReturnsLoading() {
        let state = RemoteImagePresentationState.resolve(hasURL: true, hasImage: false, failed: false)
        XCTAssertEqual(state, .loading, "有 URL 未完成应为 loading")
    }

    func testRemoteImageHasURLFailedReturnsFailed() {
        let state = RemoteImagePresentationState.resolve(hasURL: true, hasImage: false, failed: true)
        XCTAssertEqual(state, .failed, "有 URL 且失败应为 failed")
    }

    func testRemoteImageHasImageReturnsLoaded() {
        // hasImage 优先（即使 failed 残留也显示 loaded）
        let state = RemoteImagePresentationState.resolve(hasURL: true, hasImage: true, failed: true)
        XCTAssertEqual(state, .loaded, "已加载图片应优先为 loaded")
    }

    func testRemoteImageNoURLHasImageReturnsLoaded() {
        // 防御：无 URL 但已有图（缓存残留）→ loaded
        let state = RemoteImagePresentationState.resolve(hasURL: false, hasImage: true, failed: false)
        XCTAssertEqual(state, .loaded)
    }

    // MARK: - 展示状态

    func testPhaseIncludesErrorCaseDistinctFromOthers() {
        // Phase 须含 .error 明确错误态，与 loading/empty/content 区分（Equatable）
        XCTAssertNotEqual(ListeningSummaryCards.Phase.error, .loading)
        XCTAssertNotEqual(ListeningSummaryCards.Phase.error, .empty)
        XCTAssertNotEqual(ListeningSummaryCards.Phase.error, .content)
        XCTAssertNotEqual(ListeningSummaryCards.Phase.loading, .empty)
        XCTAssertNotEqual(ListeningSummaryCards.Phase.loading, .content)
        XCTAssertNotEqual(ListeningSummaryCards.Phase.empty, .content)
    }

    // MARK: - 布局选择

    func testHeroLayoutRouteAccessibilitySizeIsVertical() {
        // 辅助功能字号 → 直接纵向（允许高度自然扩展，不被外层 minHeight 裁内容）
        XCTAssertEqual(HeroLayoutRoute.route(isAccessibilitySize: true), .vertical)
    }

    func testHeroLayoutRouteNormalSizeIsAdaptive() {
        // 普通字号 → ViewThatFits 横/纵自适应
        XCTAssertEqual(HeroLayoutRoute.route(isAccessibilitySize: false), .adaptiveHorizontalVertical)
    }

    // MARK: - 代表作品选择

    func testFeaturedEmptyWindowReturnsAllNil() {
        let result = SummaryFeaturedSelector.select(from: [])
        XCTAssertNil(result.workID)
        XCTAssertNil(result.title)
        XCTAssertNil(result.circle)
        XCTAssertNil(result.artwork)
    }

    func testFeaturedSingleRecordReturnsItsFields() {
        let d = Date()
        let r = rec(workID: 7, startedAt: d, lastActiveAt: d,
                    workTitle: "作品A", circleName: "社团X", artworkURL: "https://ex.com/a.jpg")
        let result = SummaryFeaturedSelector.select(from: [r])
        XCTAssertEqual(result.workID, 7)
        XCTAssertEqual(result.title, "作品A")
        XCTAssertEqual(result.circle, "社团X")
        XCTAssertEqual(result.artwork, "https://ex.com/a.jpg")
    }

    func testFeaturedPicksLatestLastActiveAt() {
        let base = Date()
        let older = rec(workID: 1, startedAt: base, lastActiveAt: base.addingTimeInterval(-100))
        let newer = rec(workID: 2, startedAt: base, lastActiveAt: base)
        let result = SummaryFeaturedSelector.select(from: [older, newer])
        XCTAssertEqual(result.workID, 2, "应选 lastActiveAt 最新的 record")
    }

    func testFeaturedLastActiveAtTiebreakByStartedAt() {
        // 相同 lastActiveAt → 按 startedAt 降序（更晚开始者胜）
        let base = Date()
        let a = rec(workID: 1, startedAt: base, lastActiveAt: base)
        let b = rec(workID: 2, startedAt: base.addingTimeInterval(60), lastActiveAt: base)
        let result = SummaryFeaturedSelector.select(from: [a, b])
        XCTAssertEqual(result.workID, 2, "lastActiveAt 相同时按 startedAt 降序")
    }

    func testFeaturedEmptyTitleAndCircleDowngradedToNil() {
        let d = Date()
        let r = rec(workID: 5, startedAt: d, lastActiveAt: d,
                    workTitle: "", circleName: "", artworkURL: "")
        let result = SummaryFeaturedSelector.select(from: [r])
        XCTAssertEqual(result.workID, 5, "workID 仍返回")
        XCTAssertNil(result.title, "空标题降级 nil 不伪造")
        XCTAssertNil(result.circle, "空社团降级 nil 不伪造")
        XCTAssertNil(result.artwork, "空 artworkURL 降级 nil")
    }

    func testFeaturedWindowExternalRecordNotInvolved() {
        // 代表作品只能来自调用方提供的窗口记录。
        let base = Date()
        let inWindow = rec(workID: 9, startedAt: base, lastActiveAt: base, workTitle: "窗口内")
        let result = SummaryFeaturedSelector.select(from: [inWindow])
        XCTAssertEqual(result.workID, 9, "仅传入的 records 参与选择")
    }

    func testFeaturedDeterministicForSameInput() {
        let base = Date()
        let records = [
            rec(workID: 1, startedAt: base, lastActiveAt: base.addingTimeInterval(-50)),
            rec(workID: 2, startedAt: base, lastActiveAt: base),
            rec(workID: 3, startedAt: base, lastActiveAt: base.addingTimeInterval(-200))
        ]
        let r1 = SummaryFeaturedSelector.select(from: records)
        let r2 = SummaryFeaturedSelector.select(from: records)
        XCTAssertEqual(r1.workID, r2.workID, "同输入应确定性返回同一结果")
        XCTAssertEqual(r1.workID, 2)
    }

    // MARK: - 相同活动时间的稳定排序

    func testFeaturedTiebreakNonEmptySessionIDBeatsEmpty() {
        // lastActiveAt/startedAt 相同：sessionID 非空优先于空
        let base = Date()
        let emptyID = rec(workID: 1, startedAt: base, lastActiveAt: base, sessionID: "")
        let nonEmptyID = rec(workID: 2, startedAt: base, lastActiveAt: base, sessionID: "sess-A")
        // 正反序均选非空 sessionID（workID 2）
        XCTAssertEqual(SummaryFeaturedSelector.select(from: [emptyID, nonEmptyID]).workID, 2)
        XCTAssertEqual(SummaryFeaturedSelector.select(from: [nonEmptyID, emptyID]).workID, 2)
    }

    func testFeaturedTiebreakSessionIDDictionaryOrder() {
        // lastActiveAt/startedAt 相同 + sessionID 都非空：字典序升序取最小
        let base = Date()
        let a = rec(workID: 1, startedAt: base, lastActiveAt: base, sessionID: "sess-B")
        let b = rec(workID: 2, startedAt: base, lastActiveAt: base, sessionID: "sess-A")
        // 正反序均选字典序最小的 "sess-A"（workID 2）
        XCTAssertEqual(SummaryFeaturedSelector.select(from: [a, b]).workID, 2)
        XCTAssertEqual(SummaryFeaturedSelector.select(from: [b, a]).workID, 2)
    }

    func testFeaturedTiebreakWorkIDWhenSessionIDEqualEmpty() {
        // lastActiveAt/startedAt 相同 + sessionID 都空：workID 升序取最小
        let base = Date()
        let big = rec(workID: 9, startedAt: base, lastActiveAt: base, sessionID: "")
        let small = rec(workID: 3, startedAt: base, lastActiveAt: base, sessionID: "")
        // 正反序均选 workID 3
        XCTAssertEqual(SummaryFeaturedSelector.select(from: [big, small]).workID, 3)
        XCTAssertEqual(SummaryFeaturedSelector.select(from: [small, big]).workID, 3)
    }

    func testFeaturedTiebreakReverseInputSameResult() {
        // 多条 record lastActiveAt/startedAt 相同，反序输入仍选同一 featured（全序确定性）
        let base = Date()
        let r1 = rec(workID: 5, startedAt: base, lastActiveAt: base, sessionID: "sess-C")
        let r2 = rec(workID: 3, startedAt: base, lastActiveAt: base, sessionID: "sess-A")
        let r3 = rec(workID: 7, startedAt: base, lastActiveAt: base, sessionID: "sess-B")
        // 字典序最小 "sess-A"（workID 3）胜出，与输入顺序无关
        let forward = SummaryFeaturedSelector.select(from: [r1, r2, r3])
        let reverse = SummaryFeaturedSelector.select(from: [r3, r2, r1])
        XCTAssertEqual(forward.workID, 3)
        XCTAssertEqual(reverse.workID, 3)
        XCTAssertEqual(forward.workID, reverse.workID, "反序输入应选同一 featured")
    }

    func testFeaturedArtworkNonEmptyPreserved() {
        let d = Date()
        let r = rec(workID: 1, startedAt: d, lastActiveAt: d, artworkURL: "https://ex.com/c.jpg")
        let result = SummaryFeaturedSelector.select(from: [r])
        XCTAssertEqual(result.artwork, "https://ex.com/c.jpg")
    }

    // MARK: - 内嵌区域

    func testAllFramesContainedAcrossMultipleSizes() {
        for size in [CGSize(width: 280, height: 184),
                     CGSize(width: 320, height: 184),
                     CGSize(width: 390, height: 192),
                     CGSize(width: 414, height: 204),
                     CGSize(width: 200, height: 160)] {
            XCTAssertTrue(HeroPanelLayout.allFramesContainedInOuterBounds(in: size),
                          "容器 \(size) 下所有子 frame 应 contained in outer bounds")
        }
    }

    func testCoverNeverExceedsOuterFrame() {
        // 封面四边严格在内嵌范围内
        for size in [CGSize(width: 280, height: 184), CGSize(width: 390, height: 192)] {
            let cover = HeroPanelLayout.coverFrame(in: size)
            XCTAssertGreaterThanOrEqual(cover.minX, HeroPanelLayout.contentInset)
            XCTAssertGreaterThanOrEqual(cover.minY, HeroPanelLayout.contentInset)
            XCTAssertLessThanOrEqual(cover.maxX, size.width - HeroPanelLayout.contentInset)
            XCTAssertLessThanOrEqual(cover.maxY, size.height - HeroPanelLayout.contentInset)
        }
    }

    func testRightColumnNeverExceedsOuterFrame() {
        for size in [CGSize(width: 280, height: 184), CGSize(width: 390, height: 192)] {
            let right = HeroPanelLayout.rightColumnFrame(in: size)
            XCTAssertGreaterThanOrEqual(right.minX, HeroPanelLayout.contentInset)
            XCTAssertLessThanOrEqual(right.maxX, size.width - HeroPanelLayout.contentInset)
        }
    }

    func testContentCoverRightColumnDoNotOverlap() {
        // 封面与右内容不应重叠（右内容左边界 >= 封面右边界 + 间距）
        let container = CGSize(width: 390, height: 192)
        let cover = HeroPanelLayout.coverFrame(in: container)
        let right = HeroPanelLayout.rightColumnFrame(in: container)
        XCTAssertGreaterThanOrEqual(right.minX, cover.maxX + HeroPanelLayout.columnSpacing,
                                     "右内容应在封面右侧 + 间距，不重叠")
    }

    // MARK: - 记录夹具

    private func rec(workID: Int,
                     startedAt: Date,
                     lastActiveAt: Date? = nil,
                     workTitle: String = "",
                     circleName: String = "",
                     artworkURL: String = "",
                     sessionID: String = "test-session",
                     statisticalDay: String = "2026-01-01") -> ListeningSessionRecord {
        ListeningSessionRecord(from: ListeningSession(
            sessionID: sessionID,
            workID: workID,
            trackHash: nil,
            trackTitle: "",
            startedAt: startedAt,
            endedAt: nil,
            listenSeconds: 0,
            isClosed: false,
            revision: 0,
            createdAt: startedAt,
            updatedAt: startedAt,
            workTitle: workTitle,
            circleName: circleName,
            sourceID: "",
            lastActiveAt: lastActiveAt ?? startedAt,
            trackCount: 0,
            completed: false,
            statisticalDay: statisticalDay,
            artworkURL: artworkURL))
    }
}
