import Foundation

/// 使用来源已明确给出的 RJ 身份取官方封面；不探测编号或改写作品身份。
enum ExternalDLsiteArtwork {
    static func coverURL(catalogRJ: String?, baseURL: URL = URL(string: "https://img.dlsite.jp")!) -> URL? {
        guard let catalogRJ, let rj = ExternalRJPattern.normalized(catalogRJ),
              let number = Int(rj.dropFirst(2)), number > 0 else { return nil }
        let rounded = String(((number + 999) / 1000) * 1000)
        let group = String(repeating: "0", count: max(0, rj.count - 2 - rounded.count)) + rounded
        return baseURL.appendingPathComponent("modpub/images2/work/doujin/RJ\(group)/\(rj)_img_main.jpg")
    }
}
