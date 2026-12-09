import SwiftUI

/// 自定义音效预设命名面板。
struct EffectPresetNamePanel: View {
    /// 初始名称：覆盖已有预设时带入原名，避免用户重打一遍。
    var initialName: String = ""
    /// 提交后的处理；返回 false 表示名称不可用，由本面板保留输入并显示错误。
    let onSubmit: (String) -> Bool

    @Environment(FloatingPanelCoordinator.self) private var floatingPanel
    @State private var name: String
    @State private var errorMessage: String?
    @State private var submitted = false

    init(initialName: String = "", onSubmit: @escaping (String) -> Bool) {
        self.initialName = initialName
        self.onSubmit = onSubmit
        _name = State(initialValue: initialName)
    }

    var body: some View {
        CompactFormPanel(title: NeiroLocalization.string("保存为预设"),
                         onClose: { floatingPanel.dismiss() },
                         footer: AnyView(actionRow)) {
            VStack(alignment: .leading, spacing: 12) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("预设名称")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(FloatingPanelTheme.secondaryText)
                    TextField("例如：深夜耳语", text: $name)
                        .textFieldStyle(.plain)
                        .foregroundStyle(FloatingPanelTheme.primaryText)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 12)
                        .background(FloatingPanelTheme.fieldFill,
                                    in: RoundedRectangle(cornerRadius: NeiroLayout.controlCornerRadius, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: NeiroLayout.controlCornerRadius, style: .continuous)
                                .strokeBorder(FloatingPanelTheme.separator, lineWidth: 0.6)
                        }
                        .submitLabel(.done)
                        .onSubmit(commit)
                        // 名称修改时清除错误提示。
                        .onChange(of: name) { _, _ in errorMessage = nil }
                        .accessibilityLabel("预设名称")
                }
                if let errorMessage {
                    Text(errorMessage)
                        .font(.caption)
                        .foregroundStyle(NeiroTheme.dangerText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    /// 底部操作栏（取消与保存）。
    private var actionRow: some View {
        HStack(spacing: 10) {
            Button {
                floatingPanel.dismiss()
            } label: {
                Text("取消")
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(CompactSecondaryActionStyle())
            Button(action: commit) {
                Text("保存")
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(CompactPrimaryActionStyle())
            .disabled(submitted || trimmed.isEmpty)
        }
        .frame(maxWidth: .infinity)
    }

    private var trimmed: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func commit() {
        guard !submitted, !trimmed.isEmpty else { return }
        guard onSubmit(trimmed) else {
            // 提交失败时显示提示信息。
            errorMessage = NeiroLocalization.string("名称不可用 请换一个")
            return
        }
        submitted = true
        floatingPanel.dismiss()
    }
}
