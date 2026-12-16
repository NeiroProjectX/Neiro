import SwiftUI

/// 账户登录表单，统一提交入口并在认证期间阻止重复提交。
/// 成功或离开页面时清空密码；错误仅展示受控文案，避免暴露服务端敏感内容。
struct LoginView: View {
    var isAddingAccount: Bool = false
    var initialUsername: String = ""
    var onAuthenticated: (() -> Void)? = nil

    @Environment(AuthSession.self) private var auth
    @Environment(\.dismiss) private var dismiss

    @State private var name = ""
    @State private var password = ""
    @State private var hasAttempted = false
    @State private var isSubmittingAddAccount = false
    @State private var addAccountError: String?
    @State private var submitTask: Task<Void, Never>?
    @State private var isDismissed = false
    @FocusState private var focusedField: Field?

    private enum Field { case name, password }

    private var isSubmitting: Bool {
        isAddingAccount ? isSubmittingAddAccount : (auth.state == .authenticating)
    }

    private var canSubmit: Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        && !password.isEmpty
        && !isSubmitting
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                header
                form
                if let msg = displayError {
                    errorBanner(msg)
                }
                loginButton
                footnote
            }
            .padding(18)
            .frame(maxWidth: 460)
            .frame(maxWidth: .infinity)
        }
        .scrollBounceBehavior(.basedOnSize)
        .background(NeiroTheme.background, ignoresSafeAreaEdges: .bottom)
        .scrollIndicators(.hidden)
        .neiroSheetHeader(title: NeiroLocalization.string("登录 ASMR.ONE"))
        .presentationDetents(isAddingAccount ? [.medium, .large] : [.large])
        .presentationDragIndicator(.visible)
        .neiroSheetSurface()
        .interactiveDismissDisabled(isSubmitting)
        .onAppear {
            isDismissed = false
            if name.isEmpty, !initialUsername.isEmpty {
                name = initialUsername
            }
        }
        .onChange(of: auth.state) { _, newState in
            guard !isAddingAccount else { return }
            if newState == .authenticated {
                password = ""
                hasAttempted = false
                onAuthenticated?()
                dismiss()
            }
            if newState == .loggedOut || newState == .expired {
                hasAttempted = true
            }
        }
        .onDisappear {
            isDismissed = true
            submitTask?.cancel()
            submitTask = nil
            password = ""
        }
    }

    private var header: some View {
        VStack(spacing: 10) {
            Image(systemName: "person.badge.plus")
                .symbolVariant(.none)
                .font(.system(size: 50, weight: .regular))
                .foregroundStyle(NeiroTheme.textPrimary)
            Text("登录后可同步收藏与作品状态")
                .font(.subheadline)
                .foregroundStyle(NeiroTheme.textSecondary)
                .multilineTextAlignment(.center)
        }
        .padding(.top, 4)
    }

    private var form: some View {
        VStack(spacing: 12) {
            field(icon: "person", focus: .name) {
                TextField("用户名", text: $name)
                    .textContentType(.username)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .focused($focusedField, equals: .name)
                    .submitLabel(.next)
                    .onSubmit { focusedField = .password }
            }
            field(icon: "lock", focus: .password) {
                SecureField("密码", text: $password)
                    .textContentType(.password)
                    .focused($focusedField, equals: .password)
                    .submitLabel(.go)
                    .onSubmit { submit() }
            }
        }
        .disabled(isSubmitting)
    }

    private func field<Content: View>(icon: String, focus: Field,
                                     @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 15))
                .foregroundStyle(NeiroTheme.textSecondary)
                .frame(width: 20)
            content()
                .font(.body)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 12)
        .neiroCardSurface(cornerRadius: NeiroLayout.controlCornerRadius)
        .overlay {
            if focusedField == focus {
                RoundedRectangle(cornerRadius: NeiroLayout.controlCornerRadius)
                    .strokeBorder(NeiroTheme.accentCrimson.opacity(0.6), lineWidth: 1)
                    .allowsHitTesting(false)
            }
        }
    }

    private var loginButton: some View {
        Button {
            submit()
        } label: {
            Text(NeiroLocalization.string(isSubmitting ? "登录中…" : "登录"))
                .font(.body.weight(.semibold))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 14)
                .foregroundStyle(canSubmit ? .white : NeiroTheme.textTertiary)
                .background(
                    RoundedRectangle(cornerRadius: NeiroLayout.controlCornerRadius, style: .continuous)
                        .fill(canSubmit ? NeiroTheme.accentCrimson : NeiroTheme.surface)
                )
                .overlay {
                    if isSubmitting {
                        NeiroSkeletonBlock(cornerRadius: NeiroLayout.controlCornerRadius, opacity: 0.45)
                            .allowsHitTesting(false)
                    } else if !canSubmit {
                        RoundedRectangle(cornerRadius: NeiroLayout.controlCornerRadius, style: .continuous)
                            .strokeBorder(NeiroTheme.hairline, lineWidth: 0.8)
                    }
                }
        }
        .buttonStyle(.plain)
        .disabled(!canSubmit)
        .sensoryFeedback(.success, trigger: auth.state == .authenticated) { _, _ in
            InteractionPreferences.isHapticFeedbackEnabled()
        }
    }

    private func errorBanner(_ msg: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.caption)
            Text(msg)
                .font(.caption)
                .multilineTextAlignment(.leading)
        }
        .foregroundStyle(NeiroTheme.dangerText)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .neiroCardSurface(cornerRadius: 10)
    }

    private var footnote: some View {
        Text("仅连接 ASMR.ONE 官方账户。密码仅用于本次登录，不保存在设备。")
            .font(.caption2)
            .foregroundStyle(NeiroTheme.textTertiary)
            .multilineTextAlignment(.center)
    }

    private func submit() {
        guard canSubmit else { return }
        hasAttempted = true
        if isAddingAccount {
            isSubmittingAddAccount = true
            addAccountError = nil
            let submittedName = name
            let submittedPassword = password
            submitTask?.cancel()
            submitTask = Task {
                let result = await auth.loginAddingAccount(name: submittedName, password: submittedPassword)
                guard !Task.isCancelled, !isDismissed else { return }
                isSubmittingAddAccount = false
                if result.success {
                    password = ""
                    hasAttempted = false
                    onAuthenticated?()
                    dismiss()
                } else {
                    addAccountError = result.errorMessage
                }
            }
        } else {
            submitTask?.cancel()
            submitTask = Task { await auth.login(name: name, password: password) }
        }
    }

    /// 仅展示本次登录尝试产生的受控错误，避免把后台恢复失败混入登录表单。
    private var displayError: String? {
        guard hasAttempted else { return nil }
        if isAddingAccount { return addAccountError }
        guard auth.state == .loggedOut || auth.state == .expired else { return nil }
        return auth.errorMessage
    }
}
