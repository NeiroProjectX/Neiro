import Foundation
import SwiftUI

/// 应用内本地化文本解析器。
/// 提供基于应用当前语言环境的字符串本地化，支持非 SwiftUI 文本上下文。
enum NeiroLocalization {
    /// 语言表名。
    static let table = "Localizable"

    /// 按当前选择解析。
    static func string(_ key: String) -> String {
        resolved(in: currentIdentifier, forKey: key)
    }

    /// 按指定语言解析（用于循环内避免重复读取 UserDefaults）。
    static func string(_ key: String, in identifier: String) -> String {
        resolved(in: identifier, forKey: key)
    }

    /// 实际生效的语言标识；没有保存过则回落到系统语言归一结果。
    static var currentIdentifier: String {
        let stored = UserDefaults.standard.string(forKey: LanguagePreference.storageKey)
        if let stored, LanguagePreference.supportedIdentifiers.contains(stored) {
            return stored
        }
        return LanguagePreference.systemIdentifier
    }

    private static func resolved(in identifier: String, forKey key: String) -> String {
        guard let bundle = bundle(for: identifier) else { return key }
        // 中文原文即键：命中返回译文，未命中回落键本身。
        return bundle.localizedString(forKey: key, value: key, table: table)
    }

    private static func bundle(for identifier: String) -> Bundle? {
        guard let path = Bundle.main.path(forResource: identifier, ofType: "lproj") else {
            return nil
        }
        return Bundle(path: path)
    }
}

// 不支持 LocalizedStringKey 到 String 的逆向解析，需使用中文键与 string(_:)。

extension String {
    /// 将当前字符串作为本地化键解析为对应语言文案，未命中时返回原文。
    var neiroLocalized: String { NeiroLocalization.string(self) }
}
