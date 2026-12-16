import Foundation

/// 使用来源已明确给出的 DLsite 目录编号（RJ/VJ/BJ）取官方封面；不探测编号或改写作品身份。
enum ExternalDLsiteArtwork {
    static func coverURL(catalogRJ: String?, baseURL: URL = URL(string: "https://img.dlsite.jp")!) -> URL? {
        guard let catalogRJ, let code = ExternalRJPattern.normalizedCatalogCode(catalogRJ),
              let number = Int(code.dropFirst(2)), number > 0 else { return nil }
        let prefix = String(code.prefix(2))
        let category: String
        switch prefix {
        case "VJ": category = "professional"
        case "BJ": category = "books"
        default: category = "doujin"
        }
        let rounded = String(((number + 999) / 1000) * 1000)
        let group = String(repeating: "0", count: max(0, code.count - 2 - rounded.count)) + rounded
        return baseURL.appendingPathComponent("modpub/images2/work/\(category)/\(prefix)\(group)/\(code)_img_main.jpg")
    }

    /// 识别 DLsite 返回的官方无图占位链接（如 `no_img_main.gif`），避免将其当成有效封面缓存或展示。
    static func isPlaceholderImageURL(_ url: URL) -> Bool {
        let lowerPath = url.path.lowercased()
        let fileName = url.lastPathComponent.lowercased()
        return fileName.contains("no_img")
            || fileName.contains("no_image")
            || fileName.contains("noimage")
            || fileName.contains("now_printing")
            || fileName.contains("nowprinting")
            || lowerPath.contains("/no_img")
            || lowerPath.contains("/no_image")
    }

    static func isPlaceholderImageURLString(_ raw: String?) -> Bool {
        guard var trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return false
        }
        if trimmed.hasPrefix("//") {
            trimmed = "https:" + trimmed
        }
        if let url = URL(string: trimmed) {
            return isPlaceholderImageURL(url)
        }
        let lower = trimmed.lowercased()
        return lower.contains("no_img")
            || lower.contains("no_image")
            || lower.contains("noimage")
            || lower.contains("now_printing")
            || lower.contains("nowprinting")
    }

    /// 规范化 DLsite 返回的封面链接（兼容 `//img.dlsite.jp/...` 协议相对路径），并过滤占位图。
    static func normalizedRemoteImageURL(_ raw: String?) -> URL? {
        guard var trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        if trimmed.hasPrefix("//") {
            trimmed = "https:" + trimmed
        }
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http",
              !isPlaceholderImageURL(url) else {
            return nil
        }
        return url
    }
}
