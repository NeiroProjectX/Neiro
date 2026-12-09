import SwiftUI

/// 受管存储用量概览、缓存清理与全软件保留策略管理面板。
/// 只读数据受控隔离不提供物理清理；所有交互组件均遵循方形倒角契约。
@MainActor
struct StorageView: View {
    @State private var service: StorageAccountingService
    @State private var didConfigureService = false

    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ScaledMetric(relativeTo: .caption) private var retentionTextHeight: CGFloat = 16
    @ScaledMetric(relativeTo: .largeTitle) private var totalFontSize: CGFloat = 38

    @Environment(\.audioCacheClearing) private var audioCacheClearing
    @Environment(\.audioCacheMaintenance) private var audioCacheMaintenance
    @Environment(\.audioDiskCache) private var audioDiskCache
    @Environment(\.audioCacheProgressStore) private var audioCacheProgressStore
    @Environment(AudioCacheSettings.self) private var audioCacheSettings
    @Environment(\.playbackPersistenceStore) private var persistenceStore

    @State private var isRefreshing = false
    @State private var isClearing = false
    @State private var isPreparingClear = false
    @State private var pendingClearCategory: StorageCategory?
    @State private var clearConfirmMessage = ""
    @State private var pendingRetainedCount = 0
    @State private var clearFeedback: StoragePresentation.ClearFeedback?
    @State private var clearFeedbackCategory: StorageCategory?
    @State private var clearTask: Task<Void, Never>?
    @State private var activityGeneration: UInt64 = 0
    @State private var historyWorkCount: Int = 0
    @State private var historyTrackCount: Int = 0
    /// 音频缓存明细由后台扫描得出；body 渲染禁止同步遍历磁盘清单。
    @State private var audioCacheDetail: (unretained: Int64, retained: Int64, ready: Bool) = (0, 0, false)
    /// 音频拾忆目录的实际磁盘占用（由后台扫描得出）。
    @State private var bookmarkBytes: Int64 = 0

    @State private var isExportingBackup = false
    @State private var isRestoringBackup = false
    @State private var backupFileURL: URL? = nil
    @State private var pendingBackupImportURL: URL? = nil
    @State private var showShareSheet = false
    @State private var showFileImporter = false
    @State private var backupFeedbackMessage: String? = nil

    init() {
        _service = State(initialValue: StorageAccountingService.productionDefault())
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                Color.clear.frame(height: TransparentHeaderStyle.secondary.slotHeight)
                Color.clear.frame(height: 16)
                overviewSection
                Color.clear.frame(height: 16)
                clearableSection
                Color.clear.frame(height: 16)
                localDataSection
                Color.clear.frame(height: 16)
                policySection
            }
            .miniPlayerContentPadding()
        }
        .scrollIndicators(.hidden)
        .scrollBounceBehavior(.basedOnSize)
        .transparentHeader(.secondary, NeiroLocalization.string("存储管理")) { dismiss() }
        .background(NeiroTheme.background, ignoresSafeAreaEdges: .bottom)
        .neiroRefreshable { await refresh() }
        .task {
            if !didConfigureService {
                if let audioCacheClearing {
                    service.cancel()
                    service = StorageAccountingService.productionDefault(audioCacheClearing: audioCacheClearing)
                }
                didConfigureService = true
            }
            await audioCacheMaintenance?.runOnceNow()
            await refresh()
            await loadHistoryMetrics()
        }
        .onDisappear {
            activityGeneration &+= 1
            isRefreshing = false
            isClearing = false
            isPreparingClear = false
            pendingClearCategory = nil
            service.cancel()
            clearTask?.cancel()
            clearTask = nil
            discardPendingBackupImport()
        }
        .floatingConfirmation(NeiroLocalization.string("清空缓存？"),
            isPresented: Binding(
                get: { pendingClearCategory != nil },
                set: { if !$0 { pendingClearCategory = nil } }
            ),
            message: clearConfirmMessage,
            confirmTitle: NeiroLocalization.string("清空")
        ) {
            guard let target = pendingClearCategory else { return }
            clearTask?.cancel()
            let gen = activityGeneration
            clearTask = Task { await performClear(target, generation: gen) }
        }
        .floatingConfirmation(
            NeiroLocalization.string("导入恢复备份？"),
            isPresented: Binding(
                get: { pendingBackupImportURL != nil },
                set: { if !$0 { discardPendingBackupImport() } }
            ),
            message: NeiroLocalization.string("将清空当前账号现有的收听记录、声音打点与足迹，并替换为所选备份内容。"),
            confirmTitle: NeiroLocalization.string("覆盖恢复")
        ) {
            guard let url = pendingBackupImportURL else { return }
            pendingBackupImportURL = nil
            handleImportBackup(url)
        }
        .sheet(isPresented: $showShareSheet) {
            if let url = backupFileURL {
                BackupShareSheet(items: [url])
                    .tint(.blue)
            }
        }
        .sheet(isPresented: $showFileImporter) {
            BackupDocumentPicker(onPick: { url in
                showFileImporter = false
                discardPendingBackupImport()
                pendingBackupImportURL = url
            }, onCancel: {
                showFileImporter = false
            })
            .tint(.blue)
        }
    }

    // MARK: - 存储概览

    private var overviewSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionLabel("存储概览")
            overviewHeroCard
        }
        .padding(.horizontal, 20)
    }

    @ViewBuilder
    private var overviewHeroCard: some View {
        let snap = service.currentSnapshot
        let phase = StoragePresentation.phase(
            snapshot: snap, isRefreshing: isRefreshing, isClearing: isClearing)
        let totalText = overviewTotalText(snap: snap, phase: phase)
        let unknown = (snap == nil)

        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                Text("已纳管存储")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(NeiroTheme.textSecondary)
                Spacer()
                if isRefreshing || isClearing {
                    NeiroSkeletonBlock(cornerRadius: 4)
                        .frame(width: 48, height: 12)
                }
            }

            VStack(spacing: 8) {
                if unknown && (isRefreshing || isClearing) {
                    NeiroSkeletonBlock(cornerRadius: 8)
                        .frame(width: 124, height: totalFontSize)
                        .accessibilityLabel(NeiroLocalization.string("已纳管存储：正在统计"))
                } else {
                    Text(totalText)
                        .font(.system(size: totalFontSize, weight: .bold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                        .foregroundStyle(unknown ? NeiroTheme.textSecondary : NeiroTheme.textPrimary)
                        .accessibilityLabel(String(format: NeiroLocalization.string("已纳管存储：%@"), totalText))
                }
                if phase == .partial {
                    Text("部分用量未知")
                        .font(.caption2)
                        .foregroundStyle(NeiroTheme.textTertiary)
                }
            }
            .frame(maxWidth: .infinity)

            if unknown && (isRefreshing || isClearing) {
                NeiroSkeletonBlock(cornerRadius: 4)
                    .frame(height: 9)
            } else {
                storageBar(snapshot: snap)
            }

            storageLegends(snapshot: snap)
        }
        .padding(16)
        .neiroCardSurface(cornerRadius: 12)
    }

    private func overviewTotalText(snap: StorageSnapshot?, phase: StoragePresentation.Phase) -> String {
        switch phase {
        case .unknown, .loading:
            return NeiroLocalization.string("用量未知")
        case .clearing, .success, .partial:
            guard let snap else { return NeiroLocalization.string("用量未知") }
            return ByteFormatter.humanReadable(snap.aggregate().knownBytes + bookmarkBytes)
        }
    }

    /// 四段存储容量条，按类别语义着色。
    @ViewBuilder
    private func storageBar(snapshot: StorageSnapshot?) -> some View {
        let tempBytes = (snapshot?.measurements[.temporaryFiles]).flatMap { m -> Int64? in
            if case .value(let b) = m { return b } else { return nil }
        } ?? 0
        let audioBytes = (snapshot?.measurements[.audioCache]).flatMap { m -> Int64? in
            if case .value(let b) = m { return b } else { return nil }
        } ?? 0
        let imageBytes = (snapshot?.measurements[.imageCache]).flatMap { m -> Int64? in
            if case .value(let b) = m { return b } else { return nil }
        } ?? 0
        let localBytes: Int64 = [StorageCategory.swiftDataHistory, .avatarUserData, .subtitleUserData].reduce(bookmarkBytes) { acc, cat in
            if let m = snapshot?.measurements[cat], case .value(let b) = m { return acc + b }
            return acc
        }
        let total = (snapshot?.aggregate().knownBytes ?? 0) + bookmarkBytes

        GeometryReader { geo in
            let spacing: CGFloat = 1.5
            let nonZeroSegmentCount = [tempBytes, localBytes, audioBytes, imageBytes].filter { $0 > 0 }.count
            let usableWidth = max(0, geo.size.width - spacing * CGFloat(max(0, nonZeroSegmentCount - 1)))
            let safeTotal = max(total, 1)
            let tempW = total > 0 ? (CGFloat(tempBytes) / CGFloat(safeTotal)) * usableWidth : 0
            let localW = total > 0 ? (CGFloat(localBytes) / CGFloat(safeTotal)) * usableWidth : 0
            let audioW = total > 0 ? (CGFloat(audioBytes) / CGFloat(safeTotal)) * usableWidth : 0
            let imageW = total > 0 ? (CGFloat(imageBytes) / CGFloat(safeTotal)) * usableWidth : 0

            HStack(spacing: spacing) {
                if tempW > 0 {
                    NeiroTheme.storageTempCache
                        .frame(width: tempW)
                }
                if localW > 0 {
                    NeiroTheme.accentCrimson
                        .frame(width: localW)
                }
                if audioW > 0 {
                    NeiroTheme.storageAudioCache
                        .frame(width: audioW)
                }
                if imageW > 0 {
                    NeiroTheme.storageImageCache
                        .frame(width: imageW)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .background(NeiroTheme.controlFill)
            .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
        }
        .frame(height: 9)
    }

    /// 仅展示数值图例，不在图例内重复百分比。
    @ViewBuilder
    private func storageLegends(snapshot: StorageSnapshot?) -> some View {
        let tempText = StoragePresentation.localizedMeasurementText(snapshot?.measurements[.temporaryFiles])
        let audioText = StoragePresentation.localizedMeasurementText(snapshot?.measurements[.audioCache])
        let imageText = StoragePresentation.localizedMeasurementText(snapshot?.measurements[.imageCache])
        let localBytes: Int64 = [StorageCategory.swiftDataHistory, .avatarUserData, .subtitleUserData].reduce(bookmarkBytes) { acc, cat in
            if let m = snapshot?.measurements[cat], case .value(let b) = m { return acc + b }
            return acc
        }
        let localText = ByteFormatter.humanReadable(localBytes)

        LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 8) {
            legendItem(name: "临时缓存", value: tempText, color: NeiroTheme.storageTempCache)
            legendItem(name: "本机数据", value: localText, color: NeiroTheme.accentCrimson)
            legendItem(name: "音频缓存", value: audioText, color: NeiroTheme.storageAudioCache)
            legendItem(name: "图片缓存", value: imageText, color: NeiroTheme.storageImageCache)
        }
        .padding(.top, 2)
    }

    private func legendItem(name: LocalizedStringKey, value: String, color: Color) -> some View {
        HStack(spacing: 7) {
            RoundedRectangle(cornerRadius: 2, style: .continuous)
                .fill(color)
                .frame(width: 7, height: 7)
            Text(name)
                .font(.caption)
                .foregroundStyle(NeiroTheme.textSecondary)
            Spacer()
            Text(value)
                .font(.caption.weight(.semibold).monospacedDigit())
                .foregroundStyle(NeiroTheme.textPrimary)
        }
    }

    // MARK: - 可清理缓存

    private var clearableSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionLabel("可清理缓存")
            cacheListCard
            if let feedback = clearFeedback {
                compactFeedbackRow(feedback)
            }
        }
        .padding(.horizontal, 20)
    }

    private var cacheListCard: some View {
        VStack(spacing: 0) {
            ForEach(Array(StoragePresentation.clearableCategories.enumerated()), id: \.element) { idx, category in
                cacheRow(category)
                if idx < StoragePresentation.clearableCategories.count - 1 {
                    Divider().padding(.leading, 52)
                }
            }
        }
        .neiroCardSurface(cornerRadius: 12)
    }

    @ViewBuilder
    private func cacheRow(_ category: StorageCategory) -> some View {
        let measurement = service.currentSnapshot?.measurements[category]
        let ratioText = StoragePresentation.ratioText(snapshot: service.currentSnapshot, category: category)
        let clearability = service.clearability(of: category)
        let isClearable = clearability == .clearable
        let hasBytes: Bool = {
            if let measurement, case .value(let b) = measurement { return b > 0 }
            return false
        }()

        HStack(spacing: 12) {
            Image(systemName: StoragePresentation.categoryIcon(category))
                .font(.system(size: 20))
                .foregroundStyle(NeiroTheme.accentText)
                .frame(width: 24, height: 24)

            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(StoragePresentation.localizedCategoryLabel(category))
                        .font(.body.weight(.semibold))
                        .foregroundStyle(NeiroTheme.textPrimary)
                    Text(cacheRowDetail(measurement, ratioText: ratioText))
                        .font(.caption.weight(.semibold).monospacedDigit())
                        .foregroundStyle(NeiroTheme.textSecondary)
                }
                if let subtitle = cacheRowSubtitle(category) {
                    Text(subtitle)
                        .font(.caption2)
                        .foregroundStyle(NeiroTheme.textTertiary)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if isClearable {
                cacheRowActionButton(category, isEnabled: hasBytes)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 13)
        .frame(minHeight: 52)
    }

    private func cacheRowSubtitle(_ category: StorageCategory) -> String? {
        switch category {
        case .audioCache:
            let detail = audioCacheDetail
            guard detail.ready else {
                // 扫描完成前占位，避免在 SwiftUI body 中同步遍历磁盘清单造成主线程卡顿。
                return String(format: NeiroLocalization.string("试听缓存 %@ • 离线下载 %@"), "—", "—")
            }
            return String(format: NeiroLocalization.string("试听缓存 %@ • 离线下载 %@"),
                          ByteFormatter.humanReadable(detail.unretained),
                          ByteFormatter.humanReadable(detail.retained))
        default:
            return nil
        }
    }

    private func cacheRowActionButton(_ category: StorageCategory, isEnabled: Bool) -> some View {
        Button {
            beginClear(category)
        } label: {
            Text("清理")
                .font(.caption.weight(.semibold))
                .foregroundStyle(isEnabled ? Color.white : NeiroTheme.textTertiary)
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
                .background(
                    isEnabled ? NeiroTheme.accentCrimson : NeiroTheme.controlFill,
                    in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                )
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled || isClearing || isRefreshing || isPreparingClear)
        .accessibilityLabel(String(format: NeiroLocalization.string("清理%@"),
                                   StoragePresentation.localizedCategoryLabel(category)))
    }

    private func cacheRowDetail(_ measurement: CategoryMeasurement?, ratioText: String?) -> String {
        if case .failed? = measurement { return NeiroLocalization.string("扫描失败，用量未知") }
        let m = StoragePresentation.localizedMeasurementText(measurement)
        return ratioText.map { "\(m) · \($0)" } ?? m
    }

    @ViewBuilder
    private func compactFeedbackRow(_ feedback: StoragePresentation.ClearFeedback) -> some View {
        let category = clearFeedbackCategory ?? .imageCache
        switch feedback {
        case .cleared(let bytes):
            HStack(spacing: 8) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(NeiroTheme.accentText)
                Text(StoragePresentation.localizedFeedbackText(.cleared(bytes), category: category,
                                                              retainedCount: category == .audioCache ? pendingRetainedCount : 0))
                    .font(.caption)
                    .foregroundStyle(NeiroTheme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity, alignment: .center)
        case .failed:
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(NeiroTheme.accentText)
                Text(String(format: NeiroLocalization.string("清空%@失败，请重试"),
                            StoragePresentation.localizedCategoryLabel(category)))
                    .font(.caption)
                    .foregroundStyle(NeiroTheme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .multilineTextAlignment(.center)
                Button {
                    beginClear(category)
                } label: {
                    Text("重试")
                }
                .buttonStyle(NeiroTextActionStyle())
                .disabled(isClearing || isPreparingClear)
            }
            .frame(maxWidth: .infinity, alignment: .center)
        }
    }

    // MARK: - 本机数据

    private var localDataSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionLabel("本机数据")
            localDataGrid
            backupMigrationCard
        }
        .padding(.horizontal, 20)
    }

    @ViewBuilder
    private var localDataGrid: some View {
        if dynamicTypeSize.isAccessibilitySize {
            VStack(spacing: 10) {
                localDataCard(
                    title: "收听历史",
                    category: .swiftDataHistory,
                    subtitle: historySubtitleText
                )
                localDataBookmarkCard
                localDataCard(
                    title: "账户头像",
                    category: .avatarUserData,
                    subtitle: NeiroLocalization.string("本地隔离 • 裁切头像")
                )
                localDataSubtitleCard
            }
        } else {
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10) {
                localDataCard(
                    title: "收听历史",
                    category: .swiftDataHistory,
                    subtitle: historySubtitleText
                )
                localDataBookmarkCard
                localDataCard(
                    title: "账户头像",
                    category: .avatarUserData,
                    subtitle: NeiroLocalization.string("本地隔离 • 裁切头像")
                )
                localDataSubtitleCard
            }
        }
    }

    private func localDataCard(title: LocalizedStringKey,
                               category: StorageCategory,
                               subtitle: String) -> some View {
        let measurement = service.currentSnapshot?.measurements[category]
        let ratioText = StoragePresentation.ratioText(snapshot: service.currentSnapshot, category: category) ?? "0%"
        let mText = StoragePresentation.localizedMeasurementText(measurement)
        let ratio = service.currentSnapshot?.categoryRatio(category) ?? 0

        return VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(title)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(NeiroTheme.textSecondary)
                Spacer()
                Text(ratioText)
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(Color.white)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(NeiroTheme.accentCrimson, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
            }

            Text(mText)
                .font(.system(size: 19, weight: .bold).monospacedDigit())
                .foregroundStyle(NeiroTheme.textPrimary)
                .padding(.top, 4)
                .padding(.bottom, 2)

            Text(subtitle)
                .font(.system(size: 10))
                .foregroundStyle(NeiroTheme.textTertiary)
                .lineLimit(1)

            Spacer(minLength: 8)

            GeometryReader { geo in
                let w = geo.size.width
                HStack(spacing: 0) {
                    RoundedRectangle(cornerRadius: 1, style: .continuous)
                        .fill(NeiroTheme.accentCrimson)
                        .frame(width: max(0, min(w, w * CGFloat(ratio))), height: 2)
                    Spacer(minLength: 0)
                }
            }
            .frame(height: 2)
            .background(NeiroTheme.controlFill)
        }
        .padding(.horizontal, 14)
        .padding(.top, 13)
        .padding(.bottom, 12)
        .frame(minHeight: 96)
        .neiroCardSurface(cornerRadius: 12)
    }

    private var localDataBookmarkCard: some View {
        let byteCount = bookmarkBytes
        let total = (service.currentSnapshot?.aggregate().knownBytes ?? 0) + byteCount
        let ratio = total > 0 ? Double(byteCount) / Double(total) : 0
        let pct = Int((ratio * 100).rounded())
        let ratioText = "\(max(pct, byteCount > 0 ? 1 : 0))%"

        return VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("音频拾忆")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(NeiroTheme.textSecondary)
                Spacer()
                Text(ratioText)
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(Color.white)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(NeiroTheme.accentCrimson, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
            }

            Text(ByteFormatter.humanReadable(byteCount))
                .font(.system(size: 19, weight: .bold).monospacedDigit())
                .foregroundStyle(NeiroTheme.textPrimary)
                .padding(.top, 4)
                .padding(.bottom, 2)

            Text(NeiroLocalization.string("片段循环 • 拾忆收藏"))
                .font(.system(size: 10))
                .foregroundStyle(NeiroTheme.textTertiary)
                .lineLimit(1)

            Spacer(minLength: 8)

            GeometryReader { geo in
                let w = geo.size.width
                HStack(spacing: 0) {
                    RoundedRectangle(cornerRadius: 1, style: .continuous)
                        .fill(NeiroTheme.accentCrimson)
                        .frame(width: max(0, min(w, w * CGFloat(ratio))), height: 2)
                    Spacer(minLength: 0)
                }
            }
            .frame(height: 2)
            .background(NeiroTheme.controlFill)
        }
        .padding(.horizontal, 14)
        .padding(.top, 13)
        .padding(.bottom, 12)
        .frame(minHeight: 96)
        .neiroCardSurface(cornerRadius: 12)
    }

    private var localDataSubtitleCard: some View {
        let folders = SubtitleLibraryStore.shared.browseProjection.folders.count
        let assets = SubtitleLibraryStore.shared.snapshot.assets.count
        let subtitleText = String(format: NeiroLocalization.string("%lld部 • %lld份"),
                                  Int64(folders), Int64(assets))
        return localDataCard(
            title: "本地字幕",
            category: .subtitleUserData,
            subtitle: subtitleText
        )
    }

    // MARK: - 备份恢复

    private var backupMigrationCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Text(NeiroLocalization.string("备份恢复"))
                    .font(.body.weight(.semibold))
                    .foregroundStyle(NeiroTheme.textPrimary)

                if let message = backupFeedbackMessage {
                    Spacer()
                    Text(message)
                        .font(.caption2)
                        .foregroundStyle(NeiroTheme.textTertiary)
                        .lineLimit(1)
                }
            }

            HStack(spacing: 10) {
                Button {
                    performExportBackup()
                } label: {
                    HStack(spacing: 4) {
                        if isExportingBackup {
                            NeiroSkeletonBlock(cornerRadius: 4)
                                .frame(width: 10, height: 10)
                        } else {
                            Image(systemName: "square.and.arrow.up")
                                .font(.system(size: 11, weight: .bold))
                        }
                        Text(NeiroLocalization.string("导出备份"))
                            .font(.caption.weight(.semibold))
                    }
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                    .background(
                        NeiroTheme.accentCrimson,
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                    )
                }
                .buttonStyle(.plain)
                .disabled(isExportingBackup || isRestoringBackup)

                Button {
                    showFileImporter = true
                } label: {
                    HStack(spacing: 4) {
                        if isRestoringBackup {
                            NeiroSkeletonBlock(cornerRadius: 4)
                                .frame(width: 10, height: 10)
                        } else {
                            Image(systemName: "square.and.arrow.down")
                                .font(.system(size: 11, weight: .bold))
                        }
                        Text(NeiroLocalization.string("导入恢复"))
                            .font(.caption.weight(.semibold))
                    }
                    .foregroundStyle(NeiroTheme.textPrimary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                    .background(
                        NeiroTheme.controlFill,
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                    )
                }
                .buttonStyle(.plain)
                .disabled(isExportingBackup || isRestoringBackup)
            }
        }
        .padding(14)
        .neiroCardSurface(cornerRadius: 12)
    }

    private func performExportBackup() {
        guard !isExportingBackup else { return }
        isExportingBackup = true
        backupFeedbackMessage = nil
        Task {
            do {
                let result = try await NeiroDataBackupService.shared.createBackup(persistenceStore: persistenceStore)
                self.backupFileURL = result.fileURL
                self.isExportingBackup = false
                self.showShareSheet = true
                self.backupFeedbackMessage = String(format: NeiroLocalization.string("备份完成 (%@)"),
                                                   ByteFormatter.humanReadable(result.fileSize))
            } catch {
                self.isExportingBackup = false
                self.backupFeedbackMessage = NeiroLocalization.string("导出失败，请重试")
            }
        }
    }

    private func handleImportBackup(_ url: URL) {
        isRestoringBackup = true
        backupFeedbackMessage = nil
        Task {
            defer {
                try? FileManager.default.removeItem(at: url)
            }
            do {
                let restoreResult = try await NeiroDataBackupService.shared.restore(from: url, persistenceStore: persistenceStore)
                self.isRestoringBackup = false
                self.backupFeedbackMessage = String(
                    format: NeiroLocalization.string("已恢复 %d 项打点 · %d 条历史"),
                    restoreResult.restoredBookmarks,
                    restoreResult.restoredHistories
                )
                await refresh()
                await loadHistoryMetrics()
            } catch {
                self.isRestoringBackup = false
                self.backupFeedbackMessage = NeiroLocalization.string("导入恢复失败，文件可能已损坏")
            }
        }
    }

    private func discardPendingBackupImport() {
        if let pending = pendingBackupImportURL {
            pendingBackupImportURL = nil
            try? FileManager.default.removeItem(at: pending)
        }
    }

    private func loadHistoryMetrics() async {
        guard let store = persistenceStore else { return }
        let workCount = (try? await store.countHistories().get()) ?? 0
        let histories = await store.fetchRecentHistories(limit: 500)
        let trackCount = histories.reduce(0) { $0 + ($1.queueCount > 0 ? $1.queueCount : 1) }
        historyWorkCount = max(workCount, 0)
        historyTrackCount = max(trackCount, historyWorkCount)
    }

    private var historySubtitleText: String {
        String(format: NeiroLocalization.string("%lld部 • %lld轨"),
                      Int64(historyWorkCount), Int64(historyTrackCount))
    }

    // MARK: - 缓存策略

    private var policySection: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionLabel("缓存策略")
            policyCard
        }
        .padding(.horizontal, 20)
    }

    private var policyCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            capacityBlock
            Divider().padding(.horizontal, 16)
            retentionRow
        }
        .padding(16)
        .neiroCardSurface(cornerRadius: 12)
    }

    @ViewBuilder
    private var capacityBlock: some View {
        let options = AudioCacheCapacity.optionsBytes
        let lastIndex = max(options.count - 1, 1)
        let currentIndex = AudioCacheCapacity.optionIndexOrDefault(forBytes: audioCacheSettings.capacity.bytes)
        VStack(spacing: 8) {
            Text("缓存容量上限")
                .font(.body.weight(.semibold))
                .foregroundStyle(NeiroTheme.textPrimary)
                .frame(maxWidth: .infinity, alignment: .leading)
            Text(AudioCacheSettingsPresentation.capacityText(audioCacheSettings.capacity.bytes))
                .font(.system(size: 26, weight: .bold))
                .foregroundStyle(NeiroTheme.accentText)
                .frame(maxWidth: .infinity)
            Slider(value: Binding(
                get: { Double(currentIndex) },
                set: { newValue in
                    let index = Int(newValue.rounded())
                    guard index >= 0, index < options.count else { return }
                    if let cap = AudioCacheCapacity(bytes: options[index]) {
                        audioCacheSettings.setCapacity(cap)
                    }
                }
            ), in: 0...Double(lastIndex), step: 1)
            .tint(NeiroTheme.accentCrimson)
            HStack {
                Text(AudioCacheSettingsPresentation.capacityText(AudioCacheCapacity.minimumOptionBytes))
                    .font(.caption2)
                    .foregroundStyle(NeiroTheme.textTertiary)
                Spacer()
                Text(AudioCacheSettingsPresentation.capacityText(AudioCacheCapacity.maximumOptionBytes))
                    .font(.caption2)
                    .foregroundStyle(NeiroTheme.textTertiary)
            }
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private var retentionRow: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("缓存保留期")
                .font(.body.weight(.semibold))
                .foregroundStyle(NeiroTheme.textPrimary)
            retentionButtons
        }
        .padding(.vertical, 12)
    }

    private var retentionButtons: some View {
        HStack(spacing: 4) {
            ForEach(AudioCacheSettingsPresentation.retentionOptions, id: \.self) { option in
                let isSelected = audioCacheSettings.retention == option
                Button {
                    guard option.isValid else { return }
                    audioCacheSettings.setRetention(option)
                } label: {
                    Text(AudioCacheSettingsPresentation.localizedRetentionText(option))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(isSelected ? .white : NeiroTheme.textSecondary)
                        .lineLimit(1)
                        .padding(.vertical, 6)
                        .frame(maxWidth: .infinity, minHeight: 32)
                        .background(isSelected ? NeiroTheme.accent : NeiroTheme.controlFill,
                                    in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .frame(maxWidth: .infinity, alignment: .center)
    }

    private func sectionLabel(_ key: LocalizedStringKey) -> some View {
        Text(key)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(NeiroTheme.textSecondary)
            .padding(.horizontal, 4)
    }

    // MARK: - 生命周期动作

    private func refresh() async {
        isRefreshing = true
        let gen = activityGeneration
        defer {
            if gen == activityGeneration { isRefreshing = false }
        }
        async let scan: Void = { _ = await service.refresh() }()
        async let metrics: Void = loadHistoryMetrics()
        async let audioDetail: Void = loadAudioCacheDetail()
        async let bookmarks: Void = loadBookmarkBytes()
        _ = await (scan, metrics, audioDetail, bookmarks)
    }

    private func loadBookmarkBytes() async {
        let gen = activityGeneration
        let measured = await Task.detached(priority: .utility) {
            StorageAccountingService.measureSoundBookmarkBytes()
        }.value
        guard gen == activityGeneration else { return }
        bookmarkBytes = max(0, measured)
    }

    /// 在后台队列完成磁盘清单扫描；body 只读取已就绪的内存结果。
    private func loadAudioCacheDetail() async {
        guard let cache = audioDiskCache else {
            audioCacheDetail = (0, 0, true)
            return
        }
        let gen = activityGeneration
        let measured = await Task.detached(priority: .utility) {
            let unretained = cache.clearEstimate()?.unretainedBytes ?? 0
            let total = (try? cache.currentCachedBytes()) ?? 0
            return (unretained, max(0, total - unretained))
        }.value
        guard gen == activityGeneration else { return }
        audioCacheDetail = (measured.0, measured.1, true)
    }

    private func beginClear(_ category: StorageCategory) {
        guard !isPreparingClear, !isClearing else { return }
        guard category == .audioCache, let cache = audioDiskCache else {
            clearConfirmMessage = StoragePresentation.localizedClearConfirmTitle(category)
            pendingRetainedCount = 0
            pendingClearCategory = category
            return
        }
        isPreparingClear = true
        let gen = activityGeneration
        Task {
            let estimate = await Task.detached(priority: .utility) { cache.clearEstimate() }.value
            guard gen == activityGeneration else { return }
            isPreparingClear = false
            guard let estimate else {
                clearConfirmMessage = StoragePresentation.localizedClearConfirmTitle(category)
                pendingRetainedCount = 0
                pendingClearCategory = category
                return
            }
            clearConfirmMessage = String(format: NeiroLocalization.string("将释放 %@，锁定 %lld 轨保留"),
                                         ByteFormatter.humanReadable(estimate.unretainedBytes),
                                         Int64(estimate.retainedCount))
            pendingRetainedCount = estimate.retainedCount
            pendingClearCategory = category
        }
    }

    private func performClear(_ category: StorageCategory, generation gen: UInt64) async {
        guard !Task.isCancelled, gen == activityGeneration else { return }
        isClearing = true
        clearFeedback = nil
        clearFeedbackCategory = category
        defer {
            if !Task.isCancelled, gen == activityGeneration {
                isClearing = false
            }
        }
        do {
            let result = try await clearResult(for: category)
            if Task.isCancelled || gen != activityGeneration { return }
            switch result {
            case .cleared(let bytes):
                clearFeedback = .cleared(bytes)
            case .rejectedReadOnly:
                clearFeedback = .failed
            }
        } catch {
            if Task.isCancelled || gen != activityGeneration { return }
            clearFeedback = .failed
        }
    }

    private func clearResult(for category: StorageCategory) async throws -> ClearResult {
        guard category == .audioCache else {
            return try await service.clear(category: category)
        }
        guard let cache = audioDiskCache else { throw ClearError.coordination }
        service.cancel()
        let clearedKeys = await Task.detached(priority: .utility) {
            ((try? cache.listAllManifests()) ?? []).filter { !$0.isUserRetained }.map(\.key)
        }.value
        let freed = try await Task.detached(priority: .utility) { try cache.clearAllUnretained() }.value
        audioCacheProgressStore?.remove(keys: clearedKeys)
        _ = await service.refresh()
        await loadAudioCacheDetail()
        return .cleared(freed)
    }
}

// MARK: - 展示策略

internal enum StoragePresentation {
    enum StorageLayoutMode { case regular, accessibility }

    static func layoutMode(for size: DynamicTypeSize) -> StorageLayoutMode {
        size.isAccessibilitySize ? .accessibility : .regular
    }

    static let clearableCategories: [StorageCategory] = [.imageCache, .audioCache, .temporaryFiles]

    static let readOnlyCategories: [StorageCategory] = [.subtitleUserData, .avatarUserData, .swiftDataHistory]

    static func clearConfirmTitle(_ category: StorageCategory) -> String {
        switch category {
        case .imageCache: return "将清空图片缓存，不影响账户数据、播放记录和本地字幕"
        case .audioCache: return "将清空音频缓存，锁定保留的音轨不会被清除"
        case .temporaryFiles: return "清理 HTTP 缓存与 24 小时前未使用的临时文件。保留账户数据、头像、收听历史和本地字幕。"
        default: return ""
        }
    }

    static func clearConfirmAction(_ category: StorageCategory) -> String {
        switch category {
        case .imageCache: return "清空图片缓存"
        case .audioCache: return "清空音频缓存"
        case .temporaryFiles: return "清理旧缓存"
        default: return "清空"
        }
    }

    static func categoryLabel(_ category: StorageCategory) -> String {
        switch category {
        case .imageCache: return "图片缓存"
        case .audioCache: return "音频缓存"
        case .temporaryFiles: return "临时缓存"
        case .avatarUserData: return "账户头像"
        case .swiftDataHistory: return "收听历史"
        case .subtitleUserData: return "本地字幕"
        }
    }

    static func localizedCategoryLabel(_ category: StorageCategory) -> String {
        NeiroLocalization.string(categoryLabel(category))
    }

    static func localizedClearConfirmTitle(_ category: StorageCategory) -> String {
        NeiroLocalization.string(clearConfirmTitle(category))
    }

    static func localizedClearConfirmAction(_ category: StorageCategory) -> String {
        NeiroLocalization.string(clearConfirmAction(category))
    }

    static func categoryIcon(_ category: StorageCategory) -> String {
        switch category {
        case .imageCache: return "photo.stack"
        case .audioCache: return "music.note"
        case .temporaryFiles: return "tray"
        case .avatarUserData: return "person.crop.circle"
        case .swiftDataHistory: return "clock"
        case .subtitleUserData: return "captions.bubble"
        }
    }

    static func categoryHint(_ category: StorageCategory) -> String? {
        switch category {
        case .swiftDataHistory:
            return "在收听统计页管理播放数据"
        case .subtitleUserData:
            return "在本地字幕中管理，清缓存时保留"
        case .temporaryFiles:
            return "HTTP 缓存与临时目录，不含 App 本体；仅清理旧文件，近期或无法确认的文件会保留"
        default:
            return nil
        }
    }

    static func localizedCategoryHint(_ category: StorageCategory) -> String? {
        categoryHint(category).map { NeiroLocalization.string($0) }
    }

    enum Phase: Equatable {
        case unknown
        case loading
        case success
        case partial
        case clearing
    }

    static func phase(snapshot: StorageSnapshot?, isRefreshing: Bool, isClearing: Bool) -> Phase {
        if isClearing { return .clearing }
        guard let snap = snapshot else {
            return isRefreshing ? .loading : .unknown
        }
        return snap.aggregate().completeness == .complete ? .success : .partial
    }

    static func totalText(snapshot: StorageSnapshot?) -> String {
        guard let snap = snapshot else { return "用量未知" }
        return ByteFormatter.humanReadable(snap.aggregate().knownBytes)
    }

    static func isPartial(snapshot: StorageSnapshot?) -> Bool {
        guard let snap = snapshot else { return false }
        return snap.aggregate().completeness == .partial
    }

    static func measurementText(_ measurement: CategoryMeasurement?) -> String {
        switch measurement {
        case .value(let bytes): return ByteFormatter.humanReadable(bytes)
        case .missing: return "0 B"
        case .failed: return "用量未知"
        case .none: return "用量未知"
        }
    }

    static func localizedMeasurementText(_ measurement: CategoryMeasurement?) -> String {
        switch measurement {
        case .value(let bytes): return ByteFormatter.humanReadable(bytes)
        case .missing: return "0 B"
        case .failed, .none: return NeiroLocalization.string("用量未知")
        }
    }

    static func isMeasurementUnknown(_ measurement: CategoryMeasurement?) -> Bool {
        switch measurement {
        case .failed, .none: return true
        default: return false
        }
    }

    static func ratioText(snapshot: StorageSnapshot?, category: StorageCategory) -> String? {
        guard let snap = snapshot, let ratio = snap.categoryRatio(category) else { return nil }
        let pct = Int((ratio * 100).rounded())
        return "\(pct)%"
    }

    enum ClearFeedback: Equatable {
        case cleared(Int64)
        case failed
    }

    static func feedbackText(_ feedback: ClearFeedback) -> String {
        feedbackText(feedback, category: .imageCache)
    }

    static func feedbackText(_ feedback: ClearFeedback, category: StorageCategory,
                             retainedCount: Int = 0) -> String {
        let name = categoryLabel(category)
        if category == .temporaryFiles {
            switch feedback {
            case .cleared(let bytes):
                return bytes > 0 ? "已清理 \(ByteFormatter.humanReadable(bytes))" : "没有可清理的旧缓存"
            case .failed: return "清理未完成，请重试"
            }
        }
        switch feedback {
        case .cleared(let bytes):
            if category == .audioCache, retainedCount > 0 {
                return "已释放 \(ByteFormatter.humanReadable(bytes))，锁定 \(retainedCount) 轨保留"
            }
            return bytes > 0 ? "已清空\(name)，释放 \(ByteFormatter.humanReadable(bytes))" : "\(name)已是空的"
        case .failed:
            return "清空\(name)失败，请重试"
        }
    }

    static func localizedFeedbackText(_ feedback: ClearFeedback,
                                      category: StorageCategory,
                                      retainedCount: Int = 0) -> String {
        switch feedback {
        case .cleared(let bytes):
            if category == .audioCache, retainedCount > 0 {
                return String(format: NeiroLocalization.string("已释放 %@，锁定 %lld 轨保留"),
                             ByteFormatter.humanReadable(bytes),
                             Int64(retainedCount))
            } else {
                return String(format: NeiroLocalization.string("已清空%@，释放 %@"),
                             localizedCategoryLabel(category),
                             ByteFormatter.humanReadable(bytes))
            }
        case .failed:
            return String(format: NeiroLocalization.string("清空%@失败，请重试"),
                         localizedCategoryLabel(category))
        }
    }
}

/// 提供容量、保留期与缓存策略文案，容量合法性与档位映射由领域类型维护。
internal enum AudioCacheSettingsPresentation {

    /// 按十进制 MB 或 GB 显示容量，合法档位均为整数 MB。
    static func capacityText(_ bytes: Int64) -> String {
        let mb = bytes / 1_000_000
        if mb < 1000 { return "\(mb) MB" }
        let gb = Double(mb) / 1000.0
        if gb == gb.rounded() { return "\(Int(gb)) GB" }
        var s = String(format: "%.2f", gb)
        while s.hasSuffix("0") { s.removeLast() }
        if s.hasSuffix(".") { s.removeLast() }
        return "\(s) GB"
    }

    /// 档位范围文案：由首末档位派生并走语言表，档位表调整后自动跟进。
    static func capacityRangeText() -> String {
        String(format: NeiroLocalization.string("%@ 至 %@"),
               capacityText(AudioCacheCapacity.minimumOptionBytes),
               capacityText(AudioCacheCapacity.maximumOptionBytes))
    }

    /// 仅从允许的天数构造保留期选项，避免任意整数成为有效清理策略。
    static let retentionOptions: [AudioCacheRetention] = {
        var options: [AudioCacheRetention] = [.unlimited]
        options.append(contentsOf: [1, 3, 7, 14, 30, 90].compactMap(AudioCacheRetention.init(days:)))
        return options
    }()

    /// 保留期显示文案：不限 / N 天。非法 `.days(d)` 显示「无效设置」。
    static func retentionText(_ option: AudioCacheRetention) -> String {
        switch option {
        case .unlimited: return "不限"
        case .days(let d):
            return AudioCacheRetention.allowedDays.contains(d) ? "\(d) 天" : "无效设置"
        }
    }

    /// 按应用内语言解析保留期显示文案。
    static func localizedRetentionText(_ option: AudioCacheRetention) -> String {
        switch option {
        case .unlimited:
            return NeiroLocalization.string("不限")
        case .days(let d):
            guard AudioCacheRetention.allowedDays.contains(d) else {
                return NeiroLocalization.string("无效设置")
            }
            return String(format: NeiroLocalization.string("%lld 天"), d)
        }
    }

    static func policyInfoText() -> String {
        "容量超限或保留期到期，任一条件满足即触发清理。超容后清理至设定容量的 85%。"
    }

    static func policyFootNote() -> String {
        "自动清理会在 App 启动、缓存写入、播放结束或打开本页等时机执行。"
    }
}

// MARK: - 字节格式化

/// 字节转人类可读字符串：B / KB / MB / GB（十进制 1000 进位）。
enum ByteFormatter {
    static func humanReadable(_ bytes: Int64) -> String {
        if bytes <= 0 { return "0 B" }
        let units: [(String, Double)] = [
            ("GB", 1_000_000_000),
            ("MB", 1_000_000),
            ("KB", 1_000),
            ("B", 1)
        ]
        for (i, unit) in units.enumerated() {
            let (suffix, threshold) = unit
            if Double(bytes) >= threshold {
                if i == units.count - 1 {
                    return "\(bytes) B"
                }
                let value = Double(bytes) / threshold
                if i > 0, shouldCarryUp(value) {
                    let nextUnit = units[i - 1]
                    let nextValue = Double(bytes) / nextUnit.1
                    return formatValue(nextValue, suffix: nextUnit.0)
                }
                return formatValue(value, suffix: suffix)
            }
        }
        return "\(bytes) B"
    }

    private static func shouldCarryUp(_ value: Double) -> Bool {
        if value >= 10 {
            return value.rounded() >= 1000
        }
        return (value * 10).rounded() >= 10000
    }

    private static func formatValue(_ value: Double, suffix: String) -> String {
        if value < 10 {
            let rounded = (value * 10).rounded() / 10
            if rounded >= 10 {
                return "\(Int(rounded)) \(suffix)"
            }
            return "\(String(format: "%.1f", rounded)) \(suffix)"
        }
        return "\(Int(value.rounded())) \(suffix)"
    }
}

// MARK: - 备份分享表单

private struct BackupShareSheet: UIViewControllerRepresentable {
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

// MARK: - 备份文档导入选择器

private struct BackupDocumentPicker: UIViewControllerRepresentable {
    let onPick: (URL) -> Void
    let onCancel: () -> Void

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.item], asCopy: true)
        picker.allowsMultipleSelection = false
        picker.shouldShowFileExtensions = true
        picker.view.tintColor = .systemBlue
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ picker: UIDocumentPickerViewController, context: Context) {
        picker.view.tintColor = .systemBlue
        context.coordinator.onPick = onPick
        context.coordinator.onCancel = onCancel
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(onPick: onPick, onCancel: onCancel)
    }

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        var onPick: (URL) -> Void
        var onCancel: () -> Void
        private var completed = false

        init(onPick: @escaping (URL) -> Void, onCancel: @escaping () -> Void) {
            self.onPick = onPick
            self.onCancel = onCancel
        }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            guard !completed else { return }
            completed = true
            guard let url = urls.first else { onCancel(); return }
            onPick(url)
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            guard !completed else { return }
            completed = true
            onCancel()
        }
    }
}
