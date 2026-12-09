import SwiftUI

/// 原生半屏可拖拽导入说明弹窗：按问题类别精简归类，超过单页时使用数字分页栏，无冗余展开/收起按钮。
struct SubtitleImportDiagnosticsView: View {
    let diagnostics: [SubtitleImportDiagnostic]
    var onOpenWorkByRJ: ((String) -> Void)? = nil
    var onAssociateRJ: ((String) -> Void)? = nil

    @State private var selectedCategory: Category = .all
    @State private var page = 1
    @State private var pageSize = 20
    @State private var expandedIndices: Set<Int> = []

    enum Category: String, CaseIterable, Identifiable {
        case all, encoding, association, skipped

        var id: String { rawValue }

        var title: LocalizedStringKey {
            switch self {
            case .all: return "全部"
            case .encoding: return "编码"
            case .association: return "关联"
            case .skipped: return "跳过"
            }
        }
    }

    private struct Entry: Identifiable {
        let id: Int
        let category: Category
        let diagnostic: SubtitleImportDiagnostic
        let fileName: String
        let scopeText: String
        let conciseTag: String
        let detectedRJ: String?
    }

    private var entries: [Entry] {
        diagnostics.enumerated().map { index, item in
            let cat = classify(item.message)
            let fileName = (item.path as NSString).lastPathComponent
            let parent = (item.path as NSString).deletingLastPathComponent
            let detectedRJ = SubtitleRJ.extract(from: item.path).first
            let scope = detectedRJ ?? (parent.isEmpty ? item.message : parent)
            let tag: String
            switch cat {
            case .encoding: tag = "需选编码"
            case .association: tag = "需关联"
            case .skipped: tag = skippedTypeLabel(for: fileName)
            case .all: tag = ""
            }
            return Entry(
                id: index,
                category: cat,
                diagnostic: item,
                fileName: fileName.isEmpty ? item.path : fileName,
                scopeText: scope,
                conciseTag: tag,
                detectedRJ: detectedRJ
            )
        }
    }

    var body: some View {
        let allEntries = entries
        let counts: [Category: Int] = [
            .all: allEntries.count,
            .encoding: allEntries.filter { $0.category == .encoding }.count,
            .association: allEntries.filter { $0.category == .association }.count,
            .skipped: allEntries.filter { $0.category == .skipped }.count
        ]
        let filtered = selectedCategory == .all
            ? allEntries
            : allEntries.filter { $0.category == selectedCategory }
        let pagination = SubtitleWorkPage(itemCount: filtered.count, page: page, pageSize: pageSize)
        let visible = Array(filtered[pagination.range])

        VStack(spacing: 12) {
            Text("导入说明")
                .font(.headline)
                .foregroundStyle(NeiroTheme.textPrimary)
                .padding(.top, 18)

            categoryBar(counts: counts)

            PagedScrollView(page: "\(pagination.number):\(pageSize):\(selectedCategory.rawValue)") {
                LazyVStack(alignment: .leading, spacing: 12) {
                    if visible.isEmpty {
                        InlineEmptyState(title: "暂无记录", systemImage: "checkmark.circle")
                    } else {
                        VStack(spacing: 0) {
                            ForEach(Array(visible.enumerated()), id: \.element.id) { index, entry in
                                diagnosticRow(entry)
                                if index < visible.count - 1 {
                                    Divider().padding(.leading, 14)
                                }
                            }
                        }
                        .neiroCardSurface(cornerRadius: 12)

                        NumericPaginationBar(page: $page,
                                             totalPages: pagination.totalPages,
                                             pageSize: $pageSize,
                                             totalCount: filtered.count)
                            .accessibilityIdentifier("subtitles.import.diagnostics.pagination")
                    }
                }
                .padding(.bottom, 20)
            }
            .scrollIndicators(.hidden)
            .scrollBounceBehavior(.basedOnSize)
        }
        .foregroundStyle(NeiroTheme.textPrimary)
        .padding(.horizontal, 20)
        .background(NeiroTheme.background)
    }

    private func categoryBar(counts: [Category: Int]) -> some View {
        HStack(spacing: 3) {
            ForEach(Category.allCases) { category in
                let isSelected = selectedCategory == category
                let count = counts[category] ?? 0
                Button {
                    selectedCategory = category
                    page = 1
                } label: {
                    HStack(spacing: 3) {
                        Text(category.title)
                        Text("\(count)")
                            .monospacedDigit()
                    }
                    .font(.caption.weight(isSelected ? .bold : .semibold))
                    .foregroundStyle(NeiroTheme.selectionForeground(isSelected))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
                    .background(
                        isSelected ? NeiroTheme.accentCrimson : Color.clear,
                        in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(3)
        .background(NeiroTheme.controlFill,
                    in: RoundedRectangle(cornerRadius: NeiroLayout.controlCornerRadius, style: .continuous))
    }

    private func diagnosticRow(_ entry: Entry) -> some View {
        let isExpanded = expandedIndices.contains(entry.id)
        let tagColor: Color = {
            switch entry.category {
            case .encoding: return NeiroTheme.warningText
            case .association: return NeiroTheme.accentText
            case .skipped, .all: return NeiroTheme.textTertiary
            }
        }()
        let canJump = (entry.category == .encoding && entry.detectedRJ != nil && onOpenWorkByRJ != nil)
            || (entry.category == .association && entry.detectedRJ != nil && onAssociateRJ != nil)

        return Button {
            if entry.category == .encoding, let rj = entry.detectedRJ, let onOpenWorkByRJ {
                onOpenWorkByRJ(rj)
            } else if entry.category == .association, let rj = entry.detectedRJ, let onAssociateRJ {
                onAssociateRJ(rj)
            } else {
                if !expandedIndices.insert(entry.id).inserted {
                    expandedIndices.remove(entry.id)
                }
            }
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(entry.fileName)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(NeiroTheme.textPrimary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text(entry.scopeText)
                            .font(.caption)
                            .monospacedDigit()
                            .foregroundStyle(NeiroTheme.textSecondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    Text(NeiroLocalization.string(entry.conciseTag))
                        .font(.caption.weight(.medium))
                        .foregroundStyle(tagColor)
                        .fixedSize()

                    if canJump {
                        Image(systemName: "chevron.right")
                            .font(.caption2)
                            .foregroundStyle(NeiroTheme.textTertiary)
                    }
                }
                if isExpanded {
                    Text(entry.diagnostic.message)
                        .font(.caption)
                        .foregroundStyle(NeiroTheme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("subtitles.import.diagnostic.\(entry.id)")
    }

    private func classify(_ message: String) -> Category {
        if message.contains("编码") || message.contains("BOM") || message.contains("UTF-8")
            || message.contains("时间") || message.contains("无效") || message.contains("规整") {
            return .encoding
        }
        if message.contains("关联") || message.contains("RJ") || message.contains("重叠")
            || message.contains("层压缩包") || message.contains("编号") {
            return .association
        }
        return .skipped
    }

    private func skippedTypeLabel(for fileName: String) -> String {
        switch (fileName as NSString).pathExtension.lowercased() {
        case "jpg", "jpeg", "png", "webp", "gif", "bmp": return "图片"
        case "mp3", "wav", "flac", "m4a", "aac", "ogg", "opus": return "音频"
        case "mp4", "mkv", "mov", "avi": return "视频"
        case "pdf": return "PDF"
        default: return "已跳过"
        }
    }
}
