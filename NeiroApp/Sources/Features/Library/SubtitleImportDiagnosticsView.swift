import SwiftUI
import UIKit

struct SubtitleImportDiagnosticsView: View {
    let diagnostics: [SubtitleImportDiagnostic]
    @Environment(\.dismiss) private var dismiss
    @State private var page = 1
    @State private var pageSize = 40

    var body: some View {
        let pagination = SubtitleWorkPage(itemCount: diagnostics.count, page: page, pageSize: pageSize)
        PagedScrollView(page: "\(pagination.number):\(pageSize)") {
            LazyVStack(alignment: .leading, spacing: 14) {
                Text("\(diagnostics.count) 条处理说明")
                    .font(.subheadline.weight(.semibold))
                ForEach(pagination.range, id: \.self) { index in
                    SubtitleImportDiagnosticRow(diagnostic: diagnostics[index])
                        .accessibilityIdentifier("subtitles.import.diagnostic.\(index)")
                }
                if !diagnostics.isEmpty {
                    NumericPaginationBar(page: $page, totalPages: pagination.totalPages, pageSize: $pageSize,
                                         totalCount: diagnostics.count)
                        .accessibilityIdentifier("subtitles.import.diagnostics.pagination")
                }
            }
            .foregroundStyle(NeiroTheme.textPrimary)
            .padding(.horizontal, 20)
            .padding(.top, TransparentHeaderStyle.secondary.slotHeight)
            .miniPlayerContentPadding()
        }
        .background(NeiroTheme.background)
        .transparentHeader(.secondary, NeiroLocalization.string("处理说明")) { dismiss() }
    }
}

struct SubtitleImportDiagnosticRow: View {
    let diagnostic: SubtitleImportDiagnostic
    var tint: Color = NeiroTheme.textSecondary

    var body: some View {
        let path = preview(diagnostic.path, limit: 240)
        let message = preview(diagnostic.message, limit: 360)
        let hasDetails = path != diagnostic.path || message != diagnostic.message
            || message.split(separator: "\n", maxSplits: 3, omittingEmptySubsequences: false).count > 3
        if hasDetails {
            NavigationLink {
                SubtitleImportDiagnosticDetailView(diagnostic: diagnostic)
            } label: { card(path: path, message: message, hasDetails: true) }
            .buttonStyle(.plain)
            .accessibilityHint("查看完整说明")
        } else {
            card(path: path, message: message, hasDetails: false)
                .accessibilityElement(children: .combine)
        }
    }

    private func card(path: String, message: String, hasDetails: Bool) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                Text(path)
                    .font(.subheadline.weight(.medium)).lineLimit(hasDetails ? 2 : nil)
                    .foregroundStyle(NeiroTheme.textPrimary)
                Text(message)
                    .font(.caption).lineLimit(hasDetails ? 3 : nil).foregroundStyle(tint)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if hasDetails {
                Image(systemName: "chevron.right").font(.caption)
                    .foregroundStyle(NeiroTheme.textTertiary)
            }
        }
        .padding(14).neiroCardSurface(cornerRadius: 14)
    }

    // 先截取文本再布局；仅用 lineLimit 仍会把整份解析错误交给文本系统。
    private func preview(_ text: String, limit: Int) -> String {
        guard let end = text.index(text.startIndex, offsetBy: limit, limitedBy: text.endIndex),
              end < text.endIndex else { return text }
        return String(text[..<end]) + "…"
    }
}

struct SubtitleLookupExplanation: View {
    let message: String
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isExpanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) { isExpanded.toggle() }
            } label: {
                HStack(spacing: 12) {
                    Text("作品匹配说明").font(.callout.weight(.semibold))
                        .foregroundStyle(NeiroTheme.textPrimary)
                    Spacer(minLength: 8)
                    Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                        .font(.caption).foregroundStyle(NeiroTheme.textTertiary)
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(isExpanded ? "已展开" : "已收起")
            .accessibilityIdentifier("subtitles.lookup.explanation")
            if isExpanded {
                SubtitleLookupMessageText(message: message)
                    .frame(maxWidth: .infinity)
                    .padding(.top, 8)
                    .accessibilityIdentifier("subtitles.lookup.explanation.message")
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
        .neiroCardSurface(cornerRadius: 14)
    }
}

/// 原生文本区域独立处理纵向滚动，展开长说明时不让整页承担其高度。
private struct SubtitleLookupMessageText: UIViewRepresentable {
    let message: String

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.isEditable = false
        view.isSelectable = true
        view.isScrollEnabled = true
        view.backgroundColor = .clear
        view.textContainerInset = .zero
        view.textContainer.lineFragmentPadding = 0
        view.contentInsetAdjustmentBehavior = .never
        view.showsVerticalScrollIndicator = true
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        view.font = .preferredFont(forTextStyle: .callout)
        view.adjustsFontForContentSizeCategory = true
        view.textColor = UIColor(NeiroTheme.textSecondary)
        if view.text != message { view.text = message }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UITextView, context: Context) -> CGSize? {
        guard let width = proposal.width, width > 0 else { return nil }
        let fitting = uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
        return CGSize(width: width, height: min(240, max(44, ceil(fitting.height))))
    }
}

private struct SubtitleImportDiagnosticDetailView: View {
    let diagnostic: SubtitleImportDiagnostic
    @Environment(\.dismiss) private var dismiss
    @State private var fragments: [String]?

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                Text(diagnostic.path)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(NeiroTheme.textPrimary)
                    .textSelection(.enabled)
                    .padding(.bottom, 16)
                if let fragments {
                    ForEach(fragments.indices, id: \.self) { index in
                        Text(fragments[index])
                            .font(.body).foregroundStyle(NeiroTheme.textSecondary)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                } else {
                    ProgressView("正在载入说明…").frame(maxWidth: .infinity)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 20)
            .padding(.top, TransparentHeaderStyle.secondary.slotHeight)
            .miniPlayerContentPadding()
        }
        .background(NeiroTheme.background)
        .transparentHeader(.secondary, NeiroLocalization.string("说明详情")) { dismiss() }
        .task {
            let message = diagnostic.message
            let preparation = Task.detached(priority: .userInitiated) { Self.splitForDisplay(message) }
            await withTaskCancellationHandler {
                let result = await preparation.value
                guard !Task.isCancelled else { return }
                fragments = result
            } onCancel: {
                preparation.cancel()
            }
        }
    }

    // 打开详情后才分段，保留全部原文，并让长说明按可见区域逐段布局。
    nonisolated private static func splitForDisplay(_ text: String) -> [String] {
        var result: [String] = []
        var start = text.startIndex
        while start < text.endIndex && !Task.isCancelled {
            var end = text.index(start, offsetBy: 1_600, limitedBy: text.endIndex) ?? text.endIndex
            if end < text.endIndex, let newline = text[start..<end].lastIndex(of: "\n") {
                end = text.index(after: newline)
            }
            result.append(String(text[start..<end]))
            start = end
        }
        return result
    }
}
