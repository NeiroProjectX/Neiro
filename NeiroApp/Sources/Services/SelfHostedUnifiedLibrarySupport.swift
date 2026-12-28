import SwiftUI

/// 个人库在「作品卡片/列表」与「目录文件树单曲」之间的视图切换模态。
enum LibraryContentMode: String, Equatable, Sendable {
    case works
    case tracks

    mutating func toggle() {
        self = (self == .works) ? .tracks : .works
    }
}

/// 个人库顶栏右上角单击切换按钮：以气球几何符号在「作品」与「目录单曲」间直接互换（避免与列表/卡片/管理等既有图标撞车）。
struct CatalogContentModeToggleButton: View {
    @Binding var mode: LibraryContentMode
    var isDisabled: Bool = false
    var onToggle: (() -> Void)? = nil
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Button {
            withAnimation(.easeInOut(duration: 0.2)) {
                mode.toggle()
            }
            onToggle?()
        } label: {
            Image(systemName: mode == .works ? "balloon.2" : "balloon")
                .font(.system(size: 18, weight: .semibold))
                .contentTransition(.symbolEffect(.replace))
                .foregroundStyle(colorScheme == .dark ? .white : NeiroTheme.textPrimary)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .accessibilityLabel(NeiroLocalization.string(mode == .works ? "切换至目录单曲" : "切换至作品"))
    }
}

/// 「我的进度」排序栏与吸顶窄条共用的右侧紧凑动作组：主页同款 `arrow.up.arrow.down` + 无框 `text.badge.checkmark`。
struct ProgressSortActionButtons: View {
    let isAscending: Bool
    let isManaging: Bool
    var isCompact: Bool = false
    var isSortDisabled: Bool = false
    var isManageDisabled: Bool = false
    var accessibilitySortLabel: String = ""
    let onToggleSort: () -> Void
    let onToggleManage: () -> Void

    var body: some View {
        HStack(spacing: isCompact ? 2 : 4) {
            Button(action: onToggleSort) {
                Image(systemName: "arrow.up.arrow.down")
                    .font(isCompact ? .system(size: 11.5, weight: .regular) : .system(size: 12.5, weight: .regular))
                    .foregroundStyle(isAscending ? NeiroTheme.accentText : NeiroTheme.textSecondary)
                    .frame(width: isCompact ? 26 : 28, height: isCompact ? 28 : 34)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(isSortDisabled)
            .accessibilityLabel(accessibilitySortLabel.isEmpty ? NeiroLocalization.string(isAscending ? "升序" : "降序") : accessibilitySortLabel)

            Button(action: onToggleManage) {
                Image(systemName: isManaging ? "checkmark" : "text.badge.checkmark")
                    .font(
                        isCompact
                            ? .system(size: 12, weight: isManaging ? .semibold : .regular)
                            : .system(size: 13.5, weight: isManaging ? .semibold : .regular)
                    )
                    .contentTransition(.symbolEffect(.replace))
                    .foregroundStyle(isManaging ? NeiroTheme.accentText : NeiroTheme.textSecondary)
                    .frame(width: isCompact ? 26 : 28, height: isCompact ? 28 : 34)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(isManageDisabled)
            .accessibilityLabel(NeiroLocalization.string(isManaging ? "完成" : "管理"))
        }
    }
}

/// 统一生成播放列表纯文字元信息串（去掉灰色胶囊与图标），兼容主站、自建与外源站点。
enum PlaylistMetadataText {
    static func catalogLine(worksCount: Int?, roleLabel: String?, privacy: Int?, playbackCount: Int? = nil) -> String {
        var parts: [String] = []
        if let worksCount {
            parts.append(String(format: NeiroLocalization.string("%lld 部"), worksCount))
        }
        if let roleLabel, !roleLabel.isEmpty {
            parts.append(NeiroLocalization.string(roleLabel))
        }
        if let privacy {
            let privacyKey: String
            switch privacy {
            case 1: privacyKey = "不公开"
            case 2: privacyKey = "公开"
            default: privacyKey = "私享"
            }
            parts.append(NeiroLocalization.string(privacyKey))
        }
        if let playbackCount, playbackCount > 0 {
            parts.append(String(format: NeiroLocalization.string("%lld 次播放"), playbackCount))
        }
        return parts.joined(separator: " · ")
    }

    static func localLine(count: Int, siteCodes: [String]) -> String {
        var parts: [String] = [String(format: NeiroLocalization.string("%lld 部"), count)]
        if !siteCodes.isEmpty {
            parts.append(contentsOf: siteCodes)
        }
        return parts.joined(separator: " · ")
    }
}

/// 纯单类型数组切片工具，供作品或目录单曲各自独立分页使用。
struct LibrarySingleKindSlice<Item> {
    let items: [Item]
    let totalCount: Int
    let totalPages: Int
    let clampedPage: Int

    static func slice(_ source: [Item], page: Int, pageSize: Int) -> LibrarySingleKindSlice<Item> {
        let total = source.count
        let safeSize = max(1, pageSize)
        let totalPages = Pagination.pageCount(totalCount: total, pageSize: safeSize)
        let clamped = min(max(1, page), totalPages)
        let start = (clamped - 1) * safeSize
        let end = min(total, start + safeSize)
        let pageItems = start < end ? Array(source[start..<end]) : []
        return LibrarySingleKindSlice(
            items: pageItems,
            totalCount: total,
            totalPages: totalPages,
            clampedPage: clamped
        )
    }
}

/// 自建播放列表页的统一时间线混排条目，同时支持云端编目歌单与本机目录歌单单栏单分页呈现。
enum SelfHostedUnifiedPlaylistItem: Identifiable {
    case local(LocalPersonalPlaylist)
    case catalog(PlaylistSummary)

    var id: String {
        switch self {
        case .local(let pl): return "local|\(pl.id.uuidString)"
        case .catalog(let summary): return "cat|\(summary.id)"
        }
    }

    var sortDate: Date {
        switch self {
        case .local(let pl):
            return pl.updatedAt
        case .catalog(let summary):
            if let raw = summary.updatedAt ?? summary.createdAt,
               let parsed = Self.parseISO8601(raw) {
                return parsed
            }
            return .distantPast
        }
    }

    static func merge(local: [LocalPersonalPlaylist], catalog: [PlaylistSummary]) -> [SelfHostedUnifiedPlaylistItem] {
        var combined: [SelfHostedUnifiedPlaylistItem] = local.map { .local($0) }
        combined.append(contentsOf: catalog.map { .catalog($0) })
        return combined.sorted { a, b in
            if a.sortDate != b.sortDate {
                return a.sortDate > b.sortDate
            }
            return a.id < b.id
        }
    }

    private static func parseISO8601(_ raw: String) -> Date? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: trimmed) { return date }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: trimmed)
    }
}
