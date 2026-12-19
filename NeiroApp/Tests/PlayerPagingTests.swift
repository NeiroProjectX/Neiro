import XCTest
@testable import Neiro

/// 播放器横向切页：状态机、手势方向锁与翻页边界纯函数单元测试。
@MainActor
final class PlayerPagingTests: XCTestCase {

    private let screenWidth: CGFloat = 390
    private let screenHeight: CGFloat = 844

    /// 展开到 expanded 稳态（等待 transitionDuration 完成）。
    private func makeExpandedCoordinator() async -> PlayerPresentationCoordinator {
        let c = PlayerPresentationCoordinator()
        c.expand()
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while (c.phase != .expanded || c.isAnimating) && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(c.phase, .expanded)
        XCTAssertFalse(c.isAnimating)
        return c
    }

    // MARK: - PlayerPagingMetrics 边界与指标

    func testEffectiveTranslation() {
        XCTAssertEqual(PlayerPagingMetrics.effectiveTranslation(0), 0)
        XCTAssertEqual(PlayerPagingMetrics.effectiveTranslation(12), 0)
        XCTAssertEqual(PlayerPagingMetrics.effectiveTranslation(13), 1)
        XCTAssertEqual(PlayerPagingMetrics.effectiveTranslation(-12), 0)
        XCTAssertEqual(PlayerPagingMetrics.effectiveTranslation(-13), -1)
        XCTAssertEqual(PlayerPagingMetrics.effectiveTranslation(100), 88)
        XCTAssertEqual(PlayerPagingMetrics.effectiveTranslation(-100), -88)
        XCTAssertEqual(PlayerPagingMetrics.effectiveTranslation(.nan), 0)
        XCTAssertEqual(PlayerPagingMetrics.effectiveTranslation(.infinity), 0)
    }

    func testProgressClampingAndMapping() {
        let pageCount = 3
        let width: CGFloat = 400

        // 从第 0 页向左拖拽（dx < 0），有效位移推动进度向 1 前进
        let deadZone = PlayerPagingMetrics.deadZone // 12
        let pHalf = PlayerPagingMetrics.progress(
            translationWidth: -(200 + deadZone),
            pageIndex: 0,
            pageCount: pageCount,
            pageWidth: width
        )
        XCTAssertEqual(pHalf, 0.5, accuracy: 0.001)

        let pOne = PlayerPagingMetrics.progress(
            translationWidth: -(400 + deadZone),
            pageIndex: 0,
            pageCount: pageCount,
            pageWidth: width
        )
        XCTAssertEqual(pOne, 1.0, accuracy: 0.001)

        // 单次拖动最大只能推进一页并在边界钳制
        let pOver = PlayerPagingMetrics.progress(
            translationWidth: -1000,
            pageIndex: 0,
            pageCount: pageCount,
            pageWidth: width
        )
        XCTAssertEqual(pOver, 1.0, accuracy: 0.001, "单次拖动最多推进 1 页")

        // 第 0 页向右拖拽不越界
        let pUnder = PlayerPagingMetrics.progress(
            translationWidth: 200,
            pageIndex: 0,
            pageCount: pageCount,
            pageWidth: width
        )
        XCTAssertEqual(pUnder, 0.0, accuracy: 0.001, "第 0 页向右不越界")

        // 第 1 页向右拖拽（dx > 0），回到第 0 页
        let pBack = PlayerPagingMetrics.progress(
            translationWidth: 200 + deadZone,
            pageIndex: 1,
            pageCount: pageCount,
            pageWidth: width
        )
        XCTAssertEqual(pBack, 0.5, accuracy: 0.001)

        // 第 2 页（最后一页）向左拖拽不越界
        let pLastOver = PlayerPagingMetrics.progress(
            translationWidth: -400,
            pageIndex: 2,
            pageCount: pageCount,
            pageWidth: width
        )
        XCTAssertEqual(pLastOver, 2.0, accuracy: 0.001, "最后一页向左不越界")
    }

    func testTargetIndexThresholds() {
        let pageCount = 3
        let width: CGFloat = 100
        let deadZone = PlayerPagingMetrics.deadZone // 12

        // 未达阈值（snapRatio 0.35）：有效位移 20pt < 35pt，预测位移也未达标
        let stay = PlayerPagingMetrics.targetIndex(
            translationWidth: -(20 + deadZone),
            predictedWidth: -(20 + deadZone),
            pageIndex: 0,
            pageCount: pageCount,
            pageWidth: width
        )
        XCTAssertEqual(stay, 0, "位移未达 35% 应保持当前页")

        // 超过阈值（35%）：有效位移 40pt >= 35pt，翻到第 1 页
        let advance = PlayerPagingMetrics.targetIndex(
            translationWidth: -(40 + deadZone),
            predictedWidth: -(40 + deadZone),
            pageIndex: 0,
            pageCount: pageCount,
            pageWidth: width
        )
        XCTAssertEqual(advance, 1, "位移超过 35% 应翻到下一页")

        // 快速轻扫：实际位移小（10pt），但预测位移越过 predictedSnapRatio (55%)
        let flick = PlayerPagingMetrics.targetIndex(
            translationWidth: -(10 + deadZone),
            predictedWidth: -(60 + deadZone),
            pageIndex: 0,
            pageCount: pageCount,
            pageWidth: width
        )
        XCTAssertEqual(flick, 1, "预测位移超过 55% 轻扫应翻页")

        // 从第 1 页向右翻回第 0 页
        let back = PlayerPagingMetrics.targetIndex(
            translationWidth: 40 + deadZone,
            predictedWidth: 40 + deadZone,
            pageIndex: 1,
            pageCount: pageCount,
            pageWidth: width
        )
        XCTAssertEqual(back, 0, "向右位移超过 35% 应翻回上一页")

        // 边界钳制：最后一页继续左划不超出
        let lastClamped = PlayerPagingMetrics.targetIndex(
            translationWidth: -80,
            predictedWidth: -100,
            pageIndex: 2,
            pageCount: pageCount,
            pageWidth: width
        )
        XCTAssertEqual(lastClamped, 2, "最后一页翻页目标不超出范围")

        // 边界钳制：第 0 页右划不为负
        let firstClamped = PlayerPagingMetrics.targetIndex(
            translationWidth: 80,
            predictedWidth: 100,
            pageIndex: 0,
            pageCount: pageCount,
            pageWidth: width
        )
        XCTAssertEqual(firstClamped, 0, "第 0 页翻页目标不为负")
    }

    // MARK: - PlayerPresentationCoordinator 切页状态机

    func testCoordinatorInitialPagingState() {
        let c = PlayerPresentationCoordinator()
        XCTAssertEqual(c.currentPageIndex, 0)
        XCTAssertEqual(c.pagingProgress, 0)
        XCTAssertFalse(c.isPaging)
    }

    func testCoordinatorUpdateAndCancelPageDrag() async {
        let c = await makeExpandedCoordinator()
        XCTAssertEqual(c.phase, .expanded)

        c.updatePageDrag(translationWidth: -112, pageWidth: screenWidth, pageCount: 3)
        XCTAssertTrue(c.isPaging)
        XCTAssertGreaterThan(c.pagingProgress, 0)

        c.cancelPageDrag()
        XCTAssertEqual(c.pagingProgress, 0, accuracy: 0.001)
        XCTAssertEqual(c.currentPageIndex, 0)
    }

    func testCoordinatorEndPageDragAdvancesPage() async {
        let c = await makeExpandedCoordinator()

        // 拖拽幅度达 50% 页宽
        c.updatePageDrag(translationWidth: -(screenWidth * 0.5 + 12), pageWidth: screenWidth, pageCount: 3)
        XCTAssertTrue(c.isPaging)

        c.endPageDrag(
            translationWidth: -(screenWidth * 0.5 + 12),
            predictedWidth: -(screenWidth * 0.5 + 12),
            pageWidth: screenWidth,
            pageCount: 3
        )
        XCTAssertEqual(c.currentPageIndex, 1, "吸附目标为第 1 页")
        XCTAssertEqual(c.pagingProgress, 1.0, accuracy: 0.001)
    }

    func testCoordinatorMutualExclusionDuringPaging() async {
        let c = await makeExpandedCoordinator()

        // 激活切页拖拽
        c.updatePageDrag(translationWidth: -100, pageWidth: screenWidth, pageCount: 3)
        XCTAssertTrue(c.isPaging)
        XCTAssertGreaterThan(c.pagingProgress, 0)

        // 尝试触发下滑收起：应被门禁完全忽略
        c.updateVerticalDrag(effectiveY: 100, screenHeight: screenHeight)
        XCTAssertEqual(c.cardProgress, 1.0, "切页期间下滑不得改变 cardProgress")

        // 尝试触发左边缘右滑：应被门禁完全忽略
        c.updateHorizontalDrag(dragWidth: 100, screenWidth: screenWidth)
        XCTAssertEqual(c.horizontalProgress, 0.0, "切页期间右滑不得改变 horizontalProgress")

        // 尝试打开歌词：应被门禁完全忽略
        c.openLyrics()
        XCTAssertFalse(c.isLyricsPresented, "切页期间不得打开歌词")
    }

    func testCoordinatorSelectPageDirectly() {
        let c = PlayerPresentationCoordinator()
        c.selectPage(at: 2, pageCount: 4, animated: false)
        XCTAssertEqual(c.currentPageIndex, 2)
        XCTAssertEqual(c.pagingProgress, 2.0)

        // 溢出钳制
        c.selectPage(at: 99, pageCount: 4, animated: false)
        XCTAssertEqual(c.currentPageIndex, 3)
        XCTAssertEqual(c.pagingProgress, 3.0)

        c.selectPage(at: -5, pageCount: 4, animated: false)
        XCTAssertEqual(c.currentPageIndex, 0)
        XCTAssertEqual(c.pagingProgress, 0.0)
    }

    func testCoordinatorResetPagingOnStop() async {
        let c = await makeExpandedCoordinator()
        c.selectPage(at: 1, pageCount: 3, animated: false)
        XCTAssertEqual(c.currentPageIndex, 1)

        c.resetAfterPlaybackStopped()
        XCTAssertEqual(c.currentPageIndex, 0)
        XCTAssertEqual(c.pagingProgress, 0)
        XCTAssertFalse(c.isPaging)
        XCTAssertEqual(c.phase, .mini)
    }

    func testCoordinatorVerticalDragOnFeaturePage() async {
        let c = await makeExpandedCoordinator()

        // 切换到第 1 页（功能页）
        c.selectPage(at: 1, pageCount: 2, animated: false)
        XCTAssertEqual(c.currentPageIndex, 1)
        XCTAssertEqual(c.pagingProgress, 1.0)
        XCTAssertFalse(c.isPaging)

        // 在功能页下滑：必须能够驱动 cardProgress 收起播放器
        c.updateVerticalDrag(effectiveY: 200, screenHeight: screenHeight)
        XCTAssertLessThan(c.cardProgress, 1.0, "功能页下滑应能驱动 cardProgress")

        // 释放达到关闭阈值：触发收起
        c.endVerticalDrag(
            effectiveY: PlayerVerticalDragMetrics.dismissThreshold + 10,
            screenHeight: screenHeight,
            effectivePredictedY: PlayerVerticalDragMetrics.predictedDismissThreshold + 10
        )
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while c.phase != .mini, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(c.phase, .mini, "功能页下滑释放后应成功收起播放器至 mini")
        XCTAssertEqual(c.currentPageIndex, 0, "收起后复位至第 0 页")
    }

    // MARK: - PlayerPagePreferences 配置解析纯函数

    func testOrderedPagesParsing() {
        // 空字符串返回默认顺序（仅专属打点与胶囊页）
        let def = PlayerPagePreferences.orderedPages(from: "")
        XCTAssertEqual(def, [.marker])

        // 历史配置包含旧页面时安全过滤，仅保留合法 marker
        let legacy = PlayerPagePreferences.orderedPages(from: "effects,marker,pan,statistics")
        XCTAssertEqual(legacy, [.marker])

        // 非法字符过滤，返回默认值
        let invalid = PlayerPagePreferences.orderedPages(from: "unknown,garbage")
        XCTAssertEqual(invalid, [.marker])
    }

    func testDisabledPagesParsing() {
        let empty = PlayerPagePreferences.disabledPages(from: "")
        XCTAssertTrue(empty.isEmpty)

        // 旧页面标识已失效，被安全过滤
        let legacy = PlayerPagePreferences.disabledPages(from: "pan,statistics")
        XCTAssertTrue(legacy.isEmpty)

        // 禁用 marker
        let disabled = PlayerPagePreferences.disabledPages(from: "marker")
        XCTAssertEqual(disabled, [.marker])
    }

    func testActiveDescriptorsFiltering() {
        // 翻页关闭时返回空数组
        let disabledContainer = PlayerPagePreferences.activeDescriptors(
            orderString: "marker",
            disabledString: "",
            isPagingEnabled: false
        )
        XCTAssertTrue(disabledContainer.isEmpty)

        // 翻页开启时返回专属打点与胶囊页
        let active = PlayerPagePreferences.activeDescriptors(
            orderString: "marker",
            disabledString: "",
            isPagingEnabled: true
        )
        XCTAssertEqual(active.map(\.page), [.marker])

        // marker 被禁用时返回空数组
        let deactivated = PlayerPagePreferences.activeDescriptors(
            orderString: "marker",
            disabledString: "marker",
            isPagingEnabled: true
        )
        XCTAssertTrue(deactivated.isEmpty)
    }
}
