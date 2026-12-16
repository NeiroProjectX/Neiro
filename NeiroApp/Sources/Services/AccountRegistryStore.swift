import Foundation
import Observation

/// 维护已登录账号列表顺序、当前活动账号标识以及卡片展示用收听/歌单摘要。
/// 删除账号仅移除注册表条目（及 Keychain 凭据），保留各账号的本地数据库与文件以支持重登恢复。
@MainActor
@Observable
final class AccountRegistryStore {
    struct AccountProfile: Codable, Equatable, Identifiable, Sendable {
        var id: String { accountKey }
        let accountKey: String
        var user: AccountUser
        var ownedPlaylistCount: Int?
        var totalListeningSeconds: Double?
        var lastActiveAt: Date

        var resolvedDisplayName: String {
            let trimmed = user.name.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? NeiroLocalization.string("已登录") : trimmed
        }
    }

    private struct Envelope: Codable {
        let version: Int
        var activeAccountKey: String?
        var accounts: [AccountProfile]
    }

    private(set) var accounts: [AccountProfile] = []
    private(set) var activeAccountKey: String?

    var activeProfile: AccountProfile? {
        guard let activeAccountKey else { return nil }
        return accounts.first { $0.accountKey == activeAccountKey }
    }

    var hasSavedAccounts: Bool { !accounts.isEmpty }

    @ObservationIgnored private let fileURL: URL?
    @ObservationIgnored private let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.sortedKeys]
        return e
    }()
    @ObservationIgnored private let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    init(fileURL: URL? = AccountStorageScope.registryURL()) {
        self.fileURL = fileURL
        if let fileURL {
            try? FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            if let envelope = Self.loadEnvelope(at: fileURL, decoder: decoder) {
                self.accounts = envelope.accounts
                if let active = envelope.activeAccountKey,
                   envelope.accounts.contains(where: { $0.accountKey == active }) {
                    self.activeAccountKey = active
                } else {
                    self.activeAccountKey = nil
                }
            }
        }
    }

    /// 登记或刷新账号资料，并立即将其设为当前活动账号。
    @discardableResult
    func upsertAndActivate(user: AccountUser, at date: Date = Date()) -> String? {
        guard let key = AccountStorageScope.accountKey(for: user) else { return nil }
        if let index = accounts.firstIndex(where: { $0.accountKey == key }) {
            accounts[index].user = user
            accounts[index].lastActiveAt = date
        } else {
            let profile = AccountProfile(
                accountKey: key,
                user: user,
                ownedPlaylistCount: nil,
                totalListeningSeconds: nil,
                lastActiveAt: date
            )
            accounts.append(profile)
        }
        activeAccountKey = key
        persist()
        return key
    }

    /// 切换当前活动账号；传入 `nil` 表示切回访客未登录状态（不删除账号列表与统计）。
    func setActiveAccount(_ key: String?, at date: Date = Date()) {
        guard let key else {
            guard activeAccountKey != nil else { return }
            activeAccountKey = nil
            persist()
            return
        }
        guard let index = accounts.firstIndex(where: { $0.accountKey == key }) else { return }
        accounts[index].lastActiveAt = date
        activeAccountKey = key
        persist()
    }

    /// 拖动调整多账号列表顺序。
    func moveAccounts(fromOffsets source: IndexSet, toOffset destination: Int) {
        accounts.move(fromOffsets: source, toOffset: destination)
        persist()
    }

    /// 从列表移除账号条目；不删除该账号磁盘上的统计与头像文件。
    func removeAccount(accountKey: String) {
        let beforeCount = accounts.count
        accounts.removeAll { $0.accountKey == accountKey }
        let removedActive = activeAccountKey == accountKey
        if removedActive {
            activeAccountKey = nil
        }
        if accounts.count != beforeCount || removedActive {
            persist()
        }
    }

    /// 更新指定账号的收听秒数与自建歌单数量摘要。
    func updateStats(
        forAccountKey key: String,
        listeningSeconds: Double? = nil,
        ownedPlaylistCount: Int? = nil
    ) {
        guard let index = accounts.firstIndex(where: { $0.accountKey == key }) else { return }
        var changed = false
        if let listeningSeconds {
            let clamped = max(0, listeningSeconds)
            if accounts[index].totalListeningSeconds != clamped {
                accounts[index].totalListeningSeconds = clamped
                changed = true
            }
        }
        if let ownedPlaylistCount {
            let clamped = max(0, ownedPlaylistCount)
            if accounts[index].ownedPlaylistCount != clamped {
                accounts[index].ownedPlaylistCount = clamped
                changed = true
            }
        }
        if changed {
            persist()
        }
    }

    /// 刷新指定账号最新服务端用户资料（不改变列表顺序与当前选中态）。
    func refreshUser(_ user: AccountUser, forAccountKey key: String) {
        guard let index = accounts.firstIndex(where: { $0.accountKey == key }) else { return }
        if accounts[index].user != user {
            accounts[index].user = user
            persist()
        }
    }

    private func persist() {
        guard let fileURL else { return }
        let envelope = Envelope(version: 1, activeAccountKey: activeAccountKey, accounts: accounts)
        guard let data = try? encoder.encode(envelope) else { return }
        try? data.write(to: fileURL, options: .atomic)
    }

    private static func loadEnvelope(at url: URL, decoder: JSONDecoder) -> Envelope? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
        guard let envelope = try? decoder.decode(Envelope.self, from: data),
              envelope.version == 1 else { return nil }
        return envelope
    }
}

/// 账号卡片摘要格式化工具：生成「收听 X 小时 · Y 歌单」。
enum AccountSummaryFormatter {
    nonisolated static func formattedHours(fromSeconds seconds: Double?) -> String {
        let totalHours = max(0, (seconds ?? 0) / 3600.0)
        if totalHours < 0.05 {
            return "0"
        }
        let roundedOneDecimal = (totalHours * 10).rounded() / 10
        if roundedOneDecimal.truncatingRemainder(dividingBy: 1) == 0 {
            return String(Int(roundedOneDecimal))
        }
        return String(format: "%.1f", roundedOneDecimal)
    }

    nonisolated static func compactSubtitle(seconds: Double?, ownedPlaylistCount: Int?) -> String {
        let hours = formattedHours(fromSeconds: seconds)
        let count = max(0, ownedPlaylistCount ?? 0)
        return String(format: NeiroLocalization.string("收听 %@ 小时 · %lld 歌单"), hours, Int64(count))
    }

    nonisolated static func compactHoursSubtitle(seconds: Double?) -> String {
        let hours = formattedHours(fromSeconds: seconds)
        return String(format: NeiroLocalization.string("收听 %@ 小时"), hours)
    }
}
