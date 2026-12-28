import XCTest
import SwiftUI
@testable import Neiro

/// 验证统计页的值类型、交互、日期推进、加载恢复与必要的源码契约。
final class ListeningStatisticsRuntimeFixTests: XCTestCase {

    // MARK: - 源码检查辅助

    /// 读取相对路径指定的源码；文件缺失时显式断言失败。
    private func sourceFile(relativeToNeiroApp path: String) throws -> String {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent(path)
        let exists = FileManager.default.fileExists(atPath: url.path)
        XCTAssertTrue(exists, "源码文件不存在：\(url.path) — helper 路径推导错误")
        return try String(contentsOf: url, encoding: .utf8)
    }

    /// 去除行注释后执行源码字符串断言，避免注释误判。
    private func withoutComments(_ source: String) -> String {
        source.components(separatedBy: "\n")
            .map { line -> String in
                if let range = line.range(of: "//") { return String(line[..<range.lowerBound]) }
                return line
            }.joined(separator: "\n")
    }

    // MARK: - 摘要快照纯值类型契约

    /// ListeningSummarySnapshot 纯值类型：字段保留 + 默认 coverURL/featured 全 nil。
    func testListeningSummarySnapshotValueTypeAndDefaults() {
        let url = URL(string: "https://example.com/cover.jpg")
        let snap = ListeningSummarySnapshot(
            durationSeconds: 3600, workCount: 5, trackCount: 42,
            activeDayCount: 3, coverURL: url,
            featuredWorkID: 42, featuredTitle: "作品A", featuredCircle: "社团X",
            fallbackSiteCode: "RA")
        XCTAssertEqual(snap.durationSeconds, 3600)
        XCTAssertEqual(snap.workCount, 5)
        XCTAssertEqual(snap.trackCount, 42)
        XCTAssertEqual(snap.activeDayCount, 3)
        XCTAssertEqual(snap.coverURL, url)
        XCTAssertEqual(snap.featuredWorkID, 42)
        XCTAssertEqual(snap.featuredTitle, "作品A")
        XCTAssertEqual(snap.featuredCircle, "社团X")
        XCTAssertEqual(snap.fallbackSiteCode, "RA")
        // 默认 coverURL/featured/fallbackSiteCode 全 nil（无记录态）
        let snapNoCover = ListeningSummarySnapshot(
            durationSeconds: 0, workCount: 0, trackCount: 0, activeDayCount: 0)
        XCTAssertNil(snapNoCover.coverURL)
        XCTAssertNil(snapNoCover.featuredWorkID)
        XCTAssertNil(snapNoCover.featuredTitle)
        XCTAssertNil(snapNoCover.featuredCircle)
        XCTAssertNil(snapNoCover.fallbackSiteCode)
    }

    // MARK: - 独立紧凑删除命中

    /// 不同屏宽下，打开的卡片与按钮留白且不重叠；关闭时按钮不拦截命中。
    func testTimelineSwipeGeometryKeepsDeleteTargetSeparate() {
        for width in [CGFloat(220), 300, 420] {
            let card = CGRect(x: TimelineSwipeLayout.axisInset, y: 0,
                              width: width - TimelineSwipeLayout.axisInset, height: 100)
            let axis = CGRect(x: 0, y: 0, width: TimelineSwipeLayout.axisWidth, height: card.height)
            let button = CGRect(x: width - TimelineSwipeLayout.buttonWidth, y: 26,
                                width: TimelineSwipeLayout.buttonWidth, height: 48)
            let openedCard = card.offsetBy(dx: TimelineSwipeLayout.cardOffset(isOpen: true), dy: 0)
            let openedAxis = axis.offsetBy(dx: TimelineSwipeLayout.cardOffset(isOpen: true), dy: 0)
            XCTAssertFalse(openedCard.intersects(button))
            XCTAssertEqual(button.minX - openedCard.maxX, 10, accuracy: 0.01)
            XCTAssertLessThanOrEqual(openedAxis.maxX, 0, "时间和轨道随整行滑出裁剪边界")
            XCTAssertGreaterThanOrEqual(button.width, 44, "删除按钮保留可用的触摸目标")
            XCTAssertLessThanOrEqual(button.width, 52, "删除操作区保持紧凑")
            XCTAssertEqual(TimelineSwipeLayout.cardOffset(isOpen: false), 0)
            XCTAssertFalse(DeleteHitDecision.resolve(isSwipeOpen: false).allowsHitTesting)
            XCTAssertTrue(DeleteHitDecision.resolve(isSwipeOpen: true).allowsHitTesting)
        }
    }

    func testTimelineSummaryUsesCompactDurationAndBulletSeparator() {
        let previousLanguageValue = UserDefaults.standard.object(forKey: LanguagePreference.storageKey)
        UserDefaults.standard.set("zh-Hans", forKey: LanguagePreference.storageKey)
        defer {
            if let previousLanguageValue {
                UserDefaults.standard.set(previousLanguageValue, forKey: LanguagePreference.storageKey)
            } else {
                UserDefaults.standard.removeObject(forKey: LanguagePreference.storageKey)
            }
        }
        XCTAssertEqual(TimelineText.mergedSummary(trackCount: 10, sessionCount: 14, seconds: 2_280),
                       "10轨 • 14段 • 38分")
        XCTAssertEqual(TimelineText.mergedSummary(trackCount: 10, sessionCount: 14, seconds: 3_720),
                       "10轨 • 14段 • 1时2分")
        let values: [(Double, String)] = [(0, "0秒"), (59, "59秒"), (60, "1分"),
                                           (3_599, "59分"), (3_600, "1时"), (3_660, "1时1分")]
        for (seconds, expected) in values {
            XCTAssertEqual(TimelineText.duration(seconds), expected)
        }
        XCTAssertEqual(TimelineText.duration(.nan), "0秒")
        XCTAssertEqual(TimelineText.duration(.infinity), "0秒")
    }

    func testTimelineHeaderSeparatesWorkNavigationFromDisclosure() {
        XCTAssertEqual(TimelineHeaderAction.resolve(target: .work, isMerged: false), .openWork)
        XCTAssertEqual(TimelineHeaderAction.resolve(target: .work, isMerged: true), .openWork)
        XCTAssertEqual(TimelineHeaderAction.resolve(target: .disclosure, isMerged: true), .toggleExpansion)
        XCTAssertEqual(TimelineHeaderAction.resolve(target: .disclosure, isMerged: false), .none)
        XCTAssertEqual(TimelineHeaderAction.resolve(target: .work, isMerged: true, hasOpenSwipe: true), .closeSwipe)
        XCTAssertEqual(TimelineHeaderAction.resolve(target: .disclosure, isMerged: true, hasOpenSwipe: true), .closeSwipe)
        XCTAssertGreaterThanOrEqual(TimelineSwipeLayout.disclosureTargetSize, 44)
    }

    func testTimelineEntrySwipeKeepsDeleteButtonInsideCard() {
        for cardWidth in [CGFloat(220), 300, 420] {
            let innerBounds = CGRect(x: 10, y: 60, width: cardWidth - 20, height: 56)
            let button = CGRect(x: innerBounds.maxX - TimelineSwipeLayout.entryButtonWidth,
                                y: innerBounds.midY - 22,
                                width: TimelineSwipeLayout.entryButtonWidth, height: 44)
            let movedEntry = innerBounds.offsetBy(dx: TimelineSwipeLayout.entryOffset(isOpen: true), dy: 0)
            let movedAxis = CGRect(x: innerBounds.minX, y: innerBounds.minY, width: 6, height: 44)
                .offsetBy(dx: TimelineSwipeLayout.entryOffset(isOpen: true), dy: 0)
            XCTAssertTrue(innerBounds.contains(button), "子项按钮必须留在外卡片内边距内")
            XCTAssertFalse(movedEntry.intersects(button))
            XCTAssertEqual(button.minX - movedEntry.maxX, 8, accuracy: 0.01)
            XCTAssertLessThanOrEqual(movedAxis.maxX, innerBounds.minX, "紫点和灰线随子项一起移出裁剪边界")
            XCTAssertEqual(TimelineSwipeLayout.entryOffset(isOpen: false), 0)
        }
    }

    func testTimelineSwipeTargetReplacesGroupAndSiblingEntry() {
        let group = TimelineSwipeTarget.group("group-a")
        let first = TimelineSwipeTarget.entry(groupID: "group-a", entryID: "entry-a")
        let second = TimelineSwipeTarget.entry(groupID: "group-a", entryID: "entry-b")
        var target = TimelineSwipeTarget.afterDrag(current: group, target: first, canDelete: true,
                                                   translationWidth: -50, translationHeight: 2)
        XCTAssertEqual(target, first)
        target = TimelineSwipeTarget.afterDrag(current: target, target: second, canDelete: true,
                                               translationWidth: -50, translationHeight: 2)
        XCTAssertEqual(target, second)
        target = TimelineSwipeTarget.afterDrag(current: target, target: group, canDelete: true,
                                               translationWidth: -50, translationHeight: 2)
        XCTAssertEqual(target, group, "内外只保存一个目标，不保留另一处打开状态")
    }

    func testTimelineEntrySwipeIgnoresVerticalAndInvalidTargets() {
        let current = TimelineSwipeTarget.entry(groupID: "group-a", entryID: "entry-a")
        let other = TimelineSwipeTarget.entry(groupID: "group-a", entryID: "entry-b")
        XCTAssertEqual(TimelineSwipeTarget.afterDrag(current: current, target: other, canDelete: true,
                                                     translationWidth: -50, translationHeight: 100), current)
        XCTAssertEqual(TimelineSwipeTarget.afterDrag(current: current, target: other, canDelete: false,
                                                     translationWidth: -50, translationHeight: 2), current)
        XCTAssertNil(TimelineSwipeTarget.afterDrag(current: current, target: current, canDelete: true,
                                                  translationWidth: 50, translationHeight: 2))
    }
    /// RowInteractionDecision 纯交互决策：tap 导航/关闭，drag open/close/none。
    func testRowInteractionDecisionPureFunction() {
        XCTAssertEqual(RowInteractionDecision.resolveTap(isSwipeOpen: false, isOtherSwipeOpen: false), .navigate)
        XCTAssertEqual(RowInteractionDecision.resolveTap(isSwipeOpen: true, isOtherSwipeOpen: false), .closeSelf)
        XCTAssertEqual(RowInteractionDecision.resolveTap(isSwipeOpen: false, isOtherSwipeOpen: true), .closeOther)
        XCTAssertEqual(RowInteractionDecision.resolveDrag(translationWidth: -50, translationHeight: 5), .open)
        XCTAssertEqual(RowInteractionDecision.resolveDrag(translationWidth: 50, translationHeight: 5), .close)
        XCTAssertEqual(RowInteractionDecision.resolveDrag(translationWidth: 10, translationHeight: 5), .none)
        XCTAssertEqual(RowInteractionDecision.resolveDrag(translationWidth: 5, translationHeight: 50), .none, "纵向不处理")
    }

    func testTimelineSwipePhysicsClampingProgressAndRelease() {
        let openOffset = TimelineSwipeLayout.cardOffset(isOpen: true)
        XCTAssertEqual(TimelineSwipeLayout.clampedOffset(origin: 0, translation: -29, openOffset: openOffset), -29)
        XCTAssertEqual(TimelineSwipeLayout.clampedOffset(origin: 0, translation: 20, openOffset: openOffset), 0)
        XCTAssertEqual(TimelineSwipeLayout.clampedOffset(origin: 0, translation: -120, openOffset: openOffset), openOffset)
        XCTAssertEqual(TimelineSwipeLayout.revealProgress(offset: openOffset / 2, openOffset: openOffset), 0.5, accuracy: 0.001)

        let group = TimelineSwipeTarget.group("group-a")
        XCTAssertEqual(TimelineSwipeTarget.resolvedAfterDragEnd(
            origin: 0, target: group, canDelete: true, translationWidth: -35, cancelled: false), group)
        XCTAssertNil(TimelineSwipeTarget.resolvedAfterDragEnd(
            origin: 0, target: group, canDelete: true, translationWidth: -15, cancelled: false))
        XCTAssertEqual(TimelineSwipeTarget.resolvedAfterDragEnd(
            origin: openOffset, target: group, canDelete: true, translationWidth: 15, cancelled: false), group)
        XCTAssertNil(TimelineSwipeTarget.resolvedAfterDragEnd(
            origin: openOffset, target: group, canDelete: true, translationWidth: 35, cancelled: false))
        XCTAssertEqual(TimelineSwipeTarget.resolvedAfterDragEnd(
            origin: openOffset, target: group, canDelete: true, translationWidth: 40, cancelled: true), group)
    }

    func testFeaturedSourceCodePrefersRecordSourceThenSnapshotFallback() {
        let now = Date()
        let withSource = ListeningSessionRecord(from: ListeningSession(
            sessionID: "s1", workID: 1474424, trackHash: nil, trackTitle: "",
            startedAt: now, endedAt: nil, listenSeconds: 60, isClosed: true,
            revision: 1, createdAt: now, updatedAt: now,
            workTitle: "Work", circleName: "Circle", sourceID: "rj01474424",
            lastActiveAt: now, trackCount: 1, completed: false, statisticalDay: "2026-12-06", artworkURL: ""
        ))
        XCTAssertEqual(
            SummaryFeaturedSelector.resolvedSourceCode(featuredWorkID: 1474424, records: [withSource]),
            "RJ01474424"
        )

        let smallSelfHosted = ListeningSessionRecord(from: ListeningSession(
            sessionID: "s2", workID: 16572, trackHash: nil, trackTitle: "",
            startedAt: now, endedAt: nil, listenSeconds: 60, isClosed: true,
            revision: 1, createdAt: now, updatedAt: now,
            workTitle: "Work2", circleName: "Circle", sourceID: "",
            lastActiveAt: now, trackCount: 1, completed: false, statisticalDay: "2026-12-06", artworkURL: ""
        ))
        XCTAssertEqual(
            SummaryFeaturedSelector.resolvedSourceCode(featuredWorkID: 16572, records: [smallSelfHosted]),
            "#16572"
        )

        let noSourceCatalog = ListeningSessionRecord(from: ListeningSession(
            sessionID: "s3", workID: 654321, trackHash: nil, trackTitle: "",
            startedAt: now, endedAt: nil, listenSeconds: 60, isClosed: true,
            revision: 1, createdAt: now, updatedAt: now,
            workTitle: "Work3", circleName: "Circle", sourceID: "",
            lastActiveAt: now, trackCount: 1, completed: false, statisticalDay: "2026-12-06", artworkURL: ""
        ))
        XCTAssertEqual(
            SummaryFeaturedSelector.resolvedSourceCode(featuredWorkID: 654321, records: [noSourceCatalog]),
            "RJ654321"
        )
        XCTAssertNil(SummaryFeaturedSelector.resolvedSourceCode(featuredWorkID: nil, records: [withSource]))
    }

    // MARK: - PlaybackWorkSnapshot + destination

    /// PlaybackWorkSnapshot 值类型：Sendable Equatable，承载 workID/title/circle/artworkURL。
    func testPlaybackWorkSnapshotValueType() {
        let url = URL(string: "https://example.com/cover.jpg")
        let snap = PlaybackWorkSnapshot(workID: 42, title: "作品A", circle: "社团B", artworkURL: url)
        XCTAssertEqual(snap.workID, 42)
        XCTAssertEqual(snap.title, "作品A")
        XCTAssertEqual(snap.circle, "社团B")
        XCTAssertEqual(snap.artworkURL, url)
        let snap2 = PlaybackWorkSnapshot(workID: 42, title: "作品A", circle: "社团B", artworkURL: url)
        XCTAssertEqual(snap, snap2)
        let snap3 = PlaybackWorkSnapshot(workID: 1, title: "T")
        XCTAssertNil(snap3.circle)
        XCTAssertNil(snap3.artworkURL)
    }

    /// destination loading/error 首帧 navigationBarBackButtonHidden（源码守护）。
    func testDestinationLoadingErrorHidesSystemBackButton() throws {
        let source = try sourceFile(relativeToNeiroApp: "Sources/Features/Library/ContinueListeningRow.swift")
        let withoutComments = withoutComments(source)
        XCTAssertTrue(withoutComments.contains("navigationBarBackButtonHidden(true)"),
                      "loading/error 首帧应隐藏系统返回按钮")
        XCTAssertTrue(withoutComments.contains("struct PlaybackWorkSnapshot"),
                      "应有 PlaybackWorkSnapshot 值类型")
        XCTAssertTrue(withoutComments.contains("snapshot: PlaybackWorkSnapshot?"),
                      "destination 应接受可选 snapshot 参数")
    }

    // MARK: - 返回恢复

    /// ListeningStatisticsView 不应有普通 push 触发的 onDisappear cancel（源码守护）。
    func testStatisticsViewNoOnDisappearCancel() throws {
        let source = try sourceFile(relativeToNeiroApp: "Sources/Features/Library/Statistics/ListeningStatisticsView.swift")
        let withoutComments = withoutComments(source)
        // 不应有 .onDisappear { loader.cancel() }
        XCTAssertFalse(withoutComments.contains(".onDisappear"),
                       "不应有普通 push 触发的 onDisappear cancel")
        // 应有 onAppear 恢复 selectedDay
        XCTAssertTrue(withoutComments.contains(".onAppear"),
                      "应有 onAppear 恢复 selectedDay")
    }

    // MARK: - 热力图局部 calendar 不改全局

    /// AnnualListeningHeatmap 局部 firstWeekday=2 不改注入 calendar（源码守护）。
    func testHeatmapLocalCalendarDoesNotMutateGlobal() throws {
        let source = try sourceFile(relativeToNeiroApp: "Sources/Features/Library/Statistics/AnnualListeningHeatmap.swift")
        let withoutComments = withoutComments(source)
        XCTAssertTrue(withoutComments.contains("heatmapCalendar"),
                      "应有局部 heatmapCalendar 计算属性")
        XCTAssertTrue(withoutComments.contains("c.firstWeekday = 2"),
                      "局部 calendar 应强制 firstWeekday=2")
    }

    // MARK: - 摘要快照 Equatable 语义

    /// ListeningSummarySnapshot Equatable：相同字段相等，任一字段不同则不等。
    func testListeningSummarySnapshotEquatable() {
        let url = URL(string: "https://example.com/cover.jpg")
        let a = ListeningSummarySnapshot(durationSeconds: 100, workCount: 2, trackCount: 10,
                                          activeDayCount: 1, coverURL: url,
                                          featuredWorkID: 42, featuredTitle: "A", featuredCircle: "X")
        let b = ListeningSummarySnapshot(durationSeconds: 100, workCount: 2, trackCount: 10,
                                          activeDayCount: 1, coverURL: url,
                                          featuredWorkID: 42, featuredTitle: "A", featuredCircle: "X")
        XCTAssertEqual(a, b)
        XCTAssertNotEqual(a, ListeningSummarySnapshot(durationSeconds: 200, workCount: 2, trackCount: 10,
                                                       activeDayCount: 1, coverURL: url,
                                                       featuredWorkID: 42, featuredTitle: "A", featuredCircle: "X"))
        XCTAssertNotEqual(a, ListeningSummarySnapshot(durationSeconds: 100, workCount: 3, trackCount: 10,
                                                       activeDayCount: 1, coverURL: url,
                                                       featuredWorkID: 42, featuredTitle: "A", featuredCircle: "X"))
        XCTAssertNotEqual(a, ListeningSummarySnapshot(durationSeconds: 100, workCount: 2, trackCount: 11,
                                                       activeDayCount: 1, coverURL: url,
                                                       featuredWorkID: 42, featuredTitle: "A", featuredCircle: "X"))
        XCTAssertNotEqual(a, ListeningSummarySnapshot(durationSeconds: 100, workCount: 2, trackCount: 10,
                                                       activeDayCount: 2, coverURL: url,
                                                       featuredWorkID: 42, featuredTitle: "A", featuredCircle: "X"))
        XCTAssertNotEqual(a, ListeningSummarySnapshot(durationSeconds: 100, workCount: 2, trackCount: 10,
                                                       activeDayCount: 1, coverURL: nil,
                                                       featuredWorkID: 42, featuredTitle: "A", featuredCircle: "X"))
        XCTAssertNotEqual(a, ListeningSummarySnapshot(durationSeconds: 100, workCount: 2, trackCount: 10,
                                                       activeDayCount: 1, coverURL: url,
                                                       featuredWorkID: 99, featuredTitle: "A", featuredCircle: "X"))
        XCTAssertNotEqual(a, ListeningSummarySnapshot(durationSeconds: 100, workCount: 2, trackCount: 10,
                                                       activeDayCount: 1, coverURL: url,
                                                       featuredWorkID: 42, featuredTitle: "B", featuredCircle: "X"))
        XCTAssertNotEqual(a, ListeningSummarySnapshot(durationSeconds: 100, workCount: 2, trackCount: 10,
                                                       activeDayCount: 1, coverURL: url,
                                                       featuredWorkID: 42, featuredTitle: "A", featuredCircle: "Y"))
        XCTAssertNotEqual(a, ListeningSummarySnapshot(durationSeconds: 100, workCount: 2, trackCount: 10,
                                                       activeDayCount: 1, coverURL: url,
                                                       featuredWorkID: nil, featuredTitle: "A", featuredCircle: "X"))
    }

    // MARK: - DeleteHitDecision 纯决策函数

    /// 打开态 → enabled（命中+触发删除）；正常态 → disabled（不命中+不触发）。
    func testDeleteHitDecisionPureFunction() {
        let enabled = DeleteHitDecision.resolve(isSwipeOpen: true)
        let disabled = DeleteHitDecision.resolve(isSwipeOpen: false)
        XCTAssertEqual(enabled, .enabled)
        XCTAssertEqual(disabled, .disabled)
        XCTAssertTrue(enabled.allowsHitTesting)
        XCTAssertTrue(enabled.shouldFireDelete)
        XCTAssertEqual(enabled.opacityValue, 1)
        XCTAssertFalse(disabled.allowsHitTesting)
        XCTAssertFalse(disabled.shouldFireDelete)
        XCTAssertEqual(disabled.opacityValue, 0)
    }

    // MARK: - 左滑命中

    /// 删除区打开时可命中，关闭时不拦截。
    func testDeleteHitDecisionOpenHitsClosedPassthrough() {
        let open = DeleteHitDecision.resolve(isSwipeOpen: true)
        let closed = DeleteHitDecision.resolve(isSwipeOpen: false)
        XCTAssertTrue(open.allowsHitTesting, "打开态按钮命中")
        XCTAssertTrue(open.shouldFireDelete, "打开态触发删除")
        XCTAssertFalse(closed.allowsHitTesting, "关闭态不拦截命中（穿透前景）")
        XCTAssertFalse(closed.shouldFireDelete, "关闭态不触发删除")
    }

    // MARK: - 统计投影时长门槛

    /// currentWindowRecords 排除 <120 session（active 也不豁免），与核心 ListeningStatistics 口径一致。
    func testLoaderCurrentWindowRecordsAppliesThreshold() {
        let cal = Self.utcCalendar
        let ref = Self.utcDate(2026, 6, 15, 12, 0)
        let end = Self.utcDate(2026, 6, 15, 13, 0)
        let closed119 = Self.makeRecord(sessionID: "c119", workID: 1, statisticalDay: "2026-06-15",
                                        startedAt: Self.utcDate(2026, 6, 15, 10, 0), endedAt: end,
                                        listenSeconds: 119)
        let closed120 = Self.makeRecord(sessionID: "c120", workID: 2, statisticalDay: "2026-06-15",
                                        startedAt: Self.utcDate(2026, 6, 15, 11, 0), endedAt: end,
                                        listenSeconds: 120)
        let active5 = Self.makeRecord(sessionID: "act", workID: 3, statisticalDay: "2026-06-15",
                                      startedAt: Self.utcDate(2026, 6, 15, 11, 30), endedAt: nil,
                                      listenSeconds: 5)
        let filtered = ListeningStatisticsLoader.currentWindowRecords(
            [closed119, closed120, active5], granularity: .day, calendar: cal, referenceDate: ref)
        let ids = Set(filtered.map(\.sessionID))
        XCTAssertFalse(ids.contains("c119"), "119 秒排除")
        XCTAssertTrue(ids.contains("c120"), "120 整秒纳入")
        XCTAssertFalse(ids.contains("act"), "active 5 秒也排除（不豁免）")
        XCTAssertEqual(filtered.count, 1)
    }

    /// selectDay 的 dayRecords 排除 <120 session（active 也不豁免），时间轴口径与热力图/汇总一致。
    @MainActor
    func testLoaderSelectDayAppliesThreshold() {
        let loader = ListeningStatisticsLoader()
        let day = "2026-06-15"
        let end = Self.utcDate(2026, 6, 15, 13, 0)
        let records = [
            Self.makeRecord(sessionID: "c119", workID: 1, statisticalDay: day,
                            startedAt: Self.utcDate(2026, 6, 15, 10, 0), endedAt: end, listenSeconds: 119),
            Self.makeRecord(sessionID: "c200", workID: 2, statisticalDay: day,
                            startedAt: Self.utcDate(2026, 6, 15, 11, 0), endedAt: end, listenSeconds: 200),
            Self.makeRecord(sessionID: "act", workID: 3, statisticalDay: day,
                            startedAt: Self.utcDate(2026, 6, 15, 12, 0), endedAt: nil, listenSeconds: 5),
        ]
        loader.loadFixture(year: 2026, records: records)
        loader.selectDay(day)
        let ids = Set(loader.dayRecords.map(\.sessionID))
        XCTAssertFalse(ids.contains("c119"), "时间轴排除 119 秒 session")
        XCTAssertTrue(ids.contains("c200"), "200 秒纳入")
        XCTAssertFalse(ids.contains("act"), "active 5 秒时间轴也不显示（不足 120，不豁免）")
        XCTAssertEqual(loader.dayRecords.count, 1)
    }

    // MARK: - 活动会话轮询

    /// 全条件满足 → 触发轮询刷新（可见 + scene active + 当前年 + 非在飞 + 生产路径）。
    func testShouldPollActiveRefreshAllConditionsMet() {
        XCTAssertTrue(ListeningStatisticsView.shouldPollActiveRefresh(
            isProduction: true, isViewVisible: true, isSceneActive: true,
            requestedYear: 2026, currentYear: 2026, isReloadInFlight: false))
    }

    /// 任一条件不满足 → 不触发（离页/后台/历史年/在飞/fixture 路径分别阻断）。
    func testShouldPollActiveRefreshBlockedConditions() {
        // 离页
        XCTAssertFalse(ListeningStatisticsView.shouldPollActiveRefresh(
            isProduction: true, isViewVisible: false, isSceneActive: true,
            requestedYear: 2026, currentYear: 2026, isReloadInFlight: false), "离页不轮询")
        // 后台
        XCTAssertFalse(ListeningStatisticsView.shouldPollActiveRefresh(
            isProduction: true, isViewVisible: true, isSceneActive: false,
            requestedYear: 2026, currentYear: 2026, isReloadInFlight: false), "后台不轮询")
        // 历史年
        XCTAssertFalse(ListeningStatisticsView.shouldPollActiveRefresh(
            isProduction: true, isViewVisible: true, isSceneActive: true,
            requestedYear: 2025, currentYear: 2026, isReloadInFlight: false), "历史年不轮询")
        // requestedYear nil
        XCTAssertFalse(ListeningStatisticsView.shouldPollActiveRefresh(
            isProduction: true, isViewVisible: true, isSceneActive: true,
            requestedYear: nil, currentYear: 2026, isReloadInFlight: false), "无请求年不轮询")
        // 上一轮在飞
        XCTAssertFalse(ListeningStatisticsView.shouldPollActiveRefresh(
            isProduction: true, isViewVisible: true, isSceneActive: true,
            requestedYear: 2026, currentYear: 2026, isReloadInFlight: true), "在飞跳过防重入")
        // fixture/测试路径
        XCTAssertFalse(ListeningStatisticsView.shouldPollActiveRefresh(
            isProduction: false, isViewVisible: true, isSceneActive: true,
            requestedYear: 2026, currentYear: 2026, isReloadInFlight: false), "fixture 路径不轮询")
    }

    // MARK: - 详情标题决策与透明头部复用

    /// headerTitle 纯函数——snapshot 有非空 title 用 title，否则 "作品详情"。
    func testDestinationHeaderTitlePureFunction() {
        let snap1 = PlaybackWorkSnapshot(workID: 1, title: "作品A")
        XCTAssertEqual(PlaybackHistoryWorkDestination.headerTitle(snapshot: snap1), "作品A")
        let snap2 = PlaybackWorkSnapshot(workID: 1, title: "")
        XCTAssertEqual(PlaybackHistoryWorkDestination.headerTitle(snapshot: snap2), "作品详情")
        XCTAssertEqual(PlaybackHistoryWorkDestination.headerTitle(snapshot: nil), "作品详情")
    }

    /// 加载与失败状态共用透明页头。
    func testDestinationUsesTransparentHeaderNotHandRolledOverlay() throws {
        let source = try sourceFile(relativeToNeiroApp: "Sources/Features/Library/ContinueListeningRow.swift")
        let withoutComments = withoutComments(source)
        // 应复用 transparentHeader(.secondary, ...)
        XCTAssertTrue(withoutComments.contains(".transparentHeader(.secondary"),
                      "loading/error 应复用 transparentHeader(.secondary)")
        // 不应手工 overlay(alignment: .topLeading) 悬挂返回按钮
        XCTAssertFalse(withoutComments.contains("overlay(alignment: .topLeading)"),
                       "不应手工 overlay topLeading 悬挂返回按钮")
        // 不应硬编码 padding(.top, 4) 悬在状态栏下
        XCTAssertFalse(withoutComments.contains(".padding(.top, 4)"),
                       "不应硬编码 padding(.top, 4) 悬在状态栏下")
        XCTAssertTrue(withoutComments.contains("static func headerTitle(snapshot:"),
                      "应有 headerTitle 纯函数")
    }

    // MARK: - 页头内容间距

    /// loading/error 顶部保留 slotHeight 空间，避免 transparentHeader 覆盖内容。
    func testDestinationHeaderSlotSpacer() throws {
        let source = try sourceFile(relativeToNeiroApp: "Sources/Features/Library/ContinueListeningRow.swift")
        let withoutComments = withoutComments(source)
        XCTAssertTrue(withoutComments.contains("TransparentHeaderStyle.secondary.slotHeight"),
                      "loading/error 顶部应有 slotHeight spacer 让 transparentHeader overlay 不覆盖内容")
    }

    // MARK: - 动态日期推进

    /// shouldAdvanceReferenceDate：同日不推进，跨日或跨年推进。
    func testShouldAdvanceReferenceDatePureFunction() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        // 同日 → false
        let d1 = Self.utcDate(2026, 6, 15, 10, 0)
        let d1b = Self.utcDate(2026, 6, 15, 23, 59)
        XCTAssertFalse(ListeningStatisticsView.shouldAdvanceReferenceDate(old: d1, new: d1b, calendar: cal),
                       "同日不应 advance")
        // 跨日 → true
        let d2 = Self.utcDate(2026, 6, 16, 0, 1)
        XCTAssertTrue(ListeningStatisticsView.shouldAdvanceReferenceDate(old: d1, new: d2, calendar: cal),
                      "跨日应 advance")
        // 跨年 → true
        let d3 = Self.utcDate(2027, 1, 1, 0, 1)
        XCTAssertTrue(ListeningStatisticsView.shouldAdvanceReferenceDate(old: d1, new: d3, calendar: cal),
                      "跨年应 advance")
    }

    /// 保留 liveReferenceDate 与 scenePhase 监听的源码契约。
    func testStatisticsViewLiveReferenceDateAndScenePhase() throws {
        let source = try sourceFile(relativeToNeiroApp: "Sources/Features/Library/Statistics/ListeningStatisticsView.swift")
        let withoutComments = withoutComments(source)
        XCTAssertTrue(withoutComments.contains("liveReferenceDate"),
                      "应有 liveReferenceDate @State")
        XCTAssertTrue(withoutComments.contains("scenePhase"),
                      "应监听 scenePhase")
        XCTAssertFalse(withoutComments.contains("Timer.scheduledTimer") && withoutComments.contains("Timer.publish"),
                       "禁止使用 Timer")
    }

    // MARK: - 跨日与跨年选择

    /// 纯决策复用 shouldAdvanceReferenceDate：同日 → noop。
    func testAdvanceDecisionSameDayIsNoop() {
        let cal = Self.utcCalendar
        let old = Self.utcDate(2026, 6, 15, 10, 0)
        let now = Self.utcDate(2026, 6, 15, 23, 59)
        let d = ReferenceDateAdvanceDecision.resolve(
            old: old, new: now, requestedYear: 2026, selectedDay: old, calendar: cal)
        XCTAssertEqual(d.action, .noop, "同日应 noop")
    }

    /// 同年跨日 + 跟随 today（selectedDay == oldDate 同日）→ advanceToday(newDate)。
    func testAdvanceDecisionSameYearFollowingToday() {
        let cal = Self.utcCalendar
        let old = Self.utcDate(2026, 6, 15, 10, 0)
        let now = Self.utcDate(2026, 6, 16, 0, 1)
        // requestedYear == oldYear(2026) 查看当前年；selectedDay == oldDate 同日（跟随 today）
        let d = ReferenceDateAdvanceDecision.resolve(
            old: old, new: now, requestedYear: 2026, selectedDay: old, calendar: cal)
        // 同年跨日，不切年；跟随 today → advanceToday(now)
        XCTAssertEqual(d.action, .advanceToday(now))
    }

    /// 跨年 + 用户查看当时当前年 → switchYear(newYear)；selectedDay 跟随 today 时仍切年（loaded 选新 today）。
    func testAdvanceDecisionCrossYearViewingCurrentYearSwitches() {
        let cal = Self.utcCalendar
        let old = Self.utcDate(2026, 12, 31, 23, 59)
        let now = Self.utcDate(2027, 1, 1, 0, 1)
        // requestedYear == 2026 == oldYear，跨年 → 切到 2027
        let d = ReferenceDateAdvanceDecision.resolve(
            old: old, new: now, requestedYear: 2026, selectedDay: old, calendar: cal)
        XCTAssertEqual(d.action, .switchYear(2027), "跨年查看当前年应切到新年 2027")
    }

    /// 浏览历史年（requestedYear != oldYear）跨年 → 保持 requestedYear（refreshKeepingSelection）。
    func testAdvanceDecisionBrowsingHistoricalYearKeepsRequestedYear() {
        let cal = Self.utcCalendar
        let old = Self.utcDate(2026, 12, 31, 23, 59)
        let now = Self.utcDate(2027, 1, 1, 0, 1)
        // requestedYear == 2025 != oldYear(2026)，用户在浏览历史年 2025
        let d = ReferenceDateAdvanceDecision.resolve(
            old: old, new: now, requestedYear: 2025, selectedDay: nil, calendar: cal)
        XCTAssertEqual(d.action, .refreshKeepingSelection, "浏览历史年应保持 requestedYear")
    }

    /// 同年跨日但手选非 today（selectedDay != oldDate 同日）→ refreshKeepingSelection 保持选择。
    func testAdvanceDecisionManualDayKeepsSelection() {
        let cal = Self.utcCalendar
        let old = Self.utcDate(2026, 6, 15, 10, 0)
        let now = Self.utcDate(2026, 6, 16, 0, 1)
        // requestedYear == 2026（查看当前年）；selectedDay == 2026-06-10（手选历史日，非 today）
        let manualDay = Self.utcDate(2026, 6, 10, 12, 0)
        let d = ReferenceDateAdvanceDecision.resolve(
            old: old, new: now, requestedYear: 2026, selectedDay: manualDay, calendar: cal)
        XCTAssertEqual(d.action, .refreshKeepingSelection, "手选非 today 应保持选择")
    }

    /// selectedDay == nil（未选日）跨日 → refreshKeepingSelection（无跟随 today 可推进）。
    func testAdvanceDecisionNoSelectedDayCrossDayRefreshes() {
        let cal = Self.utcCalendar
        let old = Self.utcDate(2026, 6, 15, 10, 0)
        let now = Self.utcDate(2026, 6, 16, 0, 1)
        let d = ReferenceDateAdvanceDecision.resolve(
            old: old, new: now, requestedYear: 2026, selectedDay: nil, calendar: cal)
        XCTAssertEqual(d.action, .refreshKeepingSelection, "未选日跨日应 refresh 保持")
    }

    /// 跨年浏览历史年时，即使 selectedDay 恰好跟随旧日期，也保持历史年份。
    func testAdvanceDecisionCrossYearHistoricalYearWithTodaySelectionKeepsYear() {
        let cal = Self.utcCalendar
        let old = Self.utcDate(2026, 12, 31, 23, 59)
        let now = Self.utcDate(2027, 1, 1, 0, 1)
        // 用户浏览 2025 年，但 selectedDay 恰好 == oldDate（跟随了 2026 的 today，罕见）
        let d = ReferenceDateAdvanceDecision.resolve(
            old: old, new: now, requestedYear: 2025, selectedDay: old, calendar: cal)
        // requestedYear(2025) != oldYear(2026) → 历史年优先保持，不 advanceToday
        XCTAssertEqual(d.action, .refreshKeepingSelection, "历史年浏览优先保持，不因 selectedDay 碰巧同日而 advanceToday")
    }

    /// 无 requestedYear 上下文时仅刷新，不推进跟随日期。
    func testAdvanceDecisionRequestedYearNilFollowingTodayRefreshes() {
        let cal = Self.utcCalendar
        let old = Self.utcDate(2026, 6, 15, 10, 0)
        let now = Self.utcDate(2026, 6, 16, 0, 1)
        // requestedYear == nil（初始未加载），selectedDay == oldDate（跟随 today）
        let d = ReferenceDateAdvanceDecision.resolve(
            old: old, new: now, requestedYear: nil, selectedDay: old, calendar: cal)
        // nil != oldYear → refreshKeepingSelection（无年上下文，不 advanceToday）
        XCTAssertEqual(d.action, .refreshKeepingSelection, "requestedYear nil 应 refreshKeepingSelection 不 advanceToday")
    }

    // MARK: - mergedYears

    /// mergedYears：新年份并入并降序去重。
    func testMergedYearsInsertsAndDedupsDescending() {
        XCTAssertEqual(ListeningStatisticsView.mergedYears(existing: [], newYear: 2027), [2027])
        XCTAssertEqual(ListeningStatisticsView.mergedYears(existing: [2026, 2025], newYear: 2026), [2026, 2025])
        XCTAssertEqual(ListeningStatisticsView.mergedYears(existing: [2026, 2025], newYear: 2027), [2027, 2026, 2025])
        XCTAssertEqual(ListeningStatisticsView.mergedYears(existing: [2023, 2025, 2024], newYear: 2025), [2025, 2024, 2023])
    }

    // MARK: - 摘要快照 coverURL 三态

    /// ListeningSummarySnapshot coverURL：nil/有效 URL/无效 URL 字符串三态稳定。
    func testListeningSummarySnapshotCoverURLHandling() {
        let noCover = ListeningSummarySnapshot(durationSeconds: 0, workCount: 0, trackCount: 0, activeDayCount: 0)
        XCTAssertNil(noCover.coverURL)
        let url = URL(string: "https://cdn.example.com/240x240/123.jpg")
        let withCover = ListeningSummarySnapshot(
            durationSeconds: 60, workCount: 1, trackCount: 1, activeDayCount: 1, coverURL: url)
        XCTAssertEqual(withCover.coverURL, url)
        let invalidURL = URL(string: "not a url", encodingInvalidCharacters: false)
        XCTAssertNil(invalidURL)
        let snapInvalid = ListeningSummarySnapshot(
            durationSeconds: 60, workCount: 1, trackCount: 1, activeDayCount: 1, coverURL: invalidURL)
        XCTAssertNil(snapInvalid.coverURL)
    }

    private static var utcCalendar: Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        return cal
    }

    // MARK: - 删除请求状态与选中日恢复

    /// DeleteRequestState.fromOutcome：applied/noop/blocked/failed/nil 五种映射。
    func testDeleteRequestStateFromOutcome() {
        let sessionIDs = ["s1", "s2"]
        XCTAssertEqual(
            DeleteRequestState.fromOutcome(sessionIDs: sessionIDs,
                outcome: SessionDeletionOutcome(status: .applied, diagnostics: nil)),
            .applied(sessionIDs: sessionIDs))
        XCTAssertEqual(
            DeleteRequestState.fromOutcome(sessionIDs: sessionIDs,
                outcome: SessionDeletionOutcome(status: .noop, diagnostics: nil)),
            .noop(sessionIDs: sessionIDs))
        XCTAssertEqual(
            DeleteRequestState.fromOutcome(sessionIDs: sessionIDs,
                outcome: SessionDeletionOutcome(status: .blocked, diagnostics: "active")),
            .blocked(message: "所选记录中有当前播放会话，本次未删除任何记录。请结束当前播放后重试"))
        XCTAssertEqual(
            DeleteRequestState.fromOutcome(sessionIDs: sessionIDs,
                outcome: SessionDeletionOutcome(status: .failed, diagnostics: "db error")),
            .failed(message: "db error"))
        XCTAssertEqual(
            DeleteRequestState.fromOutcome(sessionIDs: sessionIDs,
                outcome: SessionDeletionOutcome(status: .failed, diagnostics: nil)),
            .failed(message: "删除失败，请重试"))
        XCTAssertEqual(
            DeleteRequestState.fromOutcome(sessionIDs: sessionIDs, outcome: nil),
            .failed(message: "删除不可用，请稍后重试"))
    }

    /// DeleteRequestState：shouldReload（applied/noop 刷新）/errorMessage（blocked/failed）/isRetryableError。
    func testDeleteRequestStateShouldReloadAndError() {
        XCTAssertTrue(DeleteRequestState.applied(sessionIDs: ["s1"]).shouldReload)
        XCTAssertTrue(DeleteRequestState.noop(sessionIDs: ["s1"]).shouldReload)
        XCTAssertFalse(DeleteRequestState.idle.shouldReload)
        XCTAssertFalse(DeleteRequestState.deleting(sessionIDs: ["s1"]).shouldReload)
        XCTAssertFalse(DeleteRequestState.blocked(message: "x").shouldReload)
        XCTAssertFalse(DeleteRequestState.failed(message: "x").shouldReload)

        XCTAssertEqual(DeleteRequestState.blocked(message: "播放中").errorMessage, "播放中")
        XCTAssertEqual(DeleteRequestState.failed(message: "错误").errorMessage, "错误")
        XCTAssertNil(DeleteRequestState.idle.errorMessage)
        XCTAssertNil(DeleteRequestState.applied(sessionIDs: ["s1"]).errorMessage)
        XCTAssertNil(DeleteRequestState.noop(sessionIDs: ["s1"]).errorMessage)
        XCTAssertNil(DeleteRequestState.deleting(sessionIDs: ["s1"]).errorMessage)
        XCTAssertNil(DeleteRequestState.pendingConfirm(sessionIDs: ["s1"]).errorMessage)

        XCTAssertTrue(DeleteRequestState.blocked(message: "x").isRetryableError)
        XCTAssertTrue(DeleteRequestState.failed(message: "x").isRetryableError)
        XCTAssertFalse(DeleteRequestState.applied(sessionIDs: ["s1"]).isRetryableError)
        XCTAssertFalse(DeleteRequestState.idle.isRetryableError)
    }

    // MARK: - 删除确认生命周期

    /// beginConfirmation：非空 ID→pendingConfirm+展示确认框；nil/空→failed+不展示。
    func testDeleteRequestStateBeginConfirmation() {
        let valid = DeleteRequestState.beginConfirmation(forSessionIDs: ["s1"])
        XCTAssertEqual(valid.state, .pendingConfirm(sessionIDs: ["s1"]))
        XCTAssertTrue(valid.shouldShowDialog)

        let empty = DeleteRequestState.beginConfirmation(forSessionIDs: [""])
        if case .failed(let m) = empty.state {
            XCTAssertEqual(m, "所选记录标识无效或重复，无法删除")
        } else { XCTFail("空 ID 应为 failed") }
        XCTAssertFalse(empty.shouldShowDialog)

        let nilID = DeleteRequestState.beginConfirmation(forSessionIDs: nil)
        if case .failed(let m) = nilID.state {
            XCTAssertEqual(m, "所选记录标识无效或重复，无法删除")
        } else { XCTFail("nil ID 应为 failed") }
        XCTAssertFalse(nilID.shouldShowDialog)
    }

    /// confirmMatch：pendingConfirm 且 sessionID 匹配→true；不匹配/非 pendingConfirm→false。
    func testDeleteRequestStateConfirmMatch() {
        XCTAssertTrue(DeleteRequestState.confirmMatch(state: .pendingConfirm(sessionIDs: ["s1"]), sessionIDs: ["s1"]))
        // mismatchedID：sessionID 不匹配→false（防 presenting session 与状态机脱节）
        XCTAssertFalse(DeleteRequestState.confirmMatch(state: .pendingConfirm(sessionIDs: ["s1"]), sessionIDs: ["s2"]))
        // 非 pendingConfirm（idle/deleting/blocked/failed）→false
        XCTAssertFalse(DeleteRequestState.confirmMatch(state: .idle, sessionIDs: ["s1"]))
        XCTAssertFalse(DeleteRequestState.confirmMatch(state: .deleting(sessionIDs: ["s1"]), sessionIDs: ["s1"]))
        XCTAssertFalse(DeleteRequestState.confirmMatch(state: .blocked(message: "x"), sessionIDs: ["s1"]))
        XCTAssertFalse(DeleteRequestState.confirmMatch(state: .failed(message: "x"), sessionIDs: ["s1"]))
    }

    func testBatchDeleteConfirmationFreezesExactSelection() {
        let request = DeleteRequestState.beginConfirmation(forSessionIDs: ["b", "a"])
        XCTAssertTrue(request.shouldShowDialog)
        XCTAssertEqual(request.state, .pendingConfirm(sessionIDs: ["a", "b"]))
        XCTAssertTrue(DeleteRequestState.confirmMatch(state: request.state, sessionIDs: ["b", "a"]))
        XCTAssertFalse(DeleteRequestState.confirmMatch(state: request.state, sessionIDs: ["a"]))
        XCTAssertFalse(DeleteRequestState.confirmMatch(state: request.state, sessionIDs: ["a", "b", "c"]))
        XCTAssertFalse(DeleteRequestState.confirmMatch(state: request.state, sessionIDs: ["a", "a", "b"]))
        let deleting = DeleteRequestState.deleting(sessionIDs: ["a", "b"])
        XCTAssertFalse(DeleteRequestState.shouldCancelOnDismiss(state: deleting, isPresented: false))
    }

    func testBatchDeleteConfirmationRejectsInvalidIdentityWithoutPartialRequest() {
        for ids in [[], ["a", ""], ["a", " \n"], ["a", "a"]] as [[String]] {
            let request = DeleteRequestState.beginConfirmation(forSessionIDs: ids)
            XCTAssertFalse(request.shouldShowDialog)
            XCTAssertEqual(request.state, .failed(message: "所选记录标识无效或重复，无法删除"))
        }
    }

    /// shouldCancelOnDismiss：dialog 关闭且仍 pendingConfirm→true（interactive dismiss 应取消）；
    /// “删除”已设 .deleting→false（不误清）；其他状态→false。
    func testDeleteRequestStateShouldCancelOnDismiss() {
        // interactive dismiss：pendingConfirm + isPresented=false → true
        XCTAssertTrue(DeleteRequestState.shouldCancelOnDismiss(state: .pendingConfirm(sessionIDs: ["s1"]), isPresented: false))
        // dialog 仍展示 → false
        XCTAssertFalse(DeleteRequestState.shouldCancelOnDismiss(state: .pendingConfirm(sessionIDs: ["s1"]), isPresented: true))
        // “删除”按钮已同步设 .deleting → false（不误清）
        XCTAssertFalse(DeleteRequestState.shouldCancelOnDismiss(state: .deleting(sessionIDs: ["s1"]), isPresented: false))
        // idle/blocked/failed + 关闭 → false
        XCTAssertFalse(DeleteRequestState.shouldCancelOnDismiss(state: .idle, isPresented: false))
        XCTAssertFalse(DeleteRequestState.shouldCancelOnDismiss(state: .blocked(message: "x"), isPresented: false))
        XCTAssertFalse(DeleteRequestState.shouldCancelOnDismiss(state: .failed(message: "x"), isPresented: false))
    }

    /// statisticalDayYearMatches 纯函数：前 4 字符年份匹配判定。
    func testLoaderStatisticalDayYearMatches() {
        XCTAssertTrue(ListeningStatisticsLoader.statisticalDayYearMatches("2026-06-15", 2026))
        XCTAssertFalse(ListeningStatisticsLoader.statisticalDayYearMatches("2026-06-15", 2025))
        XCTAssertFalse(ListeningStatisticsLoader.statisticalDayYearMatches("202", 2026))
        XCTAssertFalse(ListeningStatisticsLoader.statisticalDayYearMatches("", 2026))
        XCTAssertFalse(ListeningStatisticsLoader.statisticalDayYearMatches("abcd-06-15", 2026))
    }

    /// preservationDecision：仅保留年份匹配的选中日。
    func testLoaderPreservationDecisionPureFunction() {
        XCTAssertEqual(ListeningStatisticsLoader.preservationDecision(forSelectedDay: nil, requestedYear: 2026), .clear)
        XCTAssertEqual(ListeningStatisticsLoader.preservationDecision(forSelectedDay: "2026-06-15", requestedYear: 2026), .preserve)
        XCTAssertEqual(ListeningStatisticsLoader.preservationDecision(forSelectedDay: "2026-06-15", requestedYear: 2025), .clear)
        XCTAssertEqual(ListeningStatisticsLoader.preservationDecision(forSelectedDay: "2025-12-31", requestedYear: 2026), .clear)
        XCTAssertEqual(ListeningStatisticsLoader.preservationDecision(forSelectedDay: "", requestedYear: 2026), .clear)
        XCTAssertEqual(ListeningStatisticsLoader.preservationDecision(forSelectedDay: "abcd-06-15", requestedYear: 2026), .clear)
    }

    /// restoreSelectedDay：年份匹配则按 selectedDay 恢复 dayRecords（startedAt DESC）。
    @MainActor
    func testLoaderRestoreSelectedDayPreservesDayRecords() {
        let loader = ListeningStatisticsLoader()
        let day = "2026-06-15"
        let records = [
            Self.makeRecord(sessionID: "s1", workID: 100, statisticalDay: day, startedAt: Self.utcDate(2026, 6, 15, 10, 0)),
            Self.makeRecord(sessionID: "s2", workID: 101, statisticalDay: day, startedAt: Self.utcDate(2026, 6, 15, 14, 0)),
            Self.makeRecord(sessionID: "s3", workID: 102, statisticalDay: "2026-06-16", startedAt: Self.utcDate(2026, 6, 16, 9, 0)),
        ]
        loader.loadFixture(year: 2026, records: records)
        loader.selectDay(day)
        XCTAssertEqual(loader.dayRecords.count, 2)
        // restoreSelectedDay 年份匹配 → 恢复 dayRecords（与 selectDay 等价，幂等）
        loader.restoreSelectedDay(forYear: 2026)
        XCTAssertEqual(loader.selectedDay, day)
        XCTAssertEqual(loader.dayRecords.count, 2)
        XCTAssertEqual(loader.dayRecords.map(\.sessionID), ["s2", "s1"])
    }

    /// restoreSelectedDay：年份不匹配则清空 selectedDay/dayRecords（切换年份）。
    @MainActor
    func testLoaderRestoreSelectedDayClearsOnYearMismatch() {
        let loader = ListeningStatisticsLoader()
        let day = "2026-06-15"
        let records = [
            Self.makeRecord(sessionID: "s1", workID: 100, statisticalDay: day, startedAt: Self.utcDate(2026, 6, 15, 10, 0)),
        ]
        loader.loadFixture(year: 2026, records: records)
        loader.selectDay(day)
        XCTAssertEqual(loader.dayRecords.count, 1)
        // restoreSelectedDay 年份不匹配 → 清空
        loader.restoreSelectedDay(forYear: 2025)
        XCTAssertNil(loader.selectedDay)
        XCTAssertTrue(loader.dayRecords.isEmpty)
    }

    /// fetchYear 保留 selectedDay：push→return→.task 重跑场景，loaded 后恢复 dayRecords（不丢选择）。
    @MainActor
    func testLoaderFetchYearPreservesSelectedDayAcrossReload() async {
        let loader = ListeningStatisticsLoader()
        let day = "2026-06-15"
        let records = [
            Self.makeRecord(sessionID: "s1", workID: 100, statisticalDay: day, startedAt: Self.utcDate(2026, 6, 15, 10, 0)),
            Self.makeRecord(sessionID: "s2", workID: 101, statisticalDay: day, startedAt: Self.utcDate(2026, 6, 15, 14, 0)),
        ]
        loader.loadFixture(year: 2026, records: records)
        loader.selectDay(day)
        XCTAssertEqual(loader.dayRecords.count, 2)
        XCTAssertEqual(loader.selectedDay, day)
        // 模拟 .task 重跑：fetchYear 同年（保留 selectedDay，loaded 后 restoreSelectedDay 恢复）
        let fetch: ListeningStatisticsLoader.YearFetch = { year, _, _ in
            year == 2026 ? .success(records) : .success([])
        }
        loader.fetchYear(2026, using: fetch)
        await loader.awaitFetchCompletion()
        XCTAssertEqual(loader.selectedDay, day)
        XCTAssertEqual(loader.dayRecords.count, 2)
        guard case .loaded(let result) = loader.state else {
            XCTFail("state 应为 loaded"); return
        }
        XCTAssertEqual(result.year, 2026)
    }

    /// 切年立即清 selectedDay/dayRecords，避免加载期间展示旧年记录。
    @MainActor
    func testLoaderFetchYearClearsOnYearSwitch() async {
        let loader = ListeningStatisticsLoader()
        let day2026 = "2026-06-15"
        let records2026 = [
            Self.makeRecord(sessionID: "s1", workID: 100, statisticalDay: day2026, startedAt: Self.utcDate(2026, 6, 15, 10, 0)),
        ]
        loader.loadFixture(year: 2026, records: records2026)
        loader.selectDay(day2026)
        XCTAssertEqual(loader.selectedDay, day2026)
        XCTAssertEqual(loader.dayRecords.count, 1)
        // 切到 2025 年：fetchYear 入口立即清 selectedDay/dayRecords（不短暂保留旧年记录）
        let fetch2025: ListeningStatisticsLoader.YearFetch = { _, _, _ in .success([]) }
        loader.fetchYear(2025, using: fetch2025)
        XCTAssertNil(loader.selectedDay)
        XCTAssertTrue(loader.dayRecords.isEmpty)
        await loader.awaitFetchCompletion()
        XCTAssertNil(loader.selectedDay)
        XCTAssertTrue(loader.dayRecords.isEmpty)
        guard case .empty(let y) = loader.state else {
            XCTFail("state 应为 empty(2025)"); return
        }
        XCTAssertEqual(y, 2025)
    }

    /// 同年重载在 loading 期间保留 selectedDay，完成后恢复。
    @MainActor
    func testLoaderFetchYearPreservesSelectedDayOnSameYearReload() async {
        let loader = ListeningStatisticsLoader()
        let day = "2026-06-15"
        let records = [
            Self.makeRecord(sessionID: "s1", workID: 100, statisticalDay: day, startedAt: Self.utcDate(2026, 6, 15, 10, 0)),
        ]
        loader.loadFixture(year: 2026, records: records)
        loader.selectDay(day)
        XCTAssertEqual(loader.selectedDay, day)
        // fetchYear 同年：入口 decision=preserve，selectedDay 保留（loading 期间不误清）
        let fetch: ListeningStatisticsLoader.YearFetch = { _, _, _ in .success(records) }
        loader.fetchYear(2026, using: fetch)
        XCTAssertEqual(loader.selectedDay, day)
        await loader.awaitFetchCompletion()
        XCTAssertEqual(loader.selectedDay, day)
        XCTAssertEqual(loader.dayRecords.count, 1)
    }

    /// 重复刷新保持同一日期选择与记录，避免重复通知破坏状态。
    @MainActor
    func testReloadCurrentYearPreservingDayIdempotent() async {
        let loader = ListeningStatisticsLoader()
        let day = "2026-06-15"
        let records = [
            Self.makeRecord(sessionID: "s1", workID: 100, statisticalDay: day, startedAt: Self.utcDate(2026, 6, 15, 10, 0)),
        ]
        loader.loadFixture(year: 2026, records: records)
        loader.selectDay(day)
        let fetch: ListeningStatisticsLoader.YearFetch = { _, _, _ in .success(records) }
        // 首次重载后再次模拟通知触发，验证重复调用不破坏结果。
        let genBefore = loader.generation
        loader.reloadCurrentYearPreservingDay(using: fetch)
        await loader.awaitFetchCompletion()
        XCTAssertEqual(loader.dayRecords.count, 1)
        XCTAssertEqual(loader.selectedDay, day)
        XCTAssertEqual(loader.generation, genBefore + 1)
        loader.reloadCurrentYearPreservingDay(using: fetch)
        await loader.awaitFetchCompletion()
        XCTAssertEqual(loader.dayRecords.count, 1)
        XCTAssertEqual(loader.selectedDay, day)
        XCTAssertEqual(loader.generation, genBefore + 2)
    }

    /// 普通夹具满足 120 秒统计门槛；测试过滤边界时须显式传入时长。
    private static func makeRecord(sessionID: String, workID: Int, statisticalDay: String,
                                   startedAt: Date, endedAt: Date? = nil,
                                   listenSeconds: Double = 120, trackCount: Int = 1,
                                   trackTitle: String = "T", workTitle: String = "W",
                                   circleName: String = "C", completed: Bool = false) -> ListeningSessionRecord {
        ListeningSessionRecord(from: ListeningSession(
            sessionID: sessionID, workID: workID, trackHash: "\(workID)/h",
            trackTitle: trackTitle, startedAt: startedAt, endedAt: endedAt,
            listenSeconds: listenSeconds, isClosed: true, revision: 1,
            createdAt: startedAt, updatedAt: startedAt, workTitle: workTitle,
            circleName: circleName, sourceID: "src", lastActiveAt: endedAt ?? startedAt,
            trackCount: trackCount, completed: completed, statisticalDay: statisticalDay))
    }

    // MARK: - 数据管理入口

    /// clearFailureMessage 纯函数：成功 nil；失败 diagnostics 或稳定文案。
    func testClearFailureMessagePureFunction() {
        XCTAssertNil(ListeningStatisticsView.clearFailureMessage(isFullySuccessful: true, diagnostics: nil))
        XCTAssertNil(ListeningStatisticsView.clearFailureMessage(isFullySuccessful: true, diagnostics: "some diag"))
        XCTAssertEqual(ListeningStatisticsView.clearFailureMessage(isFullySuccessful: false, diagnostics: "layer failed"),
                       "layer failed")
        XCTAssertEqual(ListeningStatisticsView.clearFailureMessage(isFullySuccessful: false, diagnostics: nil),
                       "清空失败，请重试")
    }

    /// 验证 LibraryView 不含隐私清空入口与对应说明副标题（源码契约）。
    func testLibraryViewNoClearEntryOrGraySubtitles() throws {
        let source = try sourceFile(relativeToNeiroApp: "Sources/Features/Library/LibraryView.swift")
        let withoutComments = withoutComments(source)
        // 不应含 privacyClearRow 展示/定义
        XCTAssertFalse(withoutComments.contains("privacyClearRow"),
                       "Library 不应再含 privacyClearRow")
        // 不应含清理状态/方法
        XCTAssertFalse(withoutComments.contains("showClearAllConfirm"),
                       "Library 不应再含 showClearAllConfirm")
        XCTAssertFalse(withoutComments.contains("clearAllLocalData"),
                       "Library 不应再含 clearAllLocalData")
        // statisticsRow 不应含灰字副标题
        XCTAssertFalse(withoutComments.contains("仅保存在本机"),
                       "statisticsRow 不应再含灰字仅保存在本机")
        XCTAssertFalse(withoutComments.contains("历史 · 会话 · 断点 · 不可恢复"),
                       "不应再含灰字历史·会话·断点")
        // 收听统计入口仍存在
        XCTAssertTrue(withoutComments.contains("statisticsRow"),
                      "statisticsRow 入口应保留")
    }

    /// StatisticsView 含顶部橡皮擦清空入口 + 确认 message（源码守护）。
    func testStatisticsViewHasDataManagementAndConfirmMessage() throws {
        let source = try sourceFile(relativeToNeiroApp: "Sources/Features/Library/Statistics/ListeningStatisticsView.swift")
        let withoutComments = withoutComments(source)
        XCTAssertTrue(withoutComments.contains("Image(systemName: \"eraser\")"),
                      "应有顶部橡皮擦清空入口")
        XCTAssertTrue(withoutComments.contains("清空本机数据"),
                      "应有清空本机数据无障碍标识")
        // 清空操作通过 AudioPlayerService.shared.privacyClearAll 执行。
        XCTAssertTrue(withoutComments.contains("privacyClearAll()"),
                      "应调用 AudioPlayerService.shared.privacyClearAll")
        // 二次确认 message 说明将删除本机历史/会话/断点
        XCTAssertTrue(withoutComments.contains("将删除本机历史、收听会话与断点，不可恢复"),
                      "确认 message 应说明将删除本机历史/会话/断点")
        XCTAssertTrue(withoutComments.contains("清空失败"),
                      "应有清空失败 alert")
        XCTAssertTrue(withoutComments.contains(".disabled(isClearing || isDeleting)"),
                      "清空或批量删除任一操作进行时，清空按钮均应 disabled")
    }

    private static func utcDate(_ y: Int, _ m: Int, _ d: Int, _ h: Int, _ mi: Int) -> Date {
        var c = DateComponents()
        c.year = y; c.month = m; c.day = d; c.hour = h; c.minute = mi
        return utcCalendar.date(from: c)!
    }
}
