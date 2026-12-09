import SwiftUI

struct BlocklistView: View {
    @Environment(BlocklistStore.self) private var blocklist
    @Environment(\.dismiss) private var dismiss
    @State private var selectedKind: BlockKind = .work
    @State private var input = ""
    @State private var errorMessage: String?

    private var isInputEmpty: Bool {
        input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Color.clear.frame(height: TransparentHeaderStyle.secondary.slotHeight)
                if let diagnostic = blocklist.diagnostic {
                    Text("屏蔽规则读取失败，原数据已保留，暂时无法修改。\n\(diagnostic)")
                        .font(.caption)
                        .foregroundStyle(NeiroTheme.accentText)
                        .fixedSize(horizontal: false, vertical: true)
                }

                manualSection
                    .disabled(blocklist.diagnostic != nil)

                ForEach(BlockKind.allCases) { kind in
                    ruleSection(kind)
                }

                Text("屏蔽仅影响浏览列表，保留收藏、下载与播放队列。规则保存在本机。")
                    .font(.caption)
                    .foregroundStyle(NeiroTheme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 4)
            }
            .padding(.horizontal, 20)
            .miniPlayerContentPadding()
        }
        .scrollIndicators(.hidden)
        .scrollBounceBehavior(.basedOnSize)
        .background(NeiroTheme.background, ignoresSafeAreaEdges: .bottom)
        .transparentHeader(.secondary, NeiroLocalization.string("屏蔽管理")) { dismiss() }
        .floatingConfirmation(
            "无法修改屏蔽规则",
            isPresented: Binding(
                get: { errorMessage != nil },
                set: { if !$0 { errorMessage = nil } }
            ),
            message: errorMessage ?? "",
            confirmTitle: "好",
            cancelTitle: ""
        ) {}
    }

    private var manualSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionTitle("手动添加")
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 6) {
                    ForEach(BlockKind.allCases) { kind in
                        Button {
                            selectedKind = kind
                        } label: {
                            Text(kind.localizedKey)
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(selectedKind == kind ? .white : NeiroTheme.textSecondary)
                                .frame(maxWidth: .infinity, minHeight: 36)
                                .background(selectedKind == kind ? NeiroTheme.accentCrimson : NeiroTheme.controlFill, in: RoundedRectangle(cornerRadius: NeiroLayout.controlCornerRadius))
                                .frame(minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(selectedKind == kind ? .isSelected : [])
                    }
                }
                .accessibilityElement(children: .contain)
                .accessibilityLabel("屏蔽类型")

                TextField(selectedKind == .work
                            ? NeiroLocalization.string("RJ 番号或作品 ID")
                            : String(format: NeiroLocalization.string("输入完整%@名称"),
                                     selectedKind.localizedDisplayName),
                          text: $input, axis: .vertical)
                    .font(.subheadline)
                    .foregroundStyle(NeiroTheme.textPrimary)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .lineLimit(1...3)
                    .padding(14)
                    .frame(minHeight: 48)
                    .neiroCardSurface(cornerRadius: NeiroLayout.controlCornerRadius)
                    .accessibilityLabel(selectedKind == .work
                                            ? NeiroLocalization.string("RJ 番号或作品 ID")
                                            : String(format: NeiroLocalization.string("完整%@名称"),
                                                     selectedKind.localizedDisplayName))

                Button(action: addRule) {
                    Text("添加屏蔽")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .background(NeiroTheme.accentCrimson, in: RoundedRectangle(cornerRadius: NeiroLayout.controlCornerRadius))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .opacity(isInputEmpty ? 0.45 : 1)
                .disabled(isInputEmpty)
            }
        }
        .onChange(of: selectedKind) { _, _ in input = "" }
    }

    private func ruleSection(_ kind: BlockKind) -> some View {
        let rules = blocklist.rules.filter { $0.kind == kind }
        return VStack(alignment: .leading, spacing: 10) {
            sectionTitle("\(kind.localizedDisplayName) · \(rules.count)")
            VStack(spacing: 0) {
                if rules.isEmpty {
                    Text(blocklist.diagnostic == nil ? "暂无屏蔽的\(kind.localizedDisplayName)" : "暂时无法读取")
                        .font(.subheadline)
                        .foregroundStyle(NeiroTheme.textTertiary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(14)
                } else {
                    ForEach(rules) { rule in
                        if rule.id != rules.first?.id {
                            Divider().padding(.horizontal, 14)
                        }
                        ruleRow(rule)
                    }
                }
            }
            .neiroCardSurface(cornerRadius: 12)
        }
    }

    /// `key` 用 `LocalizedStringKey`：`Text(String)` 是原样显示的重载，不会查语言表。
    private func sectionTitle(_ key: LocalizedStringKey) -> some View {
        Text(key)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(NeiroTheme.textSecondary)
            .padding(.horizontal, 4)
    }

    private func ruleRow(_ rule: BlockRule) -> some View {
        HStack(alignment: .center, spacing: 12) {
            Text(rule.displayName)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(NeiroTheme.textPrimary)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button {
                do {
                    try blocklist.remove(rule.id)
                } catch {
                    errorMessage = NetworkErrorText.message(for: error, fallback: "本地数据读写失败，请重试")
                }
            } label: {
                Text("取消屏蔽")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(NeiroTheme.accentText)
                    .fixedSize()
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(String(format: NeiroLocalization.string("取消屏蔽%@：%@"),
                                       rule.kind.localizedDisplayName, rule.displayName))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 4)
    }

    private func addRule() {
        do {
            try blocklist.addManual(kind: selectedKind, text: input)
            input = ""
        } catch {
            errorMessage = NetworkErrorText.message(for: error, fallback: "本地数据读写失败，请重试")
        }
    }
}
