import Foundation
import Observation

/// 外源网站入口的呈现方式：默认挂载于设置半屏内，也可切换至主页顶部「切换来源」。
enum ExternalSourceEntryPlacement: String, CaseIterable, Sendable {
    case settings
    case home

    var titleKey: String {
        switch self {
        case .settings: return "设置"
        case .home: return "主页"
        }
    }
}

/// 管理外源网站总开关、展示位置、自定义排序与主页活动外源。
@MainActor
@Observable
final class ExternalSourcesSettings {
    static let shared = ExternalSourcesSettings()

    static let enabledStorageKey = "neiro.externalSources.enabled"
    static let selectedProviderStorageKey = "neiro.externalSources.selectedProvider"
    static let entryPlacementStorageKey = "neiro.externalSources.entryPlacement"
    static let providerOrderStorageKey = "neiro.externalSources.providerOrder"
    static let activeHomeProviderStorageKey = "neiro.externalSources.activeHomeProvider"

    private(set) var isEnabled: Bool

    /// 设置半屏模式下当前选中的来源 `provider|instance` 组合标识。
    private(set) var selectedProviderID: String

    /// 外源网站入口位置（默认 `.settings` 设置半屏，可切换至 `.home` 主页）。
    private(set) var entryPlacement: ExternalSourceEntryPlacement

    /// 外源网站展示顺序（默认遵循 `ExternalSourceID.allProviderIDs`，支持在账户管理页内拖动调整）。
    private(set) var orderedProviderIDs: [String]

    /// 主页模式下当前激活的外源网站标识；`nil` 表示当前为主站或自建服务器。
    private(set) var activeHomeProviderID: String?

    /// 状态切换或排序变更代次，驱动首页顶栏、设置页与切源面板刷新。
    private(set) var switchRevision: UInt64 = 0

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.isEnabled = Self.boolValue(in: defaults, forKey: Self.enabledStorageKey, default: true)
        let storedOrder = Self.normalizedOrder(defaults.stringArray(forKey: Self.providerOrderStorageKey))
        self.orderedProviderIDs = storedOrder

        let stored = defaults.string(forKey: Self.selectedProviderStorageKey) ?? ""
        self.selectedProviderID = ExternalSourceID.allProviderIDs.contains(stored)
            ? stored
            : (storedOrder.first ?? ExternalSourceID.defaultProviderID)

        let rawPlacement = defaults.string(forKey: Self.entryPlacementStorageKey) ?? ""
        self.entryPlacement = ExternalSourceEntryPlacement(rawValue: rawPlacement) ?? .settings

        let rawHome = defaults.string(forKey: Self.activeHomeProviderStorageKey) ?? ""
        if self.isEnabled,
           self.entryPlacement == .home,
           ExternalSourceID.allProviderIDs.contains(rawHome) {
            self.activeHomeProviderID = rawHome
        } else {
            self.activeHomeProviderID = nil
        }
    }

    var isHomeEntryAvailable: Bool {
        isEnabled && entryPlacement == .home
    }

    var isHomeExternalActive: Bool {
        isHomeEntryAvailable && activeHomeProviderID != nil
    }

    func setEnabled(_ value: Bool) {
        guard isEnabled != value else { return }
        isEnabled = value
        defaults.set(value, forKey: Self.enabledStorageKey)
        if !value && activeHomeProviderID != nil {
            activeHomeProviderID = nil
            defaults.removeObject(forKey: Self.activeHomeProviderStorageKey)
        }
        switchRevision &+= 1
    }

    func setEntryPlacement(_ placement: ExternalSourceEntryPlacement) {
        guard entryPlacement != placement else { return }
        entryPlacement = placement
        defaults.set(placement.rawValue, forKey: Self.entryPlacementStorageKey)
        if placement != .home && activeHomeProviderID != nil {
            activeHomeProviderID = nil
            defaults.removeObject(forKey: Self.activeHomeProviderStorageKey)
        }
        switchRevision &+= 1
    }

    /// 选中首页顶栏里的某个外源网站（需总开关开启且处于主页模式）。
    func selectHomeProvider(_ providerID: String) {
        guard isEnabled,
              entryPlacement == .home,
              ExternalSourceID.allProviderIDs.contains(providerID) else { return }
        setSelectedProviderID(providerID)
        if activeHomeProviderID != providerID {
            activeHomeProviderID = providerID
            defaults.set(providerID, forKey: Self.activeHomeProviderStorageKey)
            switchRevision &+= 1
        }
    }

    /// 切换回外源模式时优先保留当前或最近浏览的外源站点，缺省取排序首位。
    func selectPreferredHomeProvider() {
        let preferred = [activeHomeProviderID, selectedProviderID, orderedProviderIDs.first]
            .compactMap { $0 }
            .first { ExternalSourceID.allProviderIDs.contains($0) }
            ?? ExternalSourceID.defaultProviderID
        selectHomeProvider(preferred)
    }

    /// 切回主站或自建服务器时清除首页激活的外源网站状态。
    func clearHomeSelection() {
        guard activeHomeProviderID != nil else { return }
        activeHomeProviderID = nil
        defaults.removeObject(forKey: Self.activeHomeProviderStorageKey)
        switchRevision &+= 1
    }

    /// 在外源网站分区内拖动调整显示顺序。
    func moveProviders(fromOffsets source: IndexSet, toOffset destination: Int) {
        orderedProviderIDs.move(fromOffsets: source, toOffset: destination)
        defaults.set(orderedProviderIDs, forKey: Self.providerOrderStorageKey)
        switchRevision &+= 1
    }

    /// 备份恢复或外部偏好更新后重新从持久化存储载入配置。
    func reloadFromDefaults(_ sourceDefaults: UserDefaults? = nil) {
        let targetDefaults = sourceDefaults ?? defaults
        isEnabled = Self.boolValue(in: targetDefaults, forKey: Self.enabledStorageKey, default: true)
        orderedProviderIDs = Self.normalizedOrder(targetDefaults.stringArray(forKey: Self.providerOrderStorageKey))

        let rawPlacement = targetDefaults.string(forKey: Self.entryPlacementStorageKey) ?? ""
        entryPlacement = ExternalSourceEntryPlacement(rawValue: rawPlacement) ?? .settings

        let stored = targetDefaults.string(forKey: Self.selectedProviderStorageKey) ?? ""
        if ExternalSourceID.allProviderIDs.contains(stored) {
            selectedProviderID = stored
        } else {
            selectedProviderID = orderedProviderIDs.first ?? ExternalSourceID.defaultProviderID
        }

        let rawHome = targetDefaults.string(forKey: Self.activeHomeProviderStorageKey) ?? ""
        if isEnabled,
           entryPlacement == .home,
           ExternalSourceID.allProviderIDs.contains(rawHome) {
            activeHomeProviderID = rawHome
        } else {
            activeHomeProviderID = nil
            targetDefaults.removeObject(forKey: Self.activeHomeProviderStorageKey)
        }
        switchRevision &+= 1
    }

    /// 新打开页面默认选中默认外源网站；离开页面不禁用正在播放的来源。
    func activateForBrowsing() {
        setEnabled(true)
        setSelectedProviderID(ExternalSourceID.defaultProviderID)
    }

    /// 未知标识回退默认来源，避免历史设置残留导致入口空白。
    func setSelectedProviderID(_ value: String) {
        let resolved = ExternalSourceID.allProviderIDs.contains(value)
            ? value
            : ExternalSourceID.defaultProviderID
        selectedProviderID = resolved
        defaults.set(resolved, forKey: Self.selectedProviderStorageKey)
    }

    private static func normalizedOrder(_ raw: [String]?) -> [String] {
        guard let raw, !raw.isEmpty else { return ExternalSourceID.allProviderIDs }
        var seen: Set<String> = []
        var result: [String] = []
        for id in raw where ExternalSourceID.allProviderIDs.contains(id) && seen.insert(id).inserted {
            result.append(id)
        }
        for id in ExternalSourceID.allProviderIDs where seen.insert(id).inserted {
            result.append(id)
        }
        return result
    }

    private static func boolValue(in defaults: UserDefaults, forKey key: String, default defaultValue: Bool) -> Bool {
        guard let value = defaults.object(forKey: key) else { return defaultValue }
        if let bool = value as? Bool { return bool }
        return defaultValue
    }
}

/// 外部音源标识常量，供设置、provider 与 UI 共用，避免字符串散落。
enum ExternalSourceID {
    static let alistProvider = "alist"
    static let alistMoonInstance = "asmrmoon.com"
    static let alistGayInstance = "asmrgay.com"
    static let alistRainyAsmrInstance = "rainyasmr.com"

    static let jasmrProvider = "jasmr"
    static let jasmrInstance = "jasmr.net"
    static let hentaiAsmrProvider = "hentaiasmr"
    static let hentaiAsmrInstance = "hentaiasmr.moe"
    static let japaneseAsmrProvider = "japaneseasmr"
    static let japaneseAsmrInstance = "japaneseasmr.com"
    static let asmrHentaiProvider = "asmrhentai"
    static let asmrHentaiInstance = "asmrhentai.net"
    static let asmr18FansProvider = "asmr18fans"
    static let asmr18FansInstance = "asmr18.fans"

    static let alistMoon = "\(alistProvider)|\(alistMoonInstance)"
    static let alistGay = "\(alistProvider)|\(alistGayInstance)"
    static let alistRainyAsmr = "\(alistProvider)|\(alistRainyAsmrInstance)"
    static let jasmr = "\(jasmrProvider)|\(jasmrInstance)"
    static let hentaiAsmr = "\(hentaiAsmrProvider)|\(hentaiAsmrInstance)"
    static let japaneseAsmr = "\(japaneseAsmrProvider)|\(japaneseAsmrInstance)"
    static let asmrHentai = "\(asmrHentaiProvider)|\(asmrHentaiInstance)"
    static let asmr18Fans = "\(asmr18FansProvider)|\(asmr18FansInstance)"

    /// 来源展示顺序与每次新打开页面的默认来源保持一致。
    static let allProviderIDs = [jasmr, asmrHentai, asmr18Fans, hentaiAsmr, japaneseAsmr, alistMoon, alistGay, alistRainyAsmr]

    /// 未选择或设置残留时使用的默认来源。
    static let defaultProviderID = jasmr

    /// 是否采用富信息卡片与详情页排布（DLsite 资料 + 增强标签行）。
    static func usesRichCatalogPresentation(providerID: String) -> Bool {
        providerID == jasmrProvider
            || providerID == hentaiAsmrProvider
            || providerID == asmrHentaiProvider
            || providerID == asmr18FansProvider
            || providerID == japaneseAsmrProvider
    }

    /// 界面展示名：统一全大写并附完整域名后缀，与 ASMR.ONE 保持视觉一致。
    static func displayName(for providerID: String) -> String {
        switch providerID {
        case alistMoon: return "ASMRMOON.COM"
        case alistGay: return "ASMRGAY.COM"
        case alistRainyAsmr: return "RAINYASMR.COM"
        case jasmr: return "JASMR.NET"
        case hentaiAsmr: return "HENTAIASMR.MOE"
        case japaneseAsmr: return "JAPANESEASMR.COM"
        case asmrHentai: return "ASMRHENTAI.NET"
        case asmr18Fans: return "ASMR18.FANS"
        default: return providerID
        }
    }

    /// 与 `ExternalSourcePingItem.allSites` 对应的测速标识，用于在切源列表读取实时延迟。
    static func pingSiteID(for providerID: String) -> String? {
        switch providerID {
        case jasmr: return "jasmr"
        case hentaiAsmr: return "hentai-asmr"
        case asmr18Fans: return "asmr18fans"
        case japaneseAsmr: return "japanese-asmr"
        case asmrHentai: return "asmr-hentai"
        case alistMoon: return "asmrmoon"
        case alistGay: return "asmrgay"
        case alistRainyAsmr: return "rainyasmr"
        default: return nil
        }
    }

    /// 卡片角标用的短名，控制长度避免挤压标题。
    static func badgeName(for providerID: String) -> String {
        switch providerID {
        case alistMoon: return "Moon"
        case alistGay: return "Gay"
        case alistRainyAsmr: return "RainyASMR"
        case jasmr: return "JASMR"
        case hentaiAsmr: return "HentaiASMR"
        case japaneseAsmr: return "JapaneseASMR"
        case asmrHentai: return "ASMRHentai"
        case asmr18Fans: return "ASMR18Fans"
        default: return providerID
        }
    }

    /// 卡片左下角统一使用的两字母站点缩写，兼顾已知站与自定义目录源。
    static func twoLetterCode(for combinedKey: String) -> String {
        let parts = combinedKey.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false)
        if parts.count == 2 {
            return twoLetterCode(providerID: String(parts[0]), instanceID: String(parts[1]))
        }
        return twoLetterCode(providerID: combinedKey, instanceID: "")
    }

    static func twoLetterCode(providerID: String, instanceID: String) -> String {
        let combined = instanceID.isEmpty ? providerID : "\(providerID)|\(instanceID)"
        switch combined {
        case jasmr, jasmrProvider: return "JM"
        case hentaiAsmr, hentaiAsmrProvider: return "HA"
        case asmr18Fans, asmr18FansProvider: return "AF"
        case japaneseAsmr, japaneseAsmrProvider: return "JA"
        case asmrHentai, asmrHentaiProvider: return "AH"
        case alistMoon: return "MN"
        case alistGay: return "AG"
        case alistRainyAsmr: return "RA"
        default:
            let seed = (instanceID.isEmpty ? providerID : instanceID).uppercased()
            let letters = seed.filter { $0.isLetter || $0.isNumber }
            if letters.count >= 2 { return String(letters.prefix(2)) }
            return letters.isEmpty ? "EX" : letters
        }
    }

    /// 判断是否属于文件目录树形式的外源（如 OpenList / AList）。
    static func isDirectoryProvider(providerID: String) -> Bool {
        providerID == alistProvider || providerID.hasPrefix("\(alistProvider)|")
    }
}
