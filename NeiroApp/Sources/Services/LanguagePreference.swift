import SwiftUI

/// 界面语言偏好。
///
/// 默认跟随系统；用户固定语言后写入 UserDefaults，重启后沿用。
/// 系统语言不属于我们支持的三种时，回落到简体中文（而不是让 CFBundle
/// 从已声明的语言里随便挑一个，那会把繁体中文等用户带到日语界面）。
@MainActor
@Observable
final class LanguagePreference {
    static let shared = LanguagePreference()

    static let storageKey = "neiro.interfaceLanguage"

    /// 我们真正随包分发的语言。三者之外一律回落到简体中文。
    static let supportedIdentifiers = ["zh-Hans", "ja", "en"]
    static let fallbackIdentifier = "zh-Hans"

    /// 选项顺序即下拉列表顺序：跟随系统、简体中文、日本语、English。
    enum Choice: String, CaseIterable, Identifiable, Hashable {
        case system
        case simplifiedChinese = "zh-Hans"
        case japanese = "ja"
        case english = "en"

        var id: String { rawValue }

        /// 固定语言代码；跟随系统时为 nil。
        var localeIdentifier: String? {
            self == .system ? nil : rawValue
        }

        /// 选项名称用各自语言书写，用户在任意界面语言下都能找到自己的语言。
        /// 只有「跟随系统」需要翻译，因此按当前界面语言取词。
        func displayName(in locale: Locale) -> String {
            switch self {
            case .system:
                return Self.localizedSystemLabel(in: locale)
            case .simplifiedChinese:
                return "简体中文"
            case .japanese:
                return "日本語"
            case .english:
                return "English"
            }
        }

        /// 在指定语言的 .lproj 中取「跟随系统」的译法。
        private static func localizedSystemLabel(in locale: Locale) -> String {
            let identifier = locale.identifier.replacingOccurrences(of: "_", with: "-")
            let language = identifier.split(separator: "-").first.map(String.init) ?? identifier
            guard let path = Bundle.main.path(forResource: language, ofType: "lproj"),
                  let bundle = Bundle(path: path) else {
                return NeiroLocalization.string("跟随系统")
            }
            return bundle.localizedString(forKey: "跟随系统",
                                          value: "跟随系统",
                                          table: "Localizable")
        }
    }

    var choice: Choice {
        didSet {
            guard choice != oldValue else { return }
            defaults.set(choice.rawValue, forKey: Self.storageKey)
        }
    }

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        // 已保存的选择优先；没有保存或值已失效时跟随系统。
        let stored = defaults.string(forKey: Self.storageKey)
        self.choice = stored.flatMap(Choice.init(rawValue:)) ?? .system
    }

    /// 注入 `\.locale` 的语言。跟随系统时也给出明确结果，不使用
    /// `Locale.autoupdatingCurrent`——那样会让 CFBundle 自行挑选，产生日语误判。
    var resolvedLocale: Locale {
        Locale(identifier: resolvedIdentifier)
    }

    /// 实际生效的语言标识。
    var resolvedIdentifier: String {
        choice.localeIdentifier ?? Self.systemIdentifier
    }

    /// 系统语言映射到我们支持的语言；不认识的一律回落简体中文。
    ///
    /// `nonisolated`：只读 `Locale.preferredLanguages` 与静态常量，不碰 actor 状态，
    /// 但 `NeiroLocalization` 需要在非主线程上下文里取用。
    nonisolated static var systemIdentifier: String {
        let preferred = Locale.preferredLanguages
        for identifier in preferred {
            if let matched = match(identifier) {
                return matched
            }
        }
        return fallbackIdentifier
    }

    /// 把任意语言标识归一到支持列表里的一个；无法归一返回 nil。
    ///
    /// 先按去掉地区后缀的语言码判断，再按脚本细分中文，
    /// 这样 `zh-Hant-TW`、`zh-Hant`、`zh-TW` 都落到简体中文，
    /// 而不是被 CFBundle 当成「不匹配」再挑到日语。
    nonisolated static func match(_ identifier: String) -> String? {
        let normalized = identifier.replacingOccurrences(of: "_", with: "-").lowercased()
        guard let language = normalized.split(separator: "-").first.map(String.init),
              !language.isEmpty else {
            return nil
        }
        switch language {
        case "zh":
            return "zh-Hans"
        case "ja":
            return "ja"
        case "en":
            return "en"
        default:
            return nil
        }
    }
}
