import SwiftUI
import UIKit

/// 添加或编辑自建 Kikoeru 服务器的原生弹窗：精简填写地址、自动探明鉴权状态并按需展开登录框。
struct SelfHostedServerEditorSheet: View {
    let existingServer: SelfHostedServerProfile?
    let onDidSave: ((UUID) -> Void)?

    @Environment(\.dismiss) private var dismiss
    @State private var store = SelfHostedServerStore.shared

    @State private var name: String
    @State private var urlText: String
    @State private var username: String
    @State private var password: String = ""
    @State private var showsAuthFields: Bool
    @State private var hasExistingToken: Bool

    @State private var isProbing = false
    @State private var probeSnapshot: SelfHostedProbeSnapshot?
    @State private var isSaving = false
    @State private var errorMessage: String?

    init(
        existingServer: SelfHostedServerProfile? = nil,
        onDidSave: ((UUID) -> Void)? = nil
    ) {
        self.existingServer = existingServer
        self.onDidSave = onDidSave
        let initialStore = SelfHostedServerStore.shared
        let savedHasToken = existingServer.map { initialStore.hasSavedToken(forServerID: $0.id) } ?? false
        _name = State(initialValue: existingServer?.name ?? "")
        _urlText = State(initialValue: existingServer?.baseURLString ?? "")
        _username = State(initialValue: existingServer?.username ?? "")
        _hasExistingToken = State(initialValue: savedHasToken)
        _showsAuthFields = State(initialValue: existingServer?.requiresAuth == true)
    }

    private var parsedURL: URL? {
        SelfHostedServerStore.normalizeServerURL(urlText)
    }

    private var showsNonLocalHTTPWarning: Bool {
        guard let url = parsedURL else { return false }
        return SelfHostedServerStore.isPlainHTTPNonLocal(url)
    }

    private var canSubmit: Bool {
        parsedURL != nil && !isSaving
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 14) {
                addressSection
                connectionActionBar
                credentialsCard

                if let errorMessage {
                    Text(errorMessage)
                        .font(.caption)
                        .foregroundStyle(NeiroTheme.dangerText)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 4)
                }

                actionButtons
            }
            .padding(.horizontal, 20)
            .padding(.top, 8)
            .padding(.bottom, 24)
        }
        .scrollIndicators(.hidden)
        .scrollBounceBehavior(.basedOnSize)
        .background(NeiroTheme.background, ignoresSafeAreaEdges: .bottom)
        .neiroSheetHeader(title: NeiroLocalization.string(existingServer == nil ? "添加服务器" : "编辑服务器"))
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .neiroSheetSurface()
        .interactiveDismissDisabled(isSaving)
        .onChange(of: urlText) { _, _ in
            probeSnapshot = nil
        }
    }

    // MARK: - 地址卡片

    private var addressSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    Text(NeiroLocalization.string("名称"))
                        .font(.subheadline)
                        .foregroundStyle(NeiroTheme.textPrimary)
                        .frame(width: 56, alignment: .leading)
                    TextField("Kikoeru", text: $name)
                        .font(.subheadline)
                        .multilineTextAlignment(.trailing)
                        .foregroundStyle(NeiroTheme.textPrimary)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)

                Divider().padding(.leading, 14)

                HStack(spacing: 12) {
                    Text(NeiroLocalization.string("地址"))
                        .font(.subheadline)
                        .foregroundStyle(NeiroTheme.textPrimary)
                        .frame(width: 56, alignment: .leading)
                    TextField("https://example.com:8888", text: $urlText)
                        .font(.system(size: 13.5, design: .monospaced))
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .multilineTextAlignment(.trailing)
                        .foregroundStyle(NeiroTheme.textPrimary)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
            }
            .neiroCardSurface(cornerRadius: 12)

            if showsNonLocalHTTPWarning {
                Text(NeiroLocalization.string("公网明文 HTTP 可能被系统拦截，建议使用 HTTPS"))
                    .font(.caption2)
                    .foregroundStyle(NeiroTheme.warningText)
                    .padding(.horizontal, 4)
            }
        }
    }

    // MARK: - 无卡片边框的连通探测条

    private var connectionActionBar: some View {
        HStack(spacing: 10) {
            probeStatusView

            Spacer(minLength: 8)

            Button {
                Task { await testConnection() }
            } label: {
                Text(NeiroLocalization.string(probeSnapshot == nil ? "测试连接" : "重新测试"))
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(NeiroTheme.accentText)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(parsedURL == nil || isProbing || isSaving)
            .opacity(parsedURL == nil || isProbing ? 0.45 : 1)
        }
        .padding(.horizontal, 4)
        .frame(minHeight: 24)
    }

    @ViewBuilder
    private var probeStatusView: some View {
        if isProbing {
            Text(NeiroLocalization.string("测速中…"))
                .font(.caption)
                .foregroundStyle(NeiroTheme.textTertiary)
        } else if let probeSnapshot {
            HStack(spacing: 5) {
                Circle()
                    .fill(probeSnapshot.isReachable ? NeiroTheme.successText : NeiroTheme.dangerText)
                    .frame(width: 6, height: 6)
                if probeSnapshot.isReachable {
                    Text(String(format: NeiroLocalization.string("%lld ms"), Int((probeSnapshot.latency * 1000).rounded())))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(NeiroTheme.textSecondary)
                    Text("·")
                        .font(.caption2)
                        .foregroundStyle(NeiroTheme.textTertiary)
                    Text(NeiroLocalization.string(probeSnapshot.requiresAuth == true ? "需登录" : "免密"))
                        .font(.caption.weight(.medium))
                        .foregroundStyle(probeSnapshot.requiresAuth == true ? NeiroTheme.warningText : NeiroTheme.successText)
                } else {
                    Text(NeiroLocalization.string(probeSnapshot.errorKey ?? "无法连接"))
                        .font(.caption)
                        .foregroundStyle(NeiroTheme.dangerText)
                }
            }
        }
    }

    // MARK: - 按需登录凭据卡片

    private var credentialsCard: some View {
        let trimmedUser = username.trimmingCharacters(in: .whitespacesAndNewlines)
        return VStack(spacing: 0) {
            Button {
                withAnimation(.easeInOut(duration: 0.18)) {
                    showsAuthFields.toggle()
                    if !showsAuthFields {
                        errorMessage = nil
                    }
                }
            } label: {
                HStack(spacing: 10) {
                    Text(NeiroLocalization.string("登录账号"))
                        .font(.subheadline)
                        .foregroundStyle(NeiroTheme.textPrimary)
                    Spacer(minLength: 8)
                    Text(showsAuthFields
                         ? NeiroLocalization.string("收起")
                         : (trimmedUser.isEmpty ? NeiroLocalization.string("选填") : trimmedUser))
                        .font(.caption)
                        .foregroundStyle(NeiroTheme.textSecondary)
                        .lineLimit(1)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if showsAuthFields {
                Divider().padding(.leading, 14)

                HStack(spacing: 12) {
                    Text(NeiroLocalization.string("用户名"))
                        .font(.subheadline)
                        .foregroundStyle(NeiroTheme.textPrimary)
                        .frame(width: 64, alignment: .leading)
                    TextField(NeiroLocalization.string("请输入用户名"), text: $username)
                        .font(.subheadline)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .multilineTextAlignment(.trailing)
                        .foregroundStyle(NeiroTheme.textPrimary)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)

                Divider().padding(.leading, 14)

                HStack(spacing: 12) {
                    Text(NeiroLocalization.string("密码"))
                        .font(.subheadline)
                        .foregroundStyle(NeiroTheme.textPrimary)
                        .frame(width: 64, alignment: .leading)
                    SecureField(NeiroLocalization.string(hasExistingToken ? "留空保持原密码" : "请输入密码"), text: $password)
                        .font(.subheadline)
                        .multilineTextAlignment(.trailing)
                        .foregroundStyle(NeiroTheme.textPrimary)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
            }
        }
        .neiroCardSurface(cornerRadius: 12)
    }

    // MARK: - 底部按钮（等高齐平）

    private var actionButtons: some View {
        HStack(spacing: 10) {
            if let existingServer {
                Button {
                    store.removeServer(id: existingServer.id)
                    dismiss()
                } label: {
                    Text(NeiroLocalization.string("删除"))
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(NeiroTheme.dangerText)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .neiroCardSurface(cornerRadius: 10)
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(isSaving)
            } else {
                Button {
                    dismiss()
                } label: {
                    Text(NeiroLocalization.string("取消"))
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(NeiroTheme.textSecondary)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .neiroCardSurface(cornerRadius: 10)
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(isSaving)
            }

            Button {
                Task { await saveServer() }
            } label: {
                Text(NeiroLocalization.string(isSaving ? "连接中…" : (existingServer == nil ? "保存并连接" : "保存")))
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(canSubmit ? .white : .white.opacity(0.45))
                .frame(maxWidth: .infinity, minHeight: 44)
                .background(
                    canSubmit ? NeiroTheme.accentCrimson : NeiroTheme.accentCrimson.opacity(0.35),
                    in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!canSubmit)
        }
        .padding(.top, 4)
    }

    // MARK: - 业务逻辑

    /// 比较两个服务器地址是否指向同一协议/主机/端口与标准化根路径；跨端点改址须分配全新服务器 UUID 以彻底隔离存储。
    nonisolated static func normalizedEndpointIdentity(_ url: URL) -> String {
        let scheme = (url.scheme ?? "https").lowercased()
        let host = (url.host ?? "").lowercased()
        let port = url.port ?? (scheme == "https" ? 443 : 80)
        var path = url.path
        while path.hasSuffix("/") {
            path.removeLast()
        }
        return "\(scheme)://\(host):\(port)\(path)"
    }

    nonisolated static func hasEndpointChanged(existingURL: URL?, updatedURL: URL) -> Bool {
        guard let existingURL else { return false }
        return normalizedEndpointIdentity(existingURL) != normalizedEndpointIdentity(updatedURL)
    }

    /// 校验同一自建服务器是否更换了登录用户名；更换账号后须隔离历史与凭据。
    nonisolated static func hasAccountChanged(
        existingUsername: String?,
        existingRequiresAuth: Bool,
        updatedUsername: String,
        updatedRequiresAuth: Bool
    ) -> Bool {
        guard existingRequiresAuth && updatedRequiresAuth else { return false }
        let oldUser = (existingUsername ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let newUser = updatedUsername.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !oldUser.isEmpty, !newUser.isEmpty else { return false }
        return oldUser != newUser
    }

    private func testConnection() async {
        guard let url = parsedURL else {
            errorMessage = NeiroLocalization.string("请输入有效地址")
            return
        }
        errorMessage = nil
        isProbing = true
        defer { isProbing = false }

        let endpointChanged = Self.hasEndpointChanged(existingURL: existingServer?.baseURL, updatedURL: url)
        let trimmedUsername = username.trimmingCharacters(in: .whitespacesAndNewlines)
        let accountChanged = Self.hasAccountChanged(
            existingUsername: existingServer?.username,
            existingRequiresAuth: existingServer?.requiresAuth ?? false,
            updatedUsername: trimmedUsername,
            updatedRequiresAuth: existingServer?.requiresAuth ?? false
        )
        let existingToken = (endpointChanged || accountChanged) ? nil : existingServer.flatMap { store.readToken(forServerID: $0.id) }
        let snap = await store.probeServer(baseURL: url, cookie: nil, bearerToken: existingToken)
        probeSnapshot = snap
        if snap.isReachable, let requiresAuth = snap.requiresAuth, requiresAuth {
            withAnimation(.easeInOut(duration: 0.18)) {
                showsAuthFields = true
            }
        }
    }

    private func saveServer() async {
        guard let url = parsedURL else {
            errorMessage = NeiroLocalization.string("请输入有效地址")
            return
        }
        errorMessage = nil
        isSaving = true
        defer { isSaving = false }

        let endpointChanged = Self.hasEndpointChanged(existingURL: existingServer?.baseURL, updatedURL: url)
        let trimmedUsername = username.trimmingCharacters(in: .whitespacesAndNewlines)
        let preliminaryAuth = !trimmedUsername.isEmpty || !password.isEmpty || (existingServer?.requiresAuth ?? false)
        let accountChanged = Self.hasAccountChanged(
            existingUsername: existingServer?.username,
            existingRequiresAuth: existingServer?.requiresAuth ?? false,
            updatedUsername: trimmedUsername,
            updatedRequiresAuth: preliminaryAuth
        )
        let identityChanged = endpointChanged || accountChanged
        var resolvedToken: String? = identityChanged ? nil : existingServer.flatMap { store.readToken(forServerID: $0.id) }
        let hadUsableExistingToken = !identityChanged && hasExistingToken

        if probeSnapshot == nil {
            let snap = await store.probeServer(baseURL: url, cookie: nil, bearerToken: resolvedToken)
            probeSnapshot = snap
            if snap.isReachable && snap.requiresAuth == true && !showsAuthFields {
                withAnimation(.easeInOut(duration: 0.18)) {
                    showsAuthFields = true
                }
                if trimmedUsername.isEmpty || (password.isEmpty && !hadUsableExistingToken) {
                    errorMessage = NeiroLocalization.string("该服务器需登录后访问")
                    return
                }
            }
        }

        let hasEnteredCredentials = !trimmedUsername.isEmpty || !password.isEmpty
        let requiresAuth: Bool
        if hasEnteredCredentials {
            requiresAuth = true
        } else if let probeRequires = probeSnapshot?.requiresAuth {
            requiresAuth = probeRequires
        } else {
            requiresAuth = existingServer?.requiresAuth ?? false
        }
        if requiresAuth {
            if !password.isEmpty {
                guard !trimmedUsername.isEmpty else {
                    errorMessage = NeiroLocalization.string("请输入用户名")
                    return
                }
                do {
                    let result = try await store.loginToServer(
                        baseURL: url,
                        username: trimmedUsername,
                        password: password,
                        cookie: nil
                    )
                    resolvedToken = result.token
                } catch AsmrAPIError.unauthorized {
                    errorMessage = NeiroLocalization.string("用户名或密码错误")
                    return
                } catch {
                    errorMessage = NetworkErrorText.message(for: error)
                    return
                }
            } else if !trimmedUsername.isEmpty {
                if !hadUsableExistingToken {
                    errorMessage = NeiroLocalization.string("请输入密码")
                    return
                }
            } else if !hadUsableExistingToken {
                errorMessage = NeiroLocalization.string("请输入用户名和密码")
                return
            }
        } else if probeSnapshot?.isReachable == true && probeSnapshot?.requiresAuth == false {
            resolvedToken = ""
        }

        let discoveredCaps = probeSnapshot?.capabilities ?? store.discoveredCapabilities(for: url)
        let supportsDirectories = discoveredCaps?.directories
            ?? (endpointChanged ? false : (existingServer?.supportsDirectories ?? false))
        let trimmedDirLabel = discoveredCaps?.directoryLabel?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedDirLabel = (trimmedDirLabel?.isEmpty == false)
            ? trimmedDirLabel
            : (endpointChanged ? nil : existingServer?.directoryLabel)
        let resolvedSearchNamespaces = discoveredCaps?.advancedSearchNamespaces
            ?? (endpointChanged ? nil : existingServer?.supportedSearchNamespaces)
        let resolvedSupportsExclude = discoveredCaps?.supportsExcludeSearch
            ?? (endpointChanged ? false : (existingServer?.supportsExcludeSearch ?? false))

        let profileID = (identityChanged ? nil : existingServer?.id) ?? UUID()
        let finalProfile = SelfHostedServerProfile(
            id: profileID,
            name: name.trimmingCharacters(in: .whitespacesAndNewlines),
            baseURLString: url.absoluteString,
            username: requiresAuth ? (trimmedUsername.isEmpty ? (identityChanged ? nil : existingServer?.username) : trimmedUsername) : nil,
            requiresAuth: requiresAuth,
            supportsDirectories: supportsDirectories,
            directoryLabel: resolvedDirLabel,
            supportedSearchNamespaces: resolvedSearchNamespaces,
            supportsExcludeSearch: resolvedSupportsExclude
        )
        store.upsertServer(
            finalProfile,
            token: resolvedToken,
            cookie: nil,
            activateImmediately: existingServer == nil || store.activeServerID == existingServer?.id
        )
        store.startMeasurement()
        onDidSave?(profileID)
        dismiss()
    }
}

/// 从任意最顶层控制器弹出当前激活自建服务器的登录与编辑半屏，避免嵌套 Sheet 互斥丢窗。
@MainActor
enum SelfHostedLoginPresenter {
    static func presentActiveServerEditor() {
        guard let server = SelfHostedServerStore.shared.activeServer else { return }
        presentEditor(for: server)
    }

    static func presentServerEditor(serverID: UUID) {
        guard let server = SelfHostedServerStore.shared.server(forID: serverID) else { return }
        presentEditor(for: server)
    }

    private static func presentEditor(for server: SelfHostedServerProfile) {
        guard let presenter = topmostViewController() else { return }
        let hosting = UIHostingController(rootView: SelfHostedServerEditorSheet(existingServer: server))
        if let sheet = hosting.sheetPresentationController {
            sheet.detents = [.medium(), .large()]
            sheet.prefersGrabberVisible = true
        }
        presenter.present(hosting, animated: true)
    }

    private static func topmostViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let activeScene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first
        let keyWindow = activeScene?.windows.first(where: \.isKeyWindow)
            ?? activeScene?.windows.first { !$0.isHidden }
        guard var current = keyWindow?.rootViewController else { return nil }
        while let presented = current.presentedViewController, !presented.isBeingDismissed {
            current = presented
        }
        return current
    }
}
