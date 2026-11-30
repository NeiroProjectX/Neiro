import Foundation
@testable import Neiro

/// 最小可注入失败的 Keychain（AuthKeychain 协议）。
/// 仅在 @MainActor（AuthSession / 测试）访问，无需 Sendable。
final class FakeKeychain: AuthKeychain {
    private var stored: String?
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
    var hasToken: Bool { stored != nil }
}
