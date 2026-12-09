import Foundation
import Observation

/// 进入外源页面后激活浏览与播放；当前页面内保留用户选择。
@MainActor
@Observable
final class ExternalSourcesSettings {
    private(set) var isEnabled: Bool

    /// 选中来源的 provider/instance 组合标识。
    private(set) var selectedProviderID: String

    private let defaults: UserDefaults
    private let enabledKey = "neiro.externalSources.enabled"
    private let selectedKey = "neiro.externalSources.selectedProvider"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.isEnabled = Self.boolValue(in: defaults, forKey: enabledKey, default: false)
        let stored = defaults.string(forKey: selectedKey) ?? ""
        self.selectedProviderID = stored.isEmpty ? ExternalSourceID.defaultProviderID : stored
    }

    func setEnabled(_ value: Bool) {
        isEnabled = value
        defaults.set(value, forKey: enabledKey)
    }

    /// 新打开页面默认选中默认外部音源；离开页面不禁用正在播放的来源。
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
        defaults.set(resolved, forKey: selectedKey)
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
    static let jasmr = "\(jasmrProvider)|\(jasmrInstance)"
    static let hentaiAsmr = "\(hentaiAsmrProvider)|\(hentaiAsmrInstance)"
    static let japaneseAsmr = "\(japaneseAsmrProvider)|\(japaneseAsmrInstance)"
    static let asmrHentai = "\(asmrHentaiProvider)|\(asmrHentaiInstance)"
    static let asmr18Fans = "\(asmr18FansProvider)|\(asmr18FansInstance)"

    /// 来源展示顺序与每次新打开页面的默认来源保持一致。
    static let allProviderIDs = [jasmr, asmrHentai, asmr18Fans, hentaiAsmr, japaneseAsmr, alistMoon, alistGay]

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

    /// 界面展示名：使用可读的品牌写法，不直接暴露域名或内部标识。
    static func displayName(for providerID: String) -> String {
        switch providerID {
        case alistMoon: return "ASMRMoon"
        case alistGay: return "ASMRGay"
        case jasmr: return "JASMR"
        case hentaiAsmr: return "HentaiASMR"
        case japaneseAsmr: return "JapaneseASMR"
        case asmrHentai: return "ASMRHentai"
        case asmr18Fans: return "ASMR18Fans"
        default: return providerID
        }
    }

    /// 卡片角标用的短名，控制长度避免挤压标题。
    static func badgeName(for providerID: String) -> String {
        switch providerID {
        case alistMoon: return "Moon"
        case alistGay: return "Gay"
        case jasmr: return "JASMR"
        case hentaiAsmr: return "HentaiASMR"
        case japaneseAsmr: return "JapaneseASMR"
        case asmrHentai: return "ASMRHentai"
        case asmr18Fans: return "ASMR18Fans"
        default: return providerID
        }
    }
}
