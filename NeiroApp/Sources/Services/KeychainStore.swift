import Foundation
import Security

/// 仅在 Keychain 保存 JWT，不保存用户名或密码；错误仅暴露状态码，不记录凭据。
/// 首次解锁后可读，凭据限于本机，不随备份迁移。
final class KeychainStore {
    let service: String
    let account: String

    init(service: String = "com.neiro.auth", account: String = "jwt") {
        self.service = service
        self.account = account
    }

    // MARK: - 写入

    /// 保存非空令牌；更新与新增都设置本机首次解锁后可访问，失败抛 KeychainError。
    func saveToken(_ token: String) throws {
        try saveToken(token, forSecAccount: account)
    }

    /// 读取 token。未找到抛 `KeychainError.missing`，调用方可据此区分“无凭据”。
    func readToken() throws -> String {
        try readToken(forSecAccount: account)
    }

    /// 删除 token。条目不存在视为成功（幂等）；其他失败抛错。
    func deleteToken() throws {
        try deleteToken(forSecAccount: account)
    }

    // MARK: - 按账户键隔离读写

    nonisolated private static func secAccount(forAccountKey key: String) -> String {
        "jwt.\(key)"
    }

    private func saveToken(_ token: String, forSecAccount secAccount: String) throws {
        guard !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw KeychainError.unexpectedData
        }
        let data = Data(token.utf8)
        let baseQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: secAccount
        ]
        // 更新时也重设可访问性，避免旧条目保留不同的保护级别。
        let updateAttrs: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        let updateStatus = SecItemUpdate(baseQuery as CFDictionary, updateAttrs as CFDictionary)
        if updateStatus == errSecSuccess { return }
        guard updateStatus == errSecItemNotFound else {
            throw KeychainError.status(updateStatus)
        }
        var addQuery = baseQuery
        addQuery[kSecValueData as String] = data
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        guard addStatus == errSecSuccess else {
            throw KeychainError.status(addStatus)
        }
    }

    private func readToken(forSecAccount secAccount: String) throws -> String {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: secAccount,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { throw KeychainError.missing }
        guard status == errSecSuccess else { throw KeychainError.status(status) }
        guard let data = item as? Data,
              let token = String(data: data, encoding: .utf8) else {
            throw KeychainError.unexpectedData
        }
        return token
    }

    private func deleteToken(forSecAccount secAccount: String) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: secAccount
        ]
        let status = SecItemDelete(query as CFDictionary)
        if status == errSecSuccess || status == errSecItemNotFound { return }
        throw KeychainError.status(status)
    }
}

extension KeychainStore: AccountTokenKeychain {
    func saveToken(_ token: String, forAccountKey accountKey: String) throws {
        try saveToken(token, forSecAccount: Self.secAccount(forAccountKey: accountKey))
    }

    func readToken(forAccountKey accountKey: String) throws -> String {
        try readToken(forSecAccount: Self.secAccount(forAccountKey: accountKey))
    }

    func deleteToken(forAccountKey accountKey: String) throws {
        try deleteToken(forSecAccount: Self.secAccount(forAccountKey: accountKey))
    }

    func hasLegacyToken() -> Bool {
        (try? readToken()) != nil
    }
}

// MARK: - 错误

/// 描述 Keychain 读写状态及令牌解码失败。
enum KeychainError: Error, LocalizedError {
    case missing
    case unexpectedData
    case status(OSStatus)

    var errorDescription: String? {
        switch self {
        case .missing:               return "未找到已保存的登录凭据"
        case .unexpectedData:        return "登录凭据数据格式异常"
        case .status(let code):      return "Keychain 操作失败（状态码 \(code)）"
        }
    }

    /// 暂态不可用：设备尚未首次解锁（BFU）或 Keychain 暂不可达。
    /// 凭据仍然存在，调用方必须保留会话并等待重试，不得据此注销。
    var isTransientUnavailable: Bool {
        guard case .status(let code) = self else { return false }
        return code == errSecInteractionNotAllowed
            || code == errSecNotAvailable
            || code == errSecIO
    }
}
