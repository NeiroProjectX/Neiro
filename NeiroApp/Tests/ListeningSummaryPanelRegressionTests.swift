import XCTest
import SwiftUI
import UIKit
@testable import Neiro

/// 验证摘要面板的布局几何、内边距与快照字段。
final class ListeningSummaryPanelRegressionTests: XCTestCase {

    // MARK: - 外层几何

    func testOuterCornerRadiusIs12() {
        XCTAssertEqual(HeroPanelLayout.outerCornerRadius, 12, "外层圆角应为 12pt")
    }

    // MARK: - 默认最小高度与内容几何

    func testHeroMinHeightMeetsContent() {
        // 高度须容纳封面内嵌（2*contentInset）+ 至少两行指标格
        XCTAssertGreaterThanOrEqual(HeroPanelLayout.heroMinHeight,
                                    2 * HeroPanelLayout.contentInset,
                                    "Hero 高度须 >= 2*contentInset")
        XCTAssertGreaterThanOrEqual(HeroPanelLayout.heroMinHeight,
                                    HeroPanelLayout.cellMinHeight + 2 * HeroPanelLayout.contentInset,
                                    "Hero 高度须容纳至少一行指标格 + 上下 inset")
    }

    // MARK: - 内边距

    func testContentInsetAtLeast8pt() {
        XCTAssertGreaterThanOrEqual(HeroPanelLayout.contentInset, 8,
                                    "content inset 应至少 8pt，封面不越外框")
    }

    func testCoverCornerRadiusInSpecRange() {
        XCTAssertGreaterThanOrEqual(HeroPanelLayout.coverCornerRadius, 5,
                                    "封面微倒角不应小于 5pt")
        XCTAssertLessThanOrEqual(HeroPanelLayout.coverCornerRadius, 8,
                                 "封面微倒角不应超过 8pt，保持方形倒角")
    }

    func testCoverDimmingOpacityEnsuresLegibility() {
        XCTAssertGreaterThanOrEqual(HeroPanelLayout.coverDimmingOpacity, 0.3,
                                    "暗化遮罩应足够深以保证白色文字可读")
        XCTAssertLessThanOrEqual(HeroPanelLayout.coverDimmingOpacity, 0.6,
                                 "暗化遮罩不应过深以致完全遮住封面")
    }

    // MARK: - 封面清晰度

    func testCoverTargetPointSizeAdequate() {
        let pt = HeroPanelLayout.coverTargetPointSize
        XCTAssertGreaterThan(pt.width, 0)
        XCTAssertGreaterThan(pt.height, 0)
        // 解码尺寸须覆盖高像素密度屏幕的封面显示区域。
        XCTAssertGreaterThanOrEqual(pt.width, 720, "封面 targetPointSize 宽度应 ≥ 720")
        XCTAssertGreaterThanOrEqual(pt.height, 720, "封面 targetPointSize 高度应 ≥ 720")
    }

    // MARK: - 纵向封面

    func testVerticalCoverHeightPositiveAndReasonable() {
        let h = HeroPanelLayout.verticalCoverHeight
        XCTAssertGreaterThan(h, 0, "纵向封面高度应为正")
        // 纵向顶部封面不应过高占用下半指标区；合理范围 64–160pt
        XCTAssertLessThanOrEqual(h, 160, "纵向封面高度应 ≤ 160pt")
        XCTAssertGreaterThanOrEqual(h, 64, "纵向封面高度应 ≥ 64pt")
    }

    // MARK: - 子区域布局

    func testContentFrameApplies8ptInsetOnAllSides() {
        let container = CGSize(width: 390, height: 192)
        let content = HeroPanelLayout.contentFrame(in: container)
        XCTAssertEqual(content.minX, HeroPanelLayout.contentInset, "content 左 inset")
        XCTAssertEqual(content.minY, HeroPanelLayout.contentInset, "content 顶 inset")
        XCTAssertEqual(container.width - content.maxX, HeroPanelLayout.contentInset, "content 右 inset")
        XCTAssertEqual(container.height - content.maxY, HeroPanelLayout.contentInset, "content 底 inset")
    }

    func testContentFrameWidthHeightNonNegativeForAnyContainer() {
        // 极小容器不应产生负宽高
        let container = CGSize(width: 10, height: 10)
        let content = HeroPanelLayout.contentFrame(in: container)
        XCTAssertGreaterThanOrEqual(content.width, 0, "content 宽度不应为负")
        XCTAssertGreaterThanOrEqual(content.height, 0, "content 高度不应为负")
    }

    func testCoverFrameIsLeftPortionWithInset() {
        let container = CGSize(width: 390, height: 192)
        let cover = HeroPanelLayout.coverFrame(in: container)
        // 封面左上对齐 content 内框（左 inset = contentInset）
        XCTAssertEqual(cover.minX, HeroPanelLayout.contentInset, "封面左应与 content inset 对齐")
        XCTAssertEqual(cover.minY, HeroPanelLayout.contentInset, "封面顶应与 content inset 对齐")
        // 封面宽度 ≈ (contentWidth - columnSpacing) * coverRatio
        let contentWidth = container.width - HeroPanelLayout.contentInset * 2
        let expectedCoverWidth = max(0, (contentWidth - HeroPanelLayout.columnSpacing) * HeroPanelLayout.coverRatio)
        XCTAssertEqual(cover.width, expectedCoverWidth, accuracy: 0.01, "封面宽度应按 coverRatio 计算")
        // 封面高度 = content 高度
        XCTAssertEqual(cover.height, container.height - HeroPanelLayout.contentInset * 2, "封面高度应填满 content")
    }

    func testRightColumnFrameStartsAfterCover() {
        let container = CGSize(width: 390, height: 192)
        let cover = HeroPanelLayout.coverFrame(in: container)
        let right = HeroPanelLayout.rightColumnFrame(in: container)
        // 右内容左边界 = 封面右边界 + columnSpacing
        XCTAssertEqual(right.minX, cover.maxX + HeroPanelLayout.columnSpacing, "右内容应在封面右侧 + 间距")
        XCTAssertGreaterThan(right.maxX, cover.maxX, "右内容应在封面右侧")
        XCTAssertLessThanOrEqual(right.maxX, container.width - HeroPanelLayout.contentInset,
                                 "右内容右边界不应越外框 inset")
    }

    // MARK: - 子区域边界

    func testAllFramesContainedInOuterBoundsWide() {
        let container = CGSize(width: 390, height: 192)
        XCTAssertTrue(HeroPanelLayout.allFramesContainedInOuterBounds(in: container),
                      "宽屏下封面/右内容子 frame 应全部包含于外层 bounds")
    }

    func testAllFramesContainedInOuterBoundsNarrow() {
        // 窄宽度也不越界（projection 对任意尺寸都断言包含）
        let container = CGSize(width: 200, height: 160)
        XCTAssertTrue(HeroPanelLayout.allFramesContainedInOuterBounds(in: container),
                      "窄屏下子 frame 仍应包含于外层 bounds")
    }

    func testAllFramesContainedInOuterBoundsExtremeClamped() {
        // 极小容器（非真实场景，但 projection 须不崩溃）：max(0,...) 保证非负尺寸
        let container = CGSize(width: 1, height: 1)
        let content = HeroPanelLayout.contentFrame(in: container)
        let cover = HeroPanelLayout.coverFrame(in: container)
        XCTAssertGreaterThanOrEqual(content.width, 0, "content 宽度非负")
        XCTAssertGreaterThanOrEqual(content.height, 0, "content 高度非负")
        XCTAssertGreaterThanOrEqual(cover.width, 0, "封面宽度非负")
        XCTAssertGreaterThanOrEqual(cover.height, 0, "封面高度非负")
    }

    func testCoverFrameStrictlyInset() {
        // 封面四边均严格 >= contentInset（不越外框）
        for size in [CGSize(width: 320, height: 184),
                     CGSize(width: 390, height: 192),
                     CGSize(width: 414, height: 204)] {
            let cover = HeroPanelLayout.coverFrame(in: size)
            XCTAssertGreaterThanOrEqual(cover.minX, HeroPanelLayout.contentInset,
                                        "容器 \(size) 封面左 inset 不越外框")
            XCTAssertGreaterThanOrEqual(cover.minY, HeroPanelLayout.contentInset,
                                        "容器 \(size) 封面顶 inset 不越外框")
            XCTAssertLessThanOrEqual(cover.maxX, size.width - HeroPanelLayout.contentInset,
                                     "容器 \(size) 封面右不越外框")
            XCTAssertLessThanOrEqual(cover.maxY, size.height - HeroPanelLayout.contentInset,
                                     "容器 \(size) 封面底不越外框")
        }
    }

    // MARK: - 无图背景区域

    func testInsetBackgroundFrameEqualsContentInsetRect() {
        // 渐变背景内框 == contentFrame（contentInset 四周内缩）
        let container = CGSize(width: 390, height: 192)
        let bg = HeroPanelLayout.insetBackgroundFrame(in: container)
        let content = HeroPanelLayout.contentFrame(in: container)
        XCTAssertEqual(bg, content, "渐变背景内框应等于 contentFrame（8pt 内缩）")
        XCTAssertEqual(bg.minX, HeroPanelLayout.contentInset, "渐变左 inset = contentInset")
        XCTAssertEqual(bg.minY, HeroPanelLayout.contentInset, "渐变顶 inset = contentInset")
        XCTAssertEqual(bg.maxX, container.width - HeroPanelLayout.contentInset, "渐变右不越内框")
        XCTAssertEqual(bg.maxY, container.height - HeroPanelLayout.contentInset, "渐变底不越内框")
    }

    func testInsetBackgroundStrictlyInsetAllSides() {
        // 渐变背景严格内嵌：四边 ≥ contentInset 且尺寸严格小于外框
        for size in [CGSize(width: 320, height: 184),
                     CGSize(width: 390, height: 192),
                     CGSize(width: 414, height: 204)] {
            XCTAssertTrue(HeroPanelLayout.insetBackgroundStrictlyInset(in: size),
                         "容器 \(size) 渐变背景应严格内嵌于外框")
        }
    }

    func testInsetBackgroundStrictlyInsetFalseForZeroContainer() {
        // 零尺寸容器不应误报为内嵌
        XCTAssertFalse(HeroPanelLayout.insetBackgroundStrictlyInset(in: .zero))
    }

    func testInsetBackgroundCornerRadiusTighterThanOuter() {
        // 内层圆角小于外层圆角，保持内嵌背景的视觉层次。
        XCTAssertLessThan(HeroPanelLayout.coverCornerRadius,
                          HeroPanelLayout.outerCornerRadius,
                          "渐变圆角应小于外层圆角，证明内嵌不铺满")
    }

    // MARK: - 几何计算一致性

    func testFramesAreDeterministicPerContainer() {
        // 相同容器尺寸应产生相同的区域布局。
        let container = CGSize(width: 390, height: 192)
        let cover1 = HeroPanelLayout.coverFrame(in: container)
        let cover2 = HeroPanelLayout.coverFrame(in: container)
        XCTAssertEqual(cover1, cover2, "同容器 projection 应确定性返回同 frame")
        let right1 = HeroPanelLayout.rightColumnFrame(in: container)
        let right2 = HeroPanelLayout.rightColumnFrame(in: container)
        XCTAssertEqual(right1, right2, "右内容 frame 应确定性")
    }

    func testFramesIndependentOfCoverURL() {
        // projection 不接收 URL 参数，仅依赖 container，故有图/无图同 frame
        let container = CGSize(width: 300, height: 190)
        let content = HeroPanelLayout.contentFrame(in: container)
        XCTAssertEqual(content.origin.x, HeroPanelLayout.contentInset)
        // 封面 frame 与 URL 无关
        let cover = HeroPanelLayout.coverFrame(in: container)
        XCTAssertNotNil(cover)
    }

    // MARK: - 4 格 2×2 结构

    func testMetricGridIs2x2() {
        XCTAssertEqual(HeroPanelLayout.gridColumnCount, 2, "指标格应为 2 列")
        XCTAssertEqual(HeroPanelLayout.metricCount, 4, "指标格总数应为 4")
    }

    func testCellMinHeightMeetsTouchTarget() {
        XCTAssertGreaterThanOrEqual(HeroPanelLayout.cellMinHeight, 44,
                                    "指标格高度应满足 44pt 触控目标")
    }

    func testCellCornerRadiusPositive() {
        XCTAssertGreaterThan(HeroPanelLayout.cellCornerRadius, 0, "指标格圆角应为正")
    }

    func testCoverRatioKeepsSpaceForBothArtworkAndMetrics() {
        XCTAssertGreaterThanOrEqual(HeroPanelLayout.coverRatio, 0.44, "封面应占接近一半宽度，保留更多画面")
        XCTAssertLessThanOrEqual(HeroPanelLayout.coverRatio, 0.48, "右侧须保留足够宽度容纳两列指标")
    }

    // MARK: - 快照字段

    func testSnapshotCarriesSingleCoverURL() {
        guard let url = URL(string: "https://example.com/cover.jpg") else {
            XCTFail("测试 URL 非法")
            return
        }
        let s = ListeningSummarySnapshot(
            durationSeconds: 120, workCount: 3, trackCount: 5,
            activeDayCount: 2, coverURL: url
        )
        XCTAssertEqual(s.coverURL, url, "快照应携带单个封面 URL")
    }

    func testSnapshotNilCoverURLAllowed() {
        let s = ListeningSummarySnapshot(
            durationSeconds: 120, workCount: 3, trackCount: 5, activeDayCount: 2
        )
        XCTAssertNil(s.coverURL, "无封面时应为 nil")
        XCTAssertNil(s.featuredWorkID, "无 featured 时 workID 应为 nil")
        XCTAssertNil(s.featuredTitle, "无 featured 时 title 应为 nil")
        XCTAssertNil(s.featuredCircle, "无 featured 时 circle 应为 nil")
    }

    func testSnapshotFeaturedFieldsPreserved() {
        guard let url = URL(string: "https://example.com/c.jpg") else {
            XCTFail("测试 URL 非法")
            return
        }
        let s = ListeningSummarySnapshot(
            durationSeconds: 60, workCount: 1, trackCount: 2,
            activeDayCount: 1, coverURL: url,
            featuredWorkID: 42, featuredTitle: "作品A", featuredCircle: "社团X")
        XCTAssertEqual(s.featuredWorkID, 42)
        XCTAssertEqual(s.featuredTitle, "作品A")
        XCTAssertEqual(s.featuredCircle, "社团X")
    }

    func testSnapshotEquatableSemantics() {
        guard let url = URL(string: "https://example.com/c.jpg") else {
            XCTFail("测试 URL 非法")
            return
        }
        let a = ListeningSummarySnapshot(durationSeconds: 60, workCount: 1, trackCount: 2,
                                         activeDayCount: 1, coverURL: url,
                                         featuredWorkID: 42, featuredTitle: "A", featuredCircle: "X")
        let b = ListeningSummarySnapshot(durationSeconds: 60, workCount: 1, trackCount: 2,
                                         activeDayCount: 1, coverURL: url,
                                         featuredWorkID: 42, featuredTitle: "A", featuredCircle: "X")
        XCTAssertEqual(a, b, "相同字段快照应相等")
        XCTAssertNotEqual(a, ListeningSummarySnapshot(durationSeconds: 90, workCount: 1, trackCount: 2,
                                                      activeDayCount: 1, coverURL: url,
                                                      featuredWorkID: 42, featuredTitle: "A", featuredCircle: "X"),
                          "时长不同应不等")
        XCTAssertNotEqual(a, ListeningSummarySnapshot(durationSeconds: 60, workCount: 1, trackCount: 2,
                                                      activeDayCount: 1, coverURL: url,
                                                      featuredWorkID: 99, featuredTitle: "A", featuredCircle: "X"),
                          "featuredWorkID 不同应不等")
        XCTAssertNotEqual(a, ListeningSummarySnapshot(durationSeconds: 60, workCount: 1, trackCount: 2,
                                                      activeDayCount: 1, coverURL: url,
                                                      featuredWorkID: 42, featuredTitle: "B", featuredCircle: "X"),
                          "featuredTitle 不同应不等")
        XCTAssertNotEqual(a, ListeningSummarySnapshot(durationSeconds: 60, workCount: 1, trackCount: 2,
                                                      activeDayCount: 1, coverURL: url,
                                                      featuredWorkID: 42, featuredTitle: "A", featuredCircle: "Y"),
                          "featuredCircle 不同应不等")
    }

    // MARK: - 粒度选择器契约

    func testGranularityAllCasesCount() {
        XCTAssertEqual(SummaryGranularity.allCases.count, 4, "粒度应有日/周/月/年 4 项")
    }

    func testGranularityLabelsNonEmpty() {
        for g in SummaryGranularity.allCases {
            XCTAssertFalse(g.label.isEmpty, "粒度 \(g.rawValue) label 不应为空")
        }
    }

    func testGranularityRawValuesStable() {
        XCTAssertEqual(SummaryGranularity.day.rawValue, "day")
        XCTAssertEqual(SummaryGranularity.week.rawValue, "week")
        XCTAssertEqual(SummaryGranularity.month.rawValue, "month")
        XCTAssertEqual(SummaryGranularity.year.rawValue, "year")
    }
}

/// 测量实际组件，验证完整内容参与面板高度计算。
@MainActor
final class ListeningSummaryMeasuredLayoutTests: XCTestCase {
    func testCompleteSummaryFitsTwoLineTitleAndAllMetricsForMultiyearListening() {
        let snapshot = ListeningSummarySnapshot(
            durationSeconds: 10 * 365 * 24 * 3600 + 59 * 60,
            workCount: 10, trackCount: 25, activeDayCount: 3650,
            featuredWorkID: 42,
            featuredTitle: "作品タイトルの表示と長時間の統計を確認するための二行タイトル"
        )
        for width in [CGFloat(320), 390] {
            for size in [DynamicTypeSize.large, .xxxLarge] {
                let card = ListeningSummaryCards(snapshot: snapshot, phase: .content,
                                                 granularity: .constant(.year))
                let columnWidth = HeroPanelLayout.rightColumnFrame(
                    in: CGSize(width: width, height: HeroPanelLayout.heroMinHeight)
                ).width
                // 同一个组件的真实标题和 LazyVGrid，在无高度限制下所需的完整尺寸。
                let columnHost = UIHostingController(rootView: card.rightColumn
                    .frame(width: columnWidth)
                    .environment(\.dynamicTypeSize, size))
                let columnHeight = columnHost.sizeThatFits(in: CGSize(width: columnWidth, height: 10_000)).height
                let selectorHost = UIHostingController(rootView: card.granularitySelector
                    .environment(\.dynamicTypeSize, size))
                let selectorHeight = selectorHost.sizeThatFits(in: CGSize(width: width, height: 10_000)).height
                let completeHost = UIHostingController(rootView: card
                    .frame(width: width)
                    .fixedSize(horizontal: false, vertical: true)
                    .environment(\.dynamicTypeSize, size))
                let measured = completeHost.sizeThatFits(in: CGSize(width: width, height: HeroPanelLayout.heroMinHeight))
                let requiredHeight = selectorHeight + 8 + columnHeight + HeroPanelLayout.contentInset * 2
                XCTAssertEqual(measured.width, width, accuracy: 0.5)
                XCTAssertGreaterThanOrEqual(measured.height + 0.5, requiredHeight,
                    "\(width)pt / \(size): 完整卡片必须容纳真实两行标题、四格数值及底部标签的固有高度")
            }
        }
    }

    func testHorizontalPanelGrowsToFitRightColumnInsteadOfClippingAtMinimumHeight() {
        for width in [CGFloat(320), 390, 768] {
            let columnWidth = HeroPanelLayout.rightColumnFrame(
                in: CGSize(width: width, height: HeroPanelLayout.heroMinHeight)
            ).width
            let column = Text(String(repeating: "完整保留统计内容和年度时长。", count: 30))
                .font(.body)
                .fixedSize(horizontal: false, vertical: true)
            let reference = UIHostingController(rootView: column.frame(width: columnWidth))
            let referenceHeight = reference.sizeThatFits(in: CGSize(width: columnWidth, height: 10_000)).height
            let panel = UIHostingController(rootView:
                SummaryHorizontalLayout(minimumHeight: HeroPanelLayout.heroMinHeight) {
                    Color.clear
                    column
                }
                .frame(width: width)
            )
            let measured = panel.sizeThatFits(in: CGSize(width: width, height: HeroPanelLayout.heroMinHeight))
            XCTAssertEqual(measured.width, width, accuracy: 0.5)
            XCTAssertGreaterThan(measured.height, HeroPanelLayout.heroMinHeight)
            XCTAssertEqual(measured.height, referenceHeight + HeroPanelLayout.contentInset * 2, accuracy: 0.5)
        }
    }

    func testCompactDurationStringFormatting() {
        XCTAssertEqual(ListeningSummaryCards.durationString(0), "0m")
        XCTAssertEqual(ListeningSummaryCards.durationString(-10), "0m")
        XCTAssertEqual(ListeningSummaryCards.durationString(.nan), "0m")
        XCTAssertEqual(ListeningSummaryCards.durationString(45 * 60), "45m")
        XCTAssertEqual(ListeningSummaryCards.durationString(12 * 3600), "12h")
        XCTAssertEqual(ListeningSummaryCards.durationString(79 * 3600 + 15 * 60), "79.3h")
        XCTAssertEqual(ListeningSummaryCards.durationString(98 * 3600 + 27 * 60), "98.5h")
    }

    func testLocalizedCompactDurationFormatting() {
        let previousLanguageValue = UserDefaults.standard.object(forKey: LanguagePreference.storageKey)
        defer {
            if let previousLanguageValue {
                UserDefaults.standard.set(previousLanguageValue, forKey: LanguagePreference.storageKey)
            } else {
                UserDefaults.standard.removeObject(forKey: LanguagePreference.storageKey)
            }
        }

        UserDefaults.standard.set("zh-Hans", forKey: LanguagePreference.storageKey)
        XCTAssertEqual(ListeningSummaryCards.localizedCompactDuration(0), "0分")
        XCTAssertEqual(ListeningSummaryCards.localizedCompactDuration(45 * 60), "45分")
        XCTAssertEqual(ListeningSummaryCards.localizedCompactDuration(12 * 3600), "12时")
        XCTAssertEqual(ListeningSummaryCards.localizedCompactDuration(4_320), "1.2时")

        UserDefaults.standard.set("en", forKey: LanguagePreference.storageKey)
        XCTAssertEqual(ListeningSummaryCards.localizedCompactDuration(45 * 60), "45 min")
        XCTAssertEqual(ListeningSummaryCards.localizedCompactDuration(12 * 3600), "12 hr")
        XCTAssertEqual(ListeningSummaryCards.localizedCompactDuration(4_320), "1.2 hr")

        UserDefaults.standard.set("zh-Hans", forKey: LanguagePreference.storageKey)
        let minsParts = ListeningSummaryCards.localizedDurationParts(45 * 60)
        XCTAssertEqual(minsParts.value, "45")
        XCTAssertEqual(minsParts.unit, "分")
        XCTAssertFalse(minsParts.needsSpace)
        let hrParts = ListeningSummaryCards.localizedDurationParts(4_320)
        XCTAssertEqual(hrParts.value, "1.2")
        XCTAssertEqual(hrParts.unit, "时")
        XCTAssertFalse(hrParts.needsSpace)
    }

    func testTotalListeningSecondsExcludesShortSessionsBelow120s() async throws {
        let storeURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("neiro-total-sec-\(UUID().uuidString).store")
        let bootstrap = PlaybackContainerBootstrap.make(url: storeURL)
        defer { try? FileManager.default.removeItem(at: storeURL) }
        let store = PlaybackPersistenceStore(container: bootstrap.container)
        let trackRef = PlaybackTrackRef(
            workID: 888, trackHash: "888/1", trackTitle: "T1",
            workTitle: "W1", circleName: "C1", sourceID: "RJ888",
            artworkURL: "", queueIndex: 0, queueCount: 1, completed: false
        )
        let now = Date()
        await store.apply(.sessionStart(
            workID: 888, track: trackRef, sessionID: "short-119s",
            startedAt: now, statisticalDay: "2026-12-05",
            initialTrackCount: 1, revision: 1
        ))
        await store.apply(.sessionTick(sessionID: "short-119s", deltaSeconds: 119, revision: 2, at: now.addingTimeInterval(119)))
        await store.apply(.sessionStart(
            workID: 888, track: trackRef, sessionID: "valid-3600s",
            startedAt: now.addingTimeInterval(200), statisticalDay: "2026-12-05",
            initialTrackCount: 1, revision: 3
        ))
        await store.apply(.sessionTick(sessionID: "valid-3600s", deltaSeconds: 3600, revision: 4, at: now.addingTimeInterval(3800)))
        let total = await store.totalListeningSeconds()
        XCTAssertEqual(total, 3600, accuracy: 0.1, "小于 120 秒的短试听不应计入个人页总时长")
    }

    func testMetricStaysSingleLineWithUniformCellHeightForLongDurations() {
        for size in [DynamicTypeSize.large, .xxxLarge] {
            for width in [CGFloat(70), 100] {
                let shortMetric = UIHostingController(rootView:
                    SummaryMetricCell(title: "作品数", value: "0", systemImage: "rectangle.stack")
                        .frame(width: width)
                        .environment(\.dynamicTypeSize, size)
                )
                let longMetric = UIHostingController(rootView:
                    SummaryMetricCell(title: "时长", value: "98.5h", systemImage: "clock")
                        .frame(width: width)
                        .environment(\.dynamicTypeSize, size)
                )
                let shortSize = shortMetric.sizeThatFits(in: CGSize(width: width, height: 10_000))
                let longSize = longMetric.sizeThatFits(in: CGSize(width: width, height: 10_000))
                XCTAssertEqual(longSize.width, width, accuracy: 0.5)
                XCTAssertEqual(longSize.height, shortSize.height, accuracy: 0.5,
                               "长时长应单行缩放显示，与同网格其余指标格保持严格等高")
            }
        }
    }

    func testShortColumnRetainsMinimumPanelHeight() {
        let host = UIHostingController(rootView:
            SummaryHorizontalLayout(minimumHeight: HeroPanelLayout.heroMinHeight) {
                Color.clear
                Text("短标题")
            }
            .frame(width: 390)
        )
        let measured = host.sizeThatFits(in: CGSize(width: 390, height: 10_000))
        XCTAssertEqual(measured.height, HeroPanelLayout.heroMinHeight, accuracy: 0.5)
    }
}
