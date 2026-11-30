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
    @State private var isExpanded = false

    private var isSwipeOpen: Bool { swipeTarget == .group(session.id) }
    private var canDelete: Bool { onDelete != nil && session.deletableSessionIDs != nil }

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
                    .opacity(isSwipeOpen ? 1 : 0)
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
            // 时间、轨道和卡片一同滑出边界；背景按钮始终居中对齐整张卡片。
            .offset(x: TimelineSwipeLayout.cardOffset(isOpen: isSwipeOpen))
        }
        .clipped()
        .contentShape(Rectangle())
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
                Capsule()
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
        let hitDecision = DeleteHitDecision.resolve(isSwipeOpen: isSwipeOpen)
        return Button {
            guard hitDecision.shouldFireDelete, let ids = session.deletableSessionIDs else { return }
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
        .opacity(hitDecision.opacityValue)
        .allowsHitTesting(hitDecision.allowsHitTesting)
    }

    private var header: some View {
        HStack(spacing: 4) {
            workHeader
            if session.isMerged {
                Button {
                    activateHeader(.disclosure)
                } label: {
                    Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(NeiroTheme.textTertiary)
                        .frame(width: TimelineSwipeLayout.disclosureTargetSize,
                               height: TimelineSwipeLayout.disclosureTargetSize)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isExpanded ? "收起音轨记录" : "展开音轨记录")
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, minHeight: 68, alignment: .leading)
    }

    /// 主区域只导航；独立箭头不在该手势树内，避免一次点击同时展开和打开作品。
    private var workHeader: some View {
        HStack(spacing: 10) {
            coverImage
            VStack(alignment: .leading, spacing: 5) {
                Text(session.workTitle)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(NeiroTheme.textPrimary)
                    .lineLimit(2)
                if !session.lastTrackTitle.isEmpty {
                    Text(session.lastTrackTitle)
                        .font(.caption)
                        .foregroundStyle(NeiroTheme.textTertiary)
                        .lineLimit(1)
                }
                Text(session.isMerged
                     ? TimelineText.mergedSummary(trackCount: session.trackCount,
                                                  sessionCount: session.sessionCount,
                                                  seconds: session.listenSeconds)
                     : TimelineText.duration(session.listenSeconds))
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(NeiroTheme.accentText)
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityHint("轻点查看作品，左滑删除记录")
        .accessibilityAction { activateHeader(.work) }
        .accessibilityAction(named: "删除全部收听记录") {
            guard canDelete, let ids = session.deletableSessionIDs else { return }
            onDelete?(ids)
        }
        .simultaneousGesture(
            TapGesture().exclusively(before: DragGesture(minimumDistance: 12))
                .onEnded { value in
                    switch value {
                    case .first:
                        activateHeader(.work)
                    case .second(let drag):
                        handleSwipe(drag, target: .group(session.id), canDelete: canDelete)
                    }
                }
        )
    }

    private func expandedEntries(_ entries: [TimelineListeningEntry]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Divider().overlay(NeiroTheme.hairline)
            ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                entryRow(entry, isLast: index == entries.count - 1)
            }
        }
        .padding(.horizontal, 10)
        .padding(.bottom, 10)
    }

    private func entryRow(_ entry: TimelineListeningEntry, isLast: Bool) -> some View {
        let target = TimelineSwipeTarget.entry(groupID: session.id, entryID: entry.id)
        let isOpen = swipeTarget == target
        let canDeleteEntry = onDelete != nil && entry.uniqueSessionID != nil
        return ZStack(alignment: .trailing) {
            if canDeleteEntry {
                entryDeleteButton(entry, isOpen: isOpen)
            }
            HStack(alignment: .top, spacing: 8) {
                VStack(spacing: 5) {
                    Circle().fill(TimelineEntryColors.dot).frame(width: 4, height: 4)
                    if !isLast {
                        Capsule().fill(NeiroTheme.hairline).frame(width: 1, height: 24)
                    }
                }
                .frame(width: 6)
                .padding(.top, 5)
                VStack(alignment: .leading, spacing: 4) {
                    (Text("音轨\(entry.trackNumber) ").foregroundColor(TimelineEntryColors.trackPrefix)
                     + Text((entry.record.trackTitle.isEmpty ? "未命名音轨" : entry.record.trackTitle).neiroLocalized)
                        .foregroundColor(NeiroTheme.textPrimary))
                        .font(.caption.weight(.medium))
                        .lineLimit(2)
                    Text("\(timeString(entry.record.startedAt))–\(timeString(entry.record.endedAt ?? entry.record.lastActiveAt)) • \(TimelineText.duration(entry.record.listenSeconds))")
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
            .simultaneousGesture(
                TapGesture().exclusively(before: DragGesture(minimumDistance: 12))
                    .onEnded { value in
                        switch value {
                        case .first:
                            closeSwipe()
                        case .second(let drag):
                            handleSwipe(drag, target: target, canDelete: canDeleteEntry)
                        }
                    }
            )
            // 点、线和文字一起移动；裁剪边界始终位于外卡片的内边距之内。
            .offset(x: TimelineSwipeLayout.entryOffset(isOpen: isOpen))
        }
        .clipped()
        .contentShape(Rectangle())
    }

    private func entryDeleteButton(_ entry: TimelineListeningEntry, isOpen: Bool) -> some View {
        let hitDecision = DeleteHitDecision.resolve(isSwipeOpen: isOpen)
        return Button {
            guard hitDecision.shouldFireDelete, let id = entry.uniqueSessionID else { return }
            closeSwipe()
            onDelete?([id])
        } label: {
            Image(systemName: "trash.fill")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: TimelineSwipeLayout.entryButtonWidth, height: 44)
                .background(NeiroTheme.destructiveAccent)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("删除音轨\(entry.trackNumber)在\(timeString(entry.record.startedAt))的收听记录")
        .accessibilityHidden(!hitDecision.allowsHitTesting)
        .opacity(hitDecision.opacityValue)
        .allowsHitTesting(hitDecision.allowsHitTesting)
    }

    private func handleSwipe(_ drag: DragGesture.Value, target: TimelineSwipeTarget, canDelete: Bool) {
        let next = TimelineSwipeTarget.afterDrag(
            current: swipeTarget, target: target, canDelete: canDelete,
            translationWidth: drag.translation.width, translationHeight: drag.translation.height)
        withAnimation(.easeInOut(duration: 0.2)) { swipeTarget = next }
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

    private var coverImage: some View {
        Group {
            if let url = session.coverURL {
                AsyncImage(url: url) { phase in
                    if case .success(let image) = phase { image.resizable().scaledToFill() }
                    else { placeholderCover }
                }
            } else {
                placeholderCover
            }
        }
        .frame(width: 44, height: 44)
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    private var placeholderCover: some View {
        RoundedRectangle(cornerRadius: 8)
            .fill(NeiroTheme.controlFill)
            .overlay(Image(systemName: "music.note").foregroundStyle(NeiroTheme.textSecondary))
    }

    private func timeString(_ date: Date) -> String {
        timelineFormatterCache.string(date, calendar: calendar)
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
