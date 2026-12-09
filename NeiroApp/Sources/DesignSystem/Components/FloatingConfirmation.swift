import SwiftUI

/// 呈现确认与取消操作；调用方负责权限、目标身份与错误处理。
///
/// 三个文案参数都是 `String`（调用方常需要拼目标名），因此在面板内统一用
/// `.neiroLocalized` 解析。对已经解析过的文本是幂等的：查不到键就原样返回。
struct FloatingConfirmationPanel: View {
    let title: String
    let message: String
    let confirmTitle: String
    /// 次要按钮文案；为空串时不渲染该按钮（用于「重试」这类只需单一动作的提示）。
    let cancelTitle: String
    let onConfirm: () -> Void
    let onCancel: () -> Void
    @State private var submitted = false

    var body: some View {
        CompactFormPanel(title: title.neiroLocalized, onClose: onCancel) {
            VStack(alignment: .leading, spacing: 16) {
                Text(message.neiroLocalized)
                    .font(.subheadline)
                    .foregroundStyle(NeiroTheme.textSecondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity)
                HStack(spacing: 10) {
                    if !cancelTitle.isEmpty {
                        Button(action: onCancel) {
                            Text(cancelTitle.neiroLocalized)
                                .lineLimit(1)
                                .minimumScaleFactor(0.85)
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(CompactSecondaryActionStyle())
                    }
                    Button {
                        guard !submitted else { return }
                        submitted = true
                        onConfirm()
                    } label: {
                        Text(confirmTitle.neiroLocalized)
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(CompactPrimaryActionStyle())
                    .disabled(submitted)
                }
                .frame(maxWidth: .infinity)
            }
        }
    }
}

private struct FloatingConfirmationModifier: ViewModifier {
    let title: String
    @Binding var isPresented: Bool
    let message: String
    let confirmTitle: String
    let cancelTitle: String
    let onConfirm: () -> Void
    @Environment(\.neiroSheetOverlayCoordinator) private var sheetOverlayCoordinator: FloatingPanelCoordinator?
    @Environment(FloatingPanelCoordinator.self) private var coordinator: FloatingPanelCoordinator?
    @State private var presentationID: Int?

    private var activeCoordinator: FloatingPanelCoordinator? {
        sheetOverlayCoordinator ?? coordinator
    }

    @ViewBuilder
    func body(content: Content) -> some View {
        if let activeCoordinator {
            content
                .onChange(of: isPresented, initial: true) { _, visible in
                    if visible {
                        activeCoordinator.present(FloatingConfirmationPanel(
                            title: title, message: message, confirmTitle: confirmTitle,
                            cancelTitle: cancelTitle,
                            onConfirm: {
                                guard ownsPresentation else { return }
                                // 先让调用方捕获目标并进入提交状态，再清理绑定，避免丢失待删除身份。
                                onConfirm()
                                close()
                            },
                            onCancel: { close() }
                        ), dismissOnOutsideTap: true)
                        presentationID = activeCoordinator.currentPresentationID
                    } else {
                        dismissOwnedPresentation()
                    }
                }
                .onChange(of: activeCoordinator.currentPresentationID) { _, current in
                    guard let presentationID, current != presentationID else { return }
                    self.presentationID = nil
                    isPresented = false
                }
                .onDisappear { close() }
        } else {
            // 仅作孤立预览/测试兜底；常规窗口与弹窗均已挂载宿主浮层。
            content.alert(title.neiroLocalized, isPresented: $isPresented) {
                if !cancelTitle.isEmpty {
                    Button(cancelTitle.neiroLocalized, role: .cancel) {}
                }
                Button(confirmTitle.neiroLocalized) { onConfirm() }
            } message: {
                Text(message.neiroLocalized)
            }
        }
    }

    private var ownsPresentation: Bool {
        guard let activeCoordinator, let presentationID else { return false }
        return activeCoordinator.currentPresentationID == presentationID
    }

    private func close() {
        dismissOwnedPresentation()
        isPresented = false
    }

    private func dismissOwnedPresentation() {
        guard let presentationID else { return }
        self.presentationID = nil
        activeCoordinator?.dismiss(ifCurrent: presentationID)
    }
}

extension View {
    func floatingConfirmation(_ title: String, isPresented: Binding<Bool>, message: String,
                              confirmTitle: String, cancelTitle: String = "取消",
                              onConfirm: @escaping () -> Void) -> some View {
        modifier(FloatingConfirmationModifier(title: title, isPresented: isPresented,
                                              message: message, confirmTitle: confirmTitle,
                                              cancelTitle: cancelTitle,
                                              onConfirm: onConfirm))
    }
}
