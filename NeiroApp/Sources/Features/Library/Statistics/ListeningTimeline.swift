import SwiftUI

/// 缓存访问与格式化共用锁，避免跨时区或并发格式化复用错误配置。
private final class TimelineDateFormatterCache: @unchecked Sendable {
    private var cache: [String: DateFormatter] = [:]
    private let lock = NSLock()

    func string(_ date: Date, calendar: Calendar) -> String {
        let key = "\(calendar.identifier)-\(calendar.timeZone.identifier)-\(calendar.locale?.identifier ?? "")"
        lock.lock(); defer { lock.unlock() }
        let formatter: DateFormatter
        if let cached = cache[key] {
            formatter = cached
        } else {
            formatter = DateFormatter()
            formatter.calendar = calendar
            formatter.timeZone = calendar.timeZone
            formatter.locale = calendar.locale ?? .current
            formatter.dateFormat = "HH:mm"
            cache[key] = formatter
        }
        return formatter.string(from: date)
    }
}
private let timelineFormatterCache = TimelineDateFormatterCache()

/// 相邻同作品合并展示；整组与子项删除均携带原始会话的真实 ID。
struct ListeningTimeline: View {
    let sessions: [TimelineListeningSession]
    let calendar: Calendar
    let onTap: ((TimelineListeningSession) -> Void)?
    let onDelete: (([String]) -> Void)?
    @State private var swipeTarget: TimelineSwipeTarget?

    init(sessions: [TimelineListeningSession], calendar: Calendar = .current,
         onTap: ((TimelineListeningSession) -> Void)? = nil,
         onDelete: (([String]) -> Void)? = nil) {
        self.sessions = sessions
        self.calendar = calendar
        self.onTap = onTap
        self.onDelete = onDelete
    }

    var body: some View {
        LazyVStack(spacing: 8) {
            ForEach(Array(sessions.enumerated()), id: \.element.id) { index, session in
                ListeningTimelineRow(session: session, calendar: calendar,
                                     isLast: index == sessions.count - 1,
                                     swipeTarget: $swipeTarget, onTap: onTap, onDelete: onDelete)
            }
        }
        .onChange(of: sessions.map(\.id)) { _, newIDs in
            if let swipeTarget, !newIDs.contains(swipeTarget.groupID) { self.swipeTarget = nil }
        }
    }
}

private struct ListeningTimelineRow: View {
    let session: TimelineListeningSession
    let calendar: Calendar
    let isLast: Bool
    @Binding var swipeTarget: TimelineSwipeTarget?
    let onTap: ((TimelineListeningSession) -> Void)?
    let onDelete: (([String]) -> Void)?
    @Environment(\.asmrAPI) private var api
    @Environment(\.isEnabled) private var isEnabled
    @State private var isExpanded = false
    @State private var headerHeight: CGFloat = 72
    @State private var groupDragStartOffset: CGFloat?
    @State private var groupDragTranslation: CGFloat = 0

    private var isSwipeOpen: Bool { swipeTarget == .group(session.id) }
    private var canDelete: Bool { onDelete != nil && session.deletableSessionIDs != nil }

    private var cardOffset: CGFloat {
        let base = groupDragStartOffset ?? TimelineSwipeLayout.cardOffset(isOpen: isSwipeOpen)
        guard canDelete else { return base }
        return TimelineSwipeLayout.clampedOffset(
            origin: base,
            translation: groupDragTranslation,
            openOffset: TimelineSwipeLayout.cardOffset(isOpen: true)
        )
    }

    private var groupRevealProgress: Double {
        TimelineSwipeLayout.revealProgress(
            offset: cardOffset,
            openOffset: TimelineSwipeLayout.cardOffset(isOpen: true)
        )
    }

    var body: some View {
        let entries = session.entries
        ZStack(alignment: .trailing) {
            if canDelete {
                HStack(spacing: 0) {
                    HStack(spacing: 2) {
                        Circle().frame(width: 2, height: 2)
                        Circle().frame(width: 2, height: 2)
                    }
                    .foregroundStyle(NeiroTheme.textTertiary)
                    .frame(width: TimelineSwipeLayout.buttonGap, height: 48)
                    .opacity(groupRevealProgress)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                    deleteButton
                }
            }
            VStack(alignment: .leading, spacing: 0) {
                header
                if isExpanded {
                    expandedEntries(entries)
                }
            }
            .neiroCardSurface(cornerRadius: 12)
            .padding(.leading, TimelineSwipeLayout.axisInset)
            // 卡片决定整行高度，轨道只消费 overlay 的高度，不参与测量回写。
            .overlay(alignment: .leading) { mainAxis }
            // 锁定整卡为单一合成图层并实时跟随水平拖拽，底行摘要与背景/标题严格保持刚体同步。
            .compositingGroup()
            .offset(x: cardOffset)
        }
        .clipped()
        .contentShape(Rectangle())
        .onChange(of: canDelete) { _, enabled in
            if !enabled {
                if isSwipeOpen { swipeTarget = nil }
                groupDragStartOffset = nil
                groupDragTranslation = 0
            }
        }
        .onDisappear {
            groupDragStartOffset = nil
            groupDragTranslation = 0
            if isSwipeOpen { swipeTarget = nil }
        }
        .onChange(of: entries) { _, entries in
            let validIDs = Set(entries.filter { $0.uniqueSessionID != nil }.map(\.id))
            if !session.isMerged { isExpanded = false }
            guard swipeTarget?.groupID == session.id else { return }
            if case .entry(_, let entryID)? = swipeTarget {
                if !isExpanded || !validIDs.contains(entryID) { swipeTarget = nil }
            } else if !canDelete {
                swipeTarget = nil
            }
        }
    }

    private var mainAxis: some View {
        VStack(spacing: 3) {
            Text(timeString(session.startedAt))
                .font(.caption2.monospacedDigit())
                .foregroundStyle(NeiroTheme.textTertiary)
            Circle()
                .fill(NeiroTheme.accentCrimson)
                .frame(width: 6, height: 6)
            if !isLast {
                RoundedRectangle(cornerRadius: 1, style: .continuous)
                    .fill(NeiroTheme.hairline)
                    .frame(width: 1.5)
                    .frame(maxHeight: .infinity)
                    .padding(.top, 2)
            } else {
                Spacer(minLength: 0)
            }
        }
        .frame(width: TimelineSwipeLayout.axisWidth)
        .frame(maxHeight: .infinity, alignment: .top)
        .padding(.top, 6)
        .allowsHitTesting(false)
    }

    private var deleteButton: some View {
        let hitDecision = DeleteHitDecision.resolve(isSwipeOpen: isSwipeOpen && groupDragStartOffset == nil)
        return Button {
            guard DeleteHitDecision.resolve(isSwipeOpen: isSwipeOpen && groupDragStartOffset == nil).shouldFireDelete,
                  let ids = session.deletableSessionIDs else { return }
            closeSwipe()
            onDelete?(ids)
        } label: {
            Image(systemName: "trash.fill")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: TimelineSwipeLayout.buttonWidth, height: 48)
                .background(NeiroTheme.destructiveAccent)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("删除\(session.workTitle)的全部 \(session.sessionCount) 段收听记录")
        .accessibilityHidden(!hitDecision.allowsHitTesting)
        .opacity(groupRevealProgress)
        .allowsHitTesting(hitDecision.allowsHitTesting)
    }

    private var header: some View {
        workHeader
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, minHeight: 72, alignment: .leading)
            .background {
                GeometryReader { geo in
                    Color.clear
                        .onAppear { headerHeight = geo.size.height }
                        .onChange(of: geo.size.height) { _, newHeight in
                            headerHeight = newHeight
                        }
                }
            }
            .background {
                headerArtworkBackdrop
            }
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .contentShape(Rectangle())
            .background {
                // 使用窗口坐标 UIPanGestureRecognizer 与 shouldBeRequiredToFailBy 仲裁滚动，
                // 避免局部坐标拖拽复位引起位移抖动。
                SubtitleRowInteractionView(
                    isEnabled: isEnabled,
                    canSwipe: canDelete,
                    canSwipeRight: isSwipeOpen,
                    handlesTap: true,
                    onTap: {},
                    onSwipeChanged: updateGroupSwipe,
                    onSwipeEnded: finishGroupSwipe,
                    onTapLocation: { point in
                        let isDisclosureHit = session.isMerged && point.y >= max(40, headerHeight - 30)
                        activateHeader(isDisclosureHit ? .disclosure : .work)
                    }
                )
                .accessibilityHidden(true)
            }
    }

    /// 封面仅固定在分割线上方头部区间，四周保留 7pt 内缩边距并保持 4:3 主体比例，展开下方明细时不向下拉伸。
    private var headerArtworkBackdrop: some View {
        NeiroInsetGradientArtworkLayer(
            url: headerCoverURL,
            targetPointSize: CGSize(width: 240, height: 180),
            inset: 7,
            cornerRadius: 6,
            maxArtworkWidth: 96,
            widthRatio: 0.44,
            fallbackImage: {
                guard session.workID < 0 else { return nil }
                if !session.sourceID.isEmpty {
                    return ExternalFallbackArtwork.image(forSiteCode: session.sourceID)
                }
                return ExternalFallbackArtwork.selfHostedDirectoryFallbackImage(
                    serverID: SelfHostedServerStore.shared.activeServer?.id
                )
            }()
        )
    }

    private var headerCoverURL: URL? {
        if let url = session.coverURL { return url }
        guard session.workID > 0 else { return nil }
        return api?.coverURL(workId: session.workID, type: "240x240")
    }

    private var externalSitePrefix: String {
        guard session.workID < 0, !session.sourceID.isEmpty else { return "" }
        return "\(session.sourceID) · "
    }

    /// 标题、音轨与底行摘要同处于卡片刚体容器内，由外层 `header` 统一分发点击与左划手势。
    private var workHeader: some View {
        VStack(alignment: .leading, spacing: 5) {
            VStack(alignment: .leading, spacing: 4) {
                Text(session.workTitle)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(NeiroTheme.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                if !session.lastTrackTitle.isEmpty {
                    Text(session.lastTrackTitle)
                        .font(.caption)
                        .foregroundStyle(NeiroTheme.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            .padding(.leading, 72)
            .frame(maxWidth: .infinity, alignment: .leading)

            if session.isMerged {
                HStack(spacing: 6) {
                    Text(verbatim: "\(externalSitePrefix)\(TimelineText.mergedSummary(trackCount: session.trackCount, sessionCount: session.sessionCount, seconds: session.listenSeconds))")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(NeiroTheme.accentText)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(NeiroTheme.textTertiary)
                        .accessibilityHidden(true)
                }
                .padding(.leading, 72)
                .padding(.top, 2)
                .frame(maxWidth: .infinity, minHeight: 22, alignment: .leading)
            } else {
                Text(verbatim: "\(externalSitePrefix)\(TimelineText.duration(session.listenSeconds))")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(NeiroTheme.accentText)
                    .padding(.leading, 72)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityHint("轻点查看作品，左滑删除记录")
        .accessibilityAction { activateHeader(.work) }
        .accessibilityAction(named: isExpanded ? "收起音轨记录" : "展开音轨记录") {
            guard session.isMerged else { return }
            activateHeader(.disclosure)
        }
        .accessibilityAction(named: "删除全部收听记录") {
            guard canDelete, let ids = session.deletableSessionIDs else { return }
            onDelete?(ids)
        }
    }

    private func expandedEntries(_ entries: [TimelineListeningEntry]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Divider().overlay(NeiroTheme.hairline)
            ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                TimelineEntrySwipeRow(
                    groupID: session.id,
                    entry: entry,
                    isLast: index == entries.count - 1,
                    timeRangeText: "\(timeString(entry.record.startedAt))–\(timeString(entry.record.endedAt ?? entry.record.lastActiveAt))",
                    startTimeText: timeString(entry.record.startedAt),
                    swipeTarget: $swipeTarget,
                    onDelete: onDelete
                )
            }
        }
        .padding(.horizontal, 10)
        .padding(.bottom, 10)
    }

    private func updateGroupSwipe(_ translation: CGFloat) {
        guard canDelete else { return }
        let target = TimelineSwipeTarget.group(session.id)
        if groupDragStartOffset == nil {
            groupDragStartOffset = TimelineSwipeLayout.cardOffset(isOpen: isSwipeOpen)
            if swipeTarget != target { swipeTarget = nil }
        }
        groupDragTranslation = translation
    }

    private func finishGroupSwipe(_ translation: CGFloat, cancelled: Bool) {
        guard let origin = groupDragStartOffset else { return }
        let target = TimelineSwipeTarget.group(session.id)
        let next = TimelineSwipeTarget.resolvedAfterDragEnd(
            origin: origin,
            target: target,
            canDelete: canDelete,
            translationWidth: translation,
            cancelled: cancelled
        )
        withAnimation(.easeInOut(duration: 0.2)) {
            swipeTarget = next
            groupDragTranslation = 0
            groupDragStartOffset = nil
        }
    }

    private func activateHeader(_ target: TimelineHeaderAction.Target) {
        let action = TimelineHeaderAction.resolve(target: target, isMerged: session.isMerged,
                                                 hasOpenSwipe: swipeTarget != nil)
        closeSwipe()
        switch action {
        case .openWork:
            onTap?(session)
        case .toggleExpansion:
            withAnimation(.easeInOut(duration: 0.2)) { isExpanded.toggle() }
        case .none, .closeSwipe:
            break
        }
    }

    private func closeSwipe() {
        withAnimation(.easeInOut(duration: 0.2)) { swipeTarget = nil }
    }

    private func timeString(_ date: Date) -> String {
        timelineFormatterCache.string(date, calendar: calendar)
    }

}

/// 展开后的单条音轨记录行：复用窗口坐标系横滑仲裁，确保与主卡同款跟手零回弹。
private struct TimelineEntrySwipeRow: View {
    let groupID: String
    let entry: TimelineListeningEntry
    let isLast: Bool
    let timeRangeText: String
    let startTimeText: String
    @Binding var swipeTarget: TimelineSwipeTarget?
    let onDelete: (([String]) -> Void)?
    @Environment(\.isEnabled) private var isEnabled
    @State private var dragStartOffset: CGFloat?
    @State private var dragTranslation: CGFloat = 0

    private var target: TimelineSwipeTarget {
        TimelineSwipeTarget.entry(groupID: groupID, entryID: entry.id)
    }

    private var isOpen: Bool { swipeTarget == target }
    private var canDeleteEntry: Bool { onDelete != nil && entry.uniqueSessionID != nil }

    private var rowOffset: CGFloat {
        let origin = dragStartOffset ?? TimelineSwipeLayout.entryOffset(isOpen: isOpen)
        guard canDeleteEntry else { return origin }
        return TimelineSwipeLayout.clampedOffset(
            origin: origin,
            translation: dragTranslation,
            openOffset: TimelineSwipeLayout.entryOffset(isOpen: true)
        )
    }

    private var revealProgress: Double {
        TimelineSwipeLayout.revealProgress(
            offset: rowOffset,
            openOffset: TimelineSwipeLayout.entryOffset(isOpen: true)
        )
    }

    var body: some View {
        ZStack(alignment: .trailing) {
            if canDeleteEntry {
                entryDeleteButton
            }
            HStack(alignment: .top, spacing: 8) {
                VStack(spacing: 5) {
                    Circle().fill(TimelineEntryColors.dot).frame(width: 4, height: 4)
                    if !isLast {
                        RoundedRectangle(cornerRadius: 1, style: .continuous).fill(NeiroTheme.hairline).frame(width: 1, height: 24)
                    }
                }
                .frame(width: 6)
                .padding(.top, 5)
                VStack(alignment: .leading, spacing: 4) {
                    (Text("音轨\(entry.trackNumber) ").foregroundColor(TimelineEntryColors.trackPrefix)
                     + Text("· ").foregroundColor(NeiroTheme.textTertiary)
                     + Text((entry.record.trackTitle.isEmpty ? "未命名音轨" : entry.record.trackTitle).neiroLocalized)
                        .foregroundColor(NeiroTheme.textPrimary))
                        .font(.caption.weight(.medium))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Text("\(timeRangeText) • \(TimelineText.duration(entry.record.listenSeconds))")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(TimelineEntryColors.time)
                    if entry.hasDuplicateTitle {
                        Text("同名音轨，按音轨编号区分")
                            .font(.caption2)
                            .foregroundStyle(NeiroTheme.textTertiary)
                    }
                }
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
            .accessibilityElement(children: .combine)
            .accessibilityHint(canDeleteEntry ? "左滑删除这一段收听记录" : "记录无法删除")
            .accessibilityAction(named: "删除这一段收听记录") {
                guard canDeleteEntry, let id = entry.uniqueSessionID else { return }
                closeSwipe()
                onDelete?([id])
            }
            .background {
                SubtitleRowInteractionView(
                    isEnabled: isEnabled,
                    canSwipe: canDeleteEntry,
                    canSwipeRight: isOpen,
                    handlesTap: true,
                    onTap: closeSwipe,
                    onSwipeChanged: updateSwipe,
                    onSwipeEnded: finishSwipe
                )
                .accessibilityHidden(true)
            }
            // 点、线和文字一起移动；裁剪边界始终位于外卡片的内边距之内。
            .offset(x: rowOffset)
        }
        .clipped()
        .contentShape(Rectangle())
        .onChange(of: canDeleteEntry) { _, enabled in
            if !enabled {
                if isOpen { swipeTarget = nil }
                dragStartOffset = nil
                dragTranslation = 0
            }
        }
        .onDisappear {
            dragStartOffset = nil
            dragTranslation = 0
            if isOpen { swipeTarget = nil }
        }
    }

    private var entryDeleteButton: some View {
        let hitDecision = DeleteHitDecision.resolve(isSwipeOpen: isOpen && dragStartOffset == nil)
        return Button {
            guard DeleteHitDecision.resolve(isSwipeOpen: isOpen && dragStartOffset == nil).shouldFireDelete,
                  let id = entry.uniqueSessionID else { return }
            closeSwipe()
            onDelete?([id])
        } label: {
            Image(systemName: "trash.fill")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 32, height: 32)
                .background(
                    NeiroTheme.destructiveAccent,
                    in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                )
                .frame(width: TimelineSwipeLayout.entryButtonWidth, height: 44, alignment: .trailing)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("删除音轨\(entry.trackNumber)在\(startTimeText)的收听记录")
        .accessibilityHidden(!hitDecision.allowsHitTesting)
        .opacity(revealProgress)
        .allowsHitTesting(hitDecision.allowsHitTesting)
    }

    private func updateSwipe(_ translation: CGFloat) {
        guard canDeleteEntry else { return }
        if dragStartOffset == nil {
            dragStartOffset = TimelineSwipeLayout.entryOffset(isOpen: isOpen)
            if swipeTarget != target { swipeTarget = nil }
        }
        dragTranslation = translation
    }

    private func finishSwipe(_ translation: CGFloat, cancelled: Bool) {
        guard let origin = dragStartOffset else { return }
        let next = TimelineSwipeTarget.resolvedAfterDragEnd(
            origin: origin,
            target: target,
            canDelete: canDeleteEntry,
            translationWidth: translation,
            cancelled: cancelled
        )
        withAnimation(.easeInOut(duration: 0.2)) {
            swipeTarget = next
            dragTranslation = 0
            dragStartOffset = nil
        }
    }

    private func closeSwipe() {
        withAnimation(.easeInOut(duration: 0.2)) { swipeTarget = nil }
    }
}

private enum TimelineEntryColors {
    static let dot = Color(red: 140.0 / 255, green: 104.0 / 255, blue: 166.0 / 255)
    static let trackPrefix = Color(red: 190.0 / 255, green: 64.0 / 255, blue: 65.0 / 255)
    static let time = Color(red: 83.0 / 255, green: 172.0 / 255, blue: 142.0 / 255)
}

enum TimelineText {
    /// 合并摘要按应用内语言拼接；数字与语言无关。
    static func mergedSummary(trackCount: Int, sessionCount: Int, seconds: Double) -> String {
        String(format: NeiroLocalization.string("%lld轨 • %lld段 • %@"),
               trackCount, sessionCount, duration(seconds))
    }

    /// 时长文案按应用内语言拼接；单位是界面文案，必须查表。
    static func duration(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds > 0, seconds < Double(Int.max) else {
            return String(format: NeiroLocalization.string("%lld秒"), 0)
        }
        if seconds < 60 {
            return String(format: NeiroLocalization.string("%lld秒"), Int(seconds))
        }
        let mins = Int(seconds / 60)
        if mins < 60 {
            return String(format: NeiroLocalization.string("%lld分"), mins)
        }
        let h = mins / 60
        let m = mins % 60
        if m == 0 {
            return String(format: NeiroLocalization.string("%lld时"), h)
        }
        return String(format: NeiroLocalization.string("%lld时%lld分"), h, m)
    }
}

enum TimelineHeaderAction: Equatable {
    enum Target { case work, disclosure }
    case openWork, toggleExpansion, closeSwipe, none

    static func resolve(target: Target, isMerged: Bool, hasOpenSwipe: Bool = false) -> TimelineHeaderAction {
        if hasOpenSwipe { return .closeSwipe }
        switch target {
        case .work: return .openWork
        case .disclosure: return isMerged ? .toggleExpansion : .none
        }
    }
}

/// 内外行共用一个目标；打开新操作区时自动替换旧目标。
enum TimelineSwipeTarget: Equatable {
    case group(String)
    case entry(groupID: String, entryID: String)

    var groupID: String {
        switch self {
        case .group(let id), .entry(let id, _): return id
        }
    }

    static func afterDrag(current: TimelineSwipeTarget?, target: TimelineSwipeTarget,
                          canDelete: Bool, translationWidth: CGFloat,
                          translationHeight: CGFloat) -> TimelineSwipeTarget? {
        guard canDelete else { return current }
        switch RowInteractionDecision.resolveDrag(translationWidth: translationWidth,
                                                  translationHeight: translationHeight) {
        case .open: return target
        case .close: return nil
        default: return current
        }
    }

    /// 结束拖拽时依据起源与水平位移原子落定目标状态，避免松手先归零再弹开。
    static func resolvedAfterDragEnd(
        origin: CGFloat,
        target: TimelineSwipeTarget,
        canDelete: Bool,
        translationWidth: CGFloat,
        cancelled: Bool
    ) -> TimelineSwipeTarget? {
        guard canDelete else { return nil }
        let decision = cancelled ? RowInteractionDecision.none
            : RowInteractionDecision.resolveDrag(translationWidth: translationWidth, translationHeight: 0)
        switch decision {
        case .open: return target
        case .close: return nil
        default: return origin < 0 ? target : nil
        }
    }
}

/// 卡片平移量包含按钮宽度和留白，避免卡片命中区域遮住删除按钮。
enum TimelineSwipeLayout {
    static let buttonWidth: CGFloat = 48
    static let buttonGap: CGFloat = 10
    static let axisWidth: CGFloat = 40
    static let axisInset: CGFloat = 48
    static let disclosureTargetSize: CGFloat = 44
    static let entryButtonWidth: CGFloat = 44
    static let entryButtonGap: CGFloat = 8

    static func cardOffset(isOpen: Bool) -> CGFloat {
        isOpen ? -(buttonWidth + buttonGap) : 0
    }

    static func entryOffset(isOpen: Bool) -> CGFloat {
        isOpen ? -(entryButtonWidth + entryButtonGap) : 0
    }

    static func clampedOffset(origin: CGFloat, translation: CGFloat, openOffset: CGFloat) -> CGFloat {
        min(0, max(openOffset, origin + translation))
    }

    static func revealProgress(offset: CGFloat, openOffset: CGFloat) -> Double {
        let full = abs(openOffset)
        guard full > 0 else { return 0 }
        return min(1, max(0, Double(abs(offset) / full)))
    }
}

/// 统一删除按钮的可见性、命中与动作许可，关闭状态不得截获手势。
enum DeleteHitDecision: Sendable, Equatable {
    case enabled
    case disabled

    static func resolve(isSwipeOpen: Bool) -> DeleteHitDecision {
        isSwipeOpen ? .enabled : .disabled
    }

    var allowsHitTesting: Bool { self == .enabled }
    var shouldFireDelete: Bool { self == .enabled }
    var opacityValue: Double { self == .enabled ? 1 : 0 }
}
