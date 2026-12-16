import Foundation
@testable import Neiro

/// 最小可注入失败的内存 Keychain（同时实现 AuthKeychain 与 AccountTokenKeychain 协议）。
/// 仅在 @MainActor（AuthSession / SelfHostedServerStore / 测试）访问，无需 Sendable。
final class FakeKeychain: AuthKeychain, AccountTokenKeychain {
    private var stored: String?
    private var scopedTokens: [String: String] = [:]
    var saveShouldFail = false
    /// 区分读取失败与凭据缺失。
    var readShouldFail = false
    /// 读取失败时抛出的具体错误；用于区分永久损坏与设备锁定等暂态不可用。
    var readFailure: KeychainError = .unexpectedData
    var deleteShouldFail = false

    init(token: String? = nil) { self.stored = token }

    func saveToken(_ token: String) throws {
        if saveShouldFail { throw KeychainError.unexpectedData }
        stored = token
    }
    func readToken() throws -> String {
        if readShouldFail { throw readFailure }
        guard let t = stored else { throw KeychainError.missing }
        return t
    }
    func deleteToken() throws {
        if deleteShouldFail { throw KeychainError.unexpectedData }
        stored = nil
    }
    func saveToken(_ token: String, forAccountKey accountKey: String) throws {
        if saveShouldFail { throw KeychainError.unexpectedData }
        scopedTokens[accountKey] = token
    }
    func readToken(forAccountKey accountKey: String) throws -> String {
        if readShouldFail { throw readFailure }
        guard let token = scopedTokens[accountKey] else { throw KeychainError.missing }
        return token
    }
    func deleteToken(forAccountKey accountKey: String) throws {
        if deleteShouldFail { throw KeychainError.unexpectedData }
        scopedTokens.removeValue(forKey: accountKey)
    }
    func hasLegacyToken() -> Bool { stored != nil }
    var hasToken: Bool { stored != nil }
}
