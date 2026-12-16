import SwiftUI
import UIKit

/// 隐藏开启后的应用运行日志界面：控制区固定在顶部，日志区在有界卡片视口内按最新倒序懒加载滚动，支持着色彩标、合并折叠及独立详情滚动。
struct RuntimeLogView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.miniPlayerBottomSpacing) private var miniPlayerBottomSpacing
    @State private var logCenter = NeiroLogCenter.shared
    @State private var selectedFilter: NeiroLogFilter = .all
    @State private var searchText: String = ""
    @State private var debouncedQuery: String = ""
    @State private var debounceTask: Task<Void, Never>?
    @State private var autoScroll: Bool = true
    @State private var expandedEntryIDs: Set<UUID> = []
    @State private var showClearConfirm = false
    @State private var exportItem: LogExportItem?
    @State private var pendingExportCleanupURL: URL?

    private static let topAnchorID = "neiro.runtimeLogs.topAnchor"

    private struct LogExportItem: Identifiable {
        let id = UUID()
        let url: URL
    }

    private var filteredEntries: [NeiroLogEntry] {
        logCenter.filteredEntries(filter: selectedFilter, query: debouncedQuery)
    }

    private var levelCounts: [NeiroLogFilter: Int] {
        logCenter.countsByFilter()
    }

    var body: some View {
        let filtered = filteredEntries
        VStack(spacing: 0) {
            controlsCard(filtered: filtered)
            logStatusBar(filtered: filtered)
                .padding(.top, 14)
                .padding(.bottom, 8)
            logsViewportCard(filtered: filtered)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .padding(.horizontal, 20)
        .padding(.top, TransparentHeaderStyle.secondary.slotHeight)
        .padding(.bottom, max(NeiroLayout.pageBottomSpacing, miniPlayerBottomSpacing + 12))
        .background(NeiroTheme.background, ignoresSafeAreaEdges: .bottom)
        .transparentHeader(.secondary, NeiroLocalization.string("运行日志")) { dismiss() }
        .task {
            await logCenter.loadFromDiskIfNeeded()
        }
        .onChange(of: searchText) { _, newValue in
            debounceTask?.cancel()
            if newValue.isEmpty {
                debouncedQuery = ""
                return
            }
            debounceTask = Task {
                try? await Task.sleep(nanoseconds: 140_000_000)
                guard !Task.isCancelled else { return }
                debouncedQuery = newValue
            }
        }
        .windowFloatingConfirmation(
            "清空运行日志？",
            isPresented: $showClearConfirm,
            message: "将删除本地缓存的所有运行记录，此操作无法撤销。",
            confirmTitle: "清空"
        ) {
            logCenter.clearAll()
            expandedEntryIDs.removeAll()
            ClipboardFeedback.showToast(message: "运行日志已清空")
        }
        .sheet(item: $exportItem, onDismiss: {
            cleanupPendingExportURL()
        }) { item in
            LogShareSheet(items: [item.url])
                .tint(.blue)
        }
        .onDisappear {
            debounceTask?.cancel()
            cleanupPendingExportURL()
        }
    }

    // MARK: - 固定顶部控制区

    private func controlsCard(filtered: [NeiroLogEntry]) -> some View {
        let counts = levelCounts
        let canExport = !filtered.isEmpty && !logCenter.isLoading
        let canClear = !logCenter.entries.isEmpty && !logCenter.isLoading

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 13))
                    .foregroundStyle(NeiroTheme.textTertiary)
                TextField(NeiroLocalization.string("搜索日志、模块或错误码"), text: $searchText)
                    .font(.subheadline)
                    .foregroundStyle(NeiroTheme.textPrimary)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled(true)
                if !searchText.isEmpty {
                    Button {
                        searchText = ""
                        debouncedQuery = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 14))
                            .foregroundStyle(NeiroTheme.textTertiary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("清除")
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 36)
            .background(
                FloatingPanelTheme.fieldFill,
                in: RoundedRectangle(cornerRadius: NeiroLayout.controlCornerRadius, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: NeiroLayout.controlCornerRadius, style: .continuous)
                    .strokeBorder(NeiroTheme.hairline, lineWidth: 0.5)
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(NeiroLogFilter.allCases) { filter in
                        let isSelected = selectedFilter == filter
                        let count = counts[filter, default: 0]
                        Button {
                            selectedFilter = filter
                        } label: {
                            Text(verbatim: "\(filter.displayTitle) \(count)")
                                .font(.caption.weight(isSelected ? .bold : .semibold))
                                .monospacedDigit()
                                .foregroundStyle(NeiroTheme.selectionForeground(isSelected))
                                .padding(.horizontal, 9)
                                .frame(height: 28)
                                .background(
                                    NeiroTheme.selectionFill(isSelected),
                                    in: RoundedRectangle(cornerRadius: NeiroLayout.controlCornerRadius, style: .continuous)
                                )
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(isSelected ? .isSelected : [])
                    }
                }
            }

            // 纯文字紧凑操作栏（不叠加图标），保留清晰层次与充足可点击热区。
            HStack(spacing: 7) {
                actionButton(title: "复制", enabled: canExport) {
                    let payload = NeiroLogCenter.formattedText(for: filtered)
                    ClipboardFeedback.copy(payload, message: "已复制运行日志")
                }
                actionButton(title: "导出", enabled: canExport) {
                    exportFilteredLogs(filtered)
                }
                actionButton(title: "清空", isDestructive: true, enabled: canClear) {
                    showClearConfirm = true
                }
            }
        }
        .padding(12)
        .neiroCardSurface(cornerRadius: 12)
    }

    private func logStatusBar(filtered: [NeiroLogEntry]) -> some View {
        HStack {
            Text(String(format: NeiroLocalization.string("显示 %d / 共 %d 条"), filtered.count, logCenter.entries.count))
                .font(.caption)
                .monospacedDigit()
                .foregroundStyle(NeiroTheme.textTertiary)
            Spacer()
            Button {
                autoScroll.toggle()
            } label: {
                Text("自动卷动")
                    .font(.caption.weight(autoScroll ? .semibold : .medium))
                    .foregroundStyle(autoScroll ? NeiroTheme.accentText : NeiroTheme.textSecondary)
                    .padding(.horizontal, 9)
                    .frame(height: 25)
                    .background(
                        autoScroll ? NeiroTheme.surface : Color.clear,
                        in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                    )
                    .overlay {
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .strokeBorder(autoScroll ? NeiroTheme.accentText : NeiroTheme.hairline, lineWidth: autoScroll ? 1.25 : 0.8)
                    }
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(NeiroLocalization.string(autoScroll ? "开启" : "关闭"))
        }
        .padding(.horizontal, 2)
    }

    private func actionButton(
        title: LocalizedStringKey,
        isDestructive: Bool = false,
        enabled: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Text(title)
                .font(.caption.weight(.semibold))
                .lineLimit(1)
                .foregroundStyle(
                    !enabled ? NeiroTheme.textTertiary
                        : (isDestructive ? NeiroTheme.dangerText : NeiroTheme.textPrimary)
                )
                .frame(maxWidth: .infinity)
                .frame(height: 28)
                .background(
                    FloatingPanelTheme.secondaryActionFill,
                    in: RoundedRectangle(cornerRadius: NeiroLayout.controlCornerRadius, style: .continuous)
                )
                .overlay {
                    RoundedRectangle(cornerRadius: NeiroLayout.controlCornerRadius, style: .continuous)
                        .strokeBorder(NeiroTheme.hairline, lineWidth: 0.6)
                }
                .opacity(enabled ? 1 : 0.45)
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
    }

    // MARK: - 有界独立滚动日志区（最新在顶部）

    @ViewBuilder
    private func logsViewportCard(filtered: [NeiroLogEntry]) -> some View {
        NeiroSkeletonCrossfade(isLoading: logCenter.isLoading) {
            logViewportSurface {
                ScrollView {
                    RuntimeLogSkeleton()
                }
                .scrollIndicators(.hidden)
            }
        } content: {
            if logCenter.entries.isEmpty {
                emptyStateCard(
                    icon: "doc.plaintext",
                    title: "暂无运行日志",
                    subtitle: "播放音频、发起请求或切换账号等运行事件将自动记录于此",
                    showsReset: false
                )
            } else if filtered.isEmpty {
                emptyStateCard(
                    icon: "magnifyingglass",
                    title: "未找到匹配日志",
                    subtitle: "当前筛选级别或关键词没有命中任何记录",
                    showsReset: true
                )
            } else {
                logViewportSurface {
                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVStack(spacing: 0) {
                                Color.clear
                                    .frame(height: 1)
                                    .id(Self.topAnchorID)
                                ForEach(Array(filtered.enumerated()), id: \.element.id) { index, entry in
                                    logEntryRow(entry)
                                    if index < filtered.count - 1 {
                                        Divider()
                                            .padding(.leading, 20)
                                            .padding(.trailing, 14)
                                    }
                                }
                            }
                            .padding(.vertical, 6)
                        }
                        .scrollIndicators(.hidden)
                        .scrollBounceBehavior(.basedOnSize)
                        .onChange(of: logCenter.revision) { _, _ in
                            guard autoScroll else { return }
                            withAnimation(.easeOut(duration: 0.2)) {
                                proxy.scrollTo(Self.topAnchorID, anchor: .top)
                            }
                        }
                        .onChange(of: autoScroll) { _, enabled in
                            guard enabled else { return }
                            withAnimation(.easeOut(duration: 0.2)) {
                                proxy.scrollTo(Self.topAnchorID, anchor: .top)
                            }
                        }
                    }
                }
            }
        }
    }

    /// 独立浮起的日志区域卡片，内层裁剪圆角并在外层保留柔和阴影与细微边框质感。
    private func logViewportSurface<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 15, style: .continuous)
        return content()
            .clipShape(shape)
            .background(NeiroTheme.surface, in: shape)
            .overlay {
                shape.strokeBorder(
                    colorScheme == .dark ? Color.white.opacity(0.11) : Color.black.opacity(0.075),
                    lineWidth: 0.8
                )
            }
            .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.44 : 0.065), radius: 14, y: 5)
            .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.20 : 0.03), radius: 3, y: 1)
    }

    private func levelAccentColor(_ level: NeiroLogLevel) -> Color {
        switch level {
        case .debug: NeiroTheme.logDebugText
        case .info: NeiroTheme.infoText
        case .warning: NeiroTheme.warningText
        case .error: NeiroTheme.dangerText
        }
    }

    private func logEntryRow(_ entry: NeiroLogEntry) -> some View {
        let isExpanded = expandedEntryIDs.contains(entry.id)
        let levelColor = levelAccentColor(entry.level)
        let isAlertLevel = entry.level == .warning || entry.level == .error
        let stripeWidth: CGFloat = isAlertLevel ? 3.5 : 2.0
        let stripeOpacity: Double = isAlertLevel ? 1.0 : 0.52
        let badgeStrokeOpacity: Double = isAlertLevel ? 1.0 : (colorScheme == .dark ? 0.45 : 0.55)
        let badgeStrokeWidth: CGFloat = isAlertLevel ? 1.25 : 0.8
        let trimmedDetail = entry.detail?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        return VStack(alignment: .leading, spacing: 0) {
            Button {
                if isExpanded {
                    expandedEntryIDs.remove(entry.id)
                } else {
                    expandedEntryIDs.insert(entry.id)
                }
            } label: {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 6) {
                        Text(verbatim: entry.level.badgeText)
                            .font(.system(size: 10.5, weight: .bold))
                            .foregroundStyle(levelColor)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(
                                isAlertLevel ? NeiroTheme.surface : Color.clear,
                                in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                            )
                            .overlay {
                                RoundedRectangle(cornerRadius: 5, style: .continuous)
                                    .strokeBorder(levelColor.opacity(badgeStrokeOpacity), lineWidth: badgeStrokeWidth)
                            }

                        Text(verbatim: entry.category)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(NeiroTheme.textSecondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(
                                NeiroTheme.controlFill,
                                in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                            )

                        if entry.repeatCount > 1 {
                            Text(verbatim: "×\(entry.repeatCount)")
                                .font(.system(size: 11, weight: .bold))
                                .monospacedDigit()
                                .foregroundStyle(levelColor)
                        }

                        Spacer(minLength: 6)

                        Text(verbatim: Self.timeFormatter.string(from: entry.timestamp))
                            .font(.system(size: 11, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(NeiroTheme.textTertiary)
                    }

                    Text(verbatim: entry.message)
                        .font(.system(size: 13))
                        .foregroundStyle(NeiroTheme.textPrimary)
                        .lineLimit(isExpanded ? nil : 2)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    if !isExpanded, isAlertLevel, !trimmedDetail.isEmpty {
                        Text(verbatim: trimmedDetail)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(NeiroTheme.textSecondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isExpanded {
                if !trimmedDetail.isEmpty {
                    ViewThatFits(in: .vertical) {
                        detailTextView(trimmedDetail)
                        ScrollView {
                            detailTextView(trimmedDetail)
                        }
                        .frame(height: 150)
                        .scrollIndicators(.hidden)
                    }
                    .frame(maxHeight: 150)
                    .background(
                        FloatingPanelTheme.fieldFill,
                        in: RoundedRectangle(cornerRadius: NeiroLayout.controlCornerRadius, style: .continuous)
                    )
                    .overlay {
                        RoundedRectangle(cornerRadius: NeiroLayout.controlCornerRadius, style: .continuous)
                            .strokeBorder(NeiroTheme.hairline, lineWidth: 0.5)
                    }
                    .padding(.top, 8)
                }

                HStack {
                    Spacer()
                    Button {
                        let single = NeiroLogCenter.formattedText(for: [entry])
                        ClipboardFeedback.copy(single, message: "已复制此条日志")
                    } label: {
                        Text("复制此条")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(NeiroTheme.accentText)
                            .padding(.horizontal, 10)
                            .frame(height: 25)
                            .background(
                                NeiroTheme.surface,
                                in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                            )
                            .overlay {
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .strokeBorder(NeiroTheme.accentText, lineWidth: 1.25)
                            }
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                .padding(.top, 8)
            }
        }
        .padding(.leading, 20)
        .padding(.trailing, 14)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .leading) {
            RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                .fill(levelColor.opacity(stripeOpacity))
                .frame(width: stripeWidth)
                .padding(.vertical, 9)
                .padding(.leading, 8)
        }
    }

    private func detailTextView(_ detail: String) -> some View {
        Text(verbatim: detail)
            .font(.system(size: 11, design: .monospaced))
            .foregroundStyle(NeiroTheme.textSecondary)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
    }

    private func emptyStateCard(
        icon: String,
        title: LocalizedStringKey,
        subtitle: LocalizedStringKey,
        showsReset: Bool
    ) -> some View {
        logViewportSurface {
            VStack(spacing: 8) {
                Spacer(minLength: 12)
                Image(systemName: icon)
                    .font(.system(size: 28, weight: .light))
                    .foregroundStyle(NeiroTheme.textTertiary)
                    .padding(.bottom, 2)
                Text(title)
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(NeiroTheme.textPrimary)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(NeiroTheme.textTertiary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 240)
                if showsReset {
                    Button {
                        selectedFilter = .all
                        searchText = ""
                        debouncedQuery = ""
                    } label: {
                        Text("重置筛选")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(NeiroTheme.textPrimary)
                            .padding(.horizontal, 14)
                            .frame(height: 32)
                            .background(
                                FloatingPanelTheme.secondaryActionFill,
                                in: RoundedRectangle(cornerRadius: NeiroLayout.controlCornerRadius, style: .continuous)
                            )
                            .overlay {
                                RoundedRectangle(cornerRadius: NeiroLayout.controlCornerRadius, style: .continuous)
                                    .strokeBorder(NeiroTheme.hairline, lineWidth: 0.6)
                            }
                    }
                    .buttonStyle(.plain)
                    .padding(.top, 4)
                }
                Spacer(minLength: 12)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(.horizontal, 24)
        }
    }

    private func exportFilteredLogs(_ filtered: [NeiroLogEntry]) {
        do {
            cleanupPendingExportURL()
            let url = try NeiroLogCenter.exportTemporaryFile(for: filtered)
            pendingExportCleanupURL = url
            exportItem = LogExportItem(url: url)
        } catch {
            ClipboardFeedback.showToast(message: "导出失败，请重试")
        }
    }

    private func cleanupPendingExportURL() {
        if let url = pendingExportCleanupURL {
            try? FileManager.default.removeItem(at: url)
            pendingExportCleanupURL = nil
        }
    }

    @MainActor
    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()
}

private struct LogShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: items, applicationActivities: nil)
        controller.view.tintColor = .systemBlue
        return controller
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {
        controller.view.tintColor = .systemBlue
    }
}
