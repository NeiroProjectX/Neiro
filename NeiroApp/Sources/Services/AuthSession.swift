import Foundation
import Observation

/// 会话的凭据存储接口，由主 actor 访问，无需跨 actor 传递。
protocol AuthKeychain: AnyObject {
    func saveToken(_ token: String) throws
    /// 读取已保存的认证令牌；不存在时抛出存储错误。
    func readToken() throws -> String
    func deleteToken() throws
}

/// 会话所需的认证与端点接口，可替换实现以隔离网络依赖。
@MainActor
protocol AuthSessionAPI: AnyObject {
    var client: APIClient { get }
    /// 使用用户凭据登录，并返回响应及实际成功端点。
    func loginWithEndpoint(name: String, password: String) async throws -> EndpointBoundResponse<LoginResponse>
    /// 获取当前用户并返回响应及实际成功端点，用于恢复会话。
    func getCurrentUserWithEndpoint() async throws -> EndpointBoundResponse<AuthMeResponse>
}

/// 统一管理登录、恢复、过期和退出状态，以会话代次隔离迟到响应。
/// 密码不持久化；离线恢复保留凭据，但不发布已认证状态。
@MainActor
@Observable
final class AuthSession {
    enum State: Equatable {
        case restoring
        case loggedOut
        case authenticating
        case authenticated
        case expired
    }

    private(set) var state: State = .restoring
    private(set) var user: AccountUser?
    /// 每次身份操作推进，包括同一账号重新登录，供异步业务动作绑定。
    private(set) var sessionRevision: UInt64 = 0

    /// 当前进程内已认证会话的标识，用于将异步业务操作绑定到对应身份。
    var authenticatedSessionKey: String? {
        guard state == .authenticated, user != nil else { return nil }
        return String(sessionRevision)
    }
    /// 网络或其他验证失败的提示状态，不代表账户已认证。
    private(set) var isOffline: Bool = false
    private(set) var errorMessage: String?

    /// 账户验证请求是否真的在途。
    /// 离线保留凭据时 `state` 停留在 `.restoring`，但恢复任务已经结束；
    /// 交互门禁必须只看「是否在验证」，否则界面会被永久置灰。
    /// 冷启动首次恢复出结论前仍按“验证中”处理，避免凭据即将恢复时先弹登录提示。
    var isVerifyingAccount: Bool {
        switch state {
        case .authenticating:
            return true
        case .restoring:
            return isRestoring || !hasCompletedInitialRestore
        default:
            return false
        }
    }

    /// 网络请求的内存令牌来源；Keychain 保存跨启动恢复所需的副本。
    private var jwt: String?

    private let api: AuthSessionAPI
    private let keychain: AuthKeychain

    private var restoreGeneration = 0
    private var loginGeneration = 0
    private var isRestoring = false
    /// 启动恢复是否已经出结论（成功或失败）。
    private var hasCompletedInitialRestore = false

    init(api: AuthSessionAPI, keychain: AuthKeychain = KeychainStore()) {
        self.api = api
        self.keychain = keychain
        wireAuthHandlers()
    }

    /// 绑定当前会话的令牌与 401 回调；退出后须重新绑定，弱引用避免循环持有。
    private func wireAuthHandlers(authority: APIEndpoint? = nil) {
        let client = api.client
        let revision = sessionRevision
        client.configureAuth(
            tokenProvider: { [weak self] in await self?.currentToken(for: revision) },
            onUnauthorized: { [weak self] in await self?.handleUnauthorized(expectedRevision: revision) },
            authority: authority
        )
    }

    private func currentToken(for revision: UInt64) -> String? {
        revision == sessionRevision ? jwt : nil
    }

    // MARK: - 登录

    /// 登录并使旧恢复请求失效；响应通过验证且令牌持久化成功后才发布认证状态和端点。
    func login(name: String, password: String) async {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty, !password.isEmpty else {
            errorMessage = "用户名和密码不能为空"
            state = .loggedOut
            return
        }
        guard state != .authenticating else { return }
        sessionRevision &+= 1
        loginGeneration += 1
        let gen = loginGeneration
        restoreGeneration += 1
        isRestoring = false
        state = .authenticating
        errorMessage = nil
        isOffline = false

        do {
            let bound = try await api.loginWithEndpoint(name: trimmedName, password: password)
            guard gen == loginGeneration else { return }  // 丢弃过期响应，避免覆盖当前会话。
            guard bound.value.isValid else {
                errorMessage = "登录响应无效"
                state = .loggedOut
                return  // 无效响应不提交新端点，保留现有绑定。
            }
            // 先持久化令牌；写入失败时不发布已认证状态或更改端点绑定。
            do {
                try keychain.saveToken(bound.value.token)
            } catch {
                errorMessage = "无法保存登录凭据，请稍后重试"
                state = .loggedOut
                return  // 凭据未保存时保留现有端点绑定。
            }
            wireAuthHandlers(authority: bound.endpoint)
            jwt = bound.value.token
            user = bound.value.user
            state = .authenticated
            errorMessage = nil
        } catch let error as AsmrAPIError {
            guard gen == loginGeneration else { return }
            switch error {
            case .unauthorized:
                errorMessage = "用户名或密码错误"
                state = .loggedOut
            case .transport:
                errorMessage = "网络连接失败，请检查网络后重试"
                isOffline = true
                state = .loggedOut
            default:
                // 不向界面暴露服务端响应正文，统一提供受控错误信息。
                errorMessage = "登录失败，请稍后重试"
                state = .loggedOut
            }
        } catch {
            guard gen == loginGeneration else { return }
            errorMessage = "登录失败，请稍后重试"
            state = .loggedOut
        }
    }

    // MARK: - 恢复

    /// 验证已保存的令牌；失效时清除凭据，暂时无法验证时保留令牌供重试。
    /// 登录期间跳过恢复，避免旧响应覆盖新会话。
    func restoreSession() async {
        guard state != .authenticating else { return }
        guard !isRestoring else { return }
        isRestoring = true
        sessionRevision &+= 1
        restoreGeneration += 1
        let gen = restoreGeneration
        // 仅当本次恢复仍是最新代次时才复位 isRestoring，避免过期任务清除新恢复状态。
        defer {
            if gen == restoreGeneration {
                isRestoring = false
            }
            hasCompletedInitialRestore = true
        }
        state = .restoring
        errorMessage = nil
        isOffline = false

        let storedToken: String?
        do {
            storedToken = try keychain.readToken()
        } catch KeychainError.missing {
            if gen == restoreGeneration {
                api.client.clearAuth()
                jwt = nil
                user = nil
                state = .loggedOut
            }
            return
        } catch {
            if gen == restoreGeneration {
                if let keychainError = error as? KeychainError, keychainError.isTransientUnavailable {
                    // 设备未首次解锁（BFU）或 Keychain 暂不可达：凭据仍在，保留待重试状态。
                    isOffline = true
                    state = .restoring
                    errorMessage = "设备处于锁定状态，暂时无法读取登录凭据"
                } else {
                    api.client.clearAuth()
                    jwt = nil
                    user = nil
                    state = .loggedOut
                    errorMessage = "无法读取登录凭据"
                }
            }
            return
        }

        guard let token = storedToken, !token.isEmpty else {
            if gen == restoreGeneration {
                api.client.clearAuth()
                jwt = nil
                user = nil
                state = .loggedOut
            }
            return
        }

        jwt = token
        // 退出可能清除了令牌提供器，验证请求前需重新绑定当前会话。
        wireAuthHandlers()

        do {
            let bound = try await api.getCurrentUserWithEndpoint()
            guard gen == restoreGeneration else { return }
            guard bound.value.isValid else {
                try? keychain.deleteToken()
                api.client.clearAuth()
                jwt = nil
                user = nil
                isOffline = false
                state = .expired
                errorMessage = "登录已过期，请重新登录"
                return
            }
            wireAuthHandlers(authority: bound.endpoint)
            user = bound.value.user
            state = .authenticated
            errorMessage = nil
        } catch let error as AsmrAPIError {
            guard gen == restoreGeneration else { return }
            switch error {
            case .unauthorized:
                // 401 回调通常已使本次恢复失效；保留此处清理以覆盖回调未接入的场景。
                try? keychain.deleteToken()
                api.client.clearAuth()
                jwt = nil
                user = nil
                isOffline = false
                state = .expired
                errorMessage = "登录已过期，请重新登录"
            case .transport:
                // 暂时离线不删除凭据，但不发布已认证状态。
                user = nil
                isOffline = true
                state = .restoring
                errorMessage = "暂时无法验证账户，Token 已保留"
            default:
                // 其他验证失败也保留凭据，不向界面暴露服务端响应正文。
                user = nil
                isOffline = true
                state = .restoring
                errorMessage = "暂时无法验证账户"
            }
        } catch {
            guard gen == restoreGeneration else { return }
            user = nil
            isOffline = true
            state = .restoring
            errorMessage = "暂时无法验证账户"
        }
    }

    // MARK: - 退出

    /// 结束当前会话，清除持久与内存凭据，并使进行中的登录或恢复结果失效。
    /// 即使 Keychain 删除失败也会立即退出；清理失败通过 `errorMessage` 报告。
    func logout() {
        sessionRevision &+= 1
        var cleanupError: String?
        do {
            try keychain.deleteToken()
        } catch {
            cleanupError = "退出登录时清理凭据失败"
        }
        api.client.clearAuth()
        jwt = nil
        user = nil
        isOffline = false
        state = .loggedOut
        errorMessage = cleanupError
        restoreGeneration += 1
        loginGeneration += 1
        isRestoring = false
    }

    // MARK: - APIClient 401 handler

    /// 仅使匹配修订号的会话过期，避免迟到的 401 清除后来建立的会话。
    private func handleUnauthorized(expectedRevision: UInt64) async {
        guard expectedRevision == sessionRevision,
              state != .expired, state != .loggedOut else { return }
        sessionRevision &+= 1
        var cleanupFailed = false
        do { try keychain.deleteToken() } catch { cleanupFailed = true }
        // 幂等清除 APIClient 的令牌提供器与端点绑定，避免 Keychain 删除失败时残留可用会话。
        api.client.clearAuth()
        jwt = nil
        user = nil
        isOffline = false
        state = .expired
        errorMessage = cleanupFailed ? "登录已过期，清理本地凭据失败，请重新登录" : "登录已过期，请重新登录"
        restoreGeneration += 1
        loginGeneration += 1
        isRestoring = false
    }
}

// MARK: - 凭据存储


extension KeychainStore: AuthKeychain {}

// MARK: - 认证 API


extension AsmrAPI: AuthSessionAPI {}
