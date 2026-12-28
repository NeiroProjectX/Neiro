import Foundation

enum Asmr18FansMediaSource: Sendable, Equatable {
    case direct(URL)
    case signedPlayAPI(apiURL: URL, contentID: String, filePath: String, referer: URL)
}

struct Asmr18FansParsedMedia: Sendable {
    let rawTrackKey: String
    let title: String
    let url: URL
    let source: Asmr18FansMediaSource
    let duration: Double?

    init(
        rawTrackKey: String,
        title: String,
        url: URL,
        source: Asmr18FansMediaSource? = nil,
        duration: Double?
    ) {
        self.rawTrackKey = rawTrackKey
        self.title = title
        self.url = url
        self.source = source ?? .direct(url)
        self.duration = duration
    }
}

struct Asmr18FansParsedDetail: Sendable {
    let coverURL: URL?
    let media: [Asmr18FansParsedMedia]
    let chapters: [ExternalAudioChapter]
}

/// 只读取本作品的播放器声明；支持传统直链/packer 与 2026-12-26 新版 `data-hls`/`data-file`/`api/play.php` 协议。
enum Asmr18FansPageParser {
    static let siteHost = "asmr18.fans"
    static let signedMediaHost = "hls.asmr18.fans"
    private static let allowedMediaHosts: Set<String> = ["cdn3.cloudintech.net", "hls.asmr18.fans"]
    private static let defaultSignedPlayAPIPath = "/wp-content/themes/ASMR18/api/play.php"
    private static let maximumScriptBytes = 128 * 1024
    private static let maximumUnpackedBytes = 256 * 1024
    private static let literalPattern = #"(?:'(?:\\.|[^'\\])*'|"(?:\\.|[^"\\])*")"#
    private static let identifierPattern = #"[A-Za-z_$][A-Za-z0-9_$]*"#

    /// 只接收榜单正文中的作品链接；导航、广告与侧栏不能混入排名。
    static func parseRanking(html: String, pageURL: URL) throws -> [URL] {
        guard html.utf8.count <= ExternalHTTPValidator.maximumBodyBytes, isSiteURL(pageURL) else {
            throw malformed("ranking identity or size")
        }
        let document = try replacing(#"<!--.*?-->|<style\b[^>]*>.*?</style\s*>"#, in: html, with: "")
        let canonicals = try tags("link", in: document).filter { $0["rel"]?.lowercased() == "canonical" }
        guard canonicals.count == 1, canonicals[0]["href"].flatMap(URL.init(string:)) == pageURL else {
            throw malformed("ranking canonical page")
        }
        let main = try elements("div", in: document) { $0["id"] == "main" }
        guard main.count == 1 else { throw malformed("ranking content") }
        let lists = try elements("div", in: main[0].body) { hasClass("post-list", attributes: $0) }
        guard lists.count == 1 else { throw malformed("ranking list") }
        let anchors = try elements("a", in: lists[0].body)
        guard !anchors.isEmpty, anchors.count <= 100 else { throw malformed("ranking item count") }
        var slugs = Set<String>()
        return try anchors.map { anchor in
            guard let raw = anchor.attributes["href"], let url = URL(string: raw, relativeTo: pageURL)?.absoluteURL,
                  isSiteURL(url), url.path.split(separator: "/").count == 2,
                  !url.lastPathComponent.contains(","), !url.lastPathComponent.contains("\\"),
                  slugs.insert(url.lastPathComponent).inserted,
                  try elements("div", in: anchor.body, matching: { hasClass("post-list-image", attributes: $0) }).count == 1 else {
                throw malformed("ranking work permalink")
            }
            return url
        }
    }

    static func parseDetail(html: String, pageURL: URL, postID: Int) throws -> Asmr18FansParsedDetail {
        guard html.utf8.count <= ExternalHTTPValidator.maximumBodyBytes,
              postID > 0, isSiteURL(pageURL) else { throw malformed("detail identity or size") }
        let document = try replacing(#"<!--.*?-->|<style\b[^>]*>.*?</style\s*>"#, in: html, with: "")
        guard let body = try tags("body", in: document).first,
              body["class"]?.split(whereSeparator: \.isWhitespace).contains(Substring("postid-\(postID)")) == true else {
            throw malformed("post identity")
        }
        let canonicals = try tags("link", in: document).filter { $0["rel"]?.lowercased() == "canonical" }
        guard canonicals.count == 1, canonicals[0]["href"].flatMap(URL.init(string:)) == pageURL else {
            throw malformed("canonical page")
        }
        let containers = try elements("div", in: document) { $0["id"] == "post-data" }
        guard containers.count == 1 else { throw malformed("post content") }
        let content = containers[0].body
        let tabs = try elements("div", in: content) { hasClass("tab_content", attributes: $0) }
        guard !tabs.isEmpty else { throw ExternalSourceError.mediaNotFound }
        guard tabs.count <= 32 else { throw malformed("player count") }
        let labels = try elements("label", in: content)
        var media: [Asmr18FansParsedMedia] = []
        var playerKeys: [String: String] = [:]
        var chapterPlayers: [String: String] = [:]
        var coverURL: URL?
        var resolvedSignedAPIURL: URL?

        for tab in tabs {
            guard let tabID = tab.attributes["id"], tabID.hasSuffix("_content") else {
                throw malformed("player tab")
            }
            let players = try elements("video", in: tab.body) + elements("audio", in: tab.body)
            guard players.count == 1, let player = players.first, let playerID = player.attributes["id"],
                  try matches(#"^player[1-9][0-9]{0,2}$"#, in: playerID).count == 1,
                  playerKeys[playerID] == nil else { throw malformed("player identity") }
            let matchingLabels = labels.filter { $0.attributes["for"] == String(tabID.dropLast(8)) }
            guard matchingLabels.count == 1 else { throw malformed("player label") }
            let title = try plainText(matchingLabels[0].body)
            guard !title.isEmpty else { throw malformed("player title") }
            var declaredURLs = Set<URL>()
            var rawURLs = [player.attributes["src"]].compactMap { $0 }
            rawURLs += try tags("source", in: player.body).compactMap { $0["src"] }
            for raw in rawURLs { declaredURLs.insert(try mediaURL(raw)) }
            for script in try scripts(in: tab.body) where script.attributes["src"] == nil {
                let declarations = try declarations(in: unpackScript(script.body), playerID: playerID)
                for raw in declarations.media { declaredURLs.insert(try mediaURL(raw)) }
                for chapterID in declarations.chapters {
                    guard chapterPlayers[chapterID].map({ $0 == playerID }) ?? true else {
                        throw malformed("ambiguous chapter player")
                    }
                    chapterPlayers[chapterID] = playerID
                }
            }
            let duration = try player.attributes["data-duration"].map { try seconds($0, field: "media duration") }
            let rawHLS = player.attributes["data-hls"]
            let rawFile = player.attributes["data-file"]
            let key: String
            let canonicalURL: URL
            let mediaSource: Asmr18FansMediaSource

            if rawHLS != nil || rawFile != nil {
                guard let encodedHLS = rawHLS, let encodedFile = rawFile, declaredURLs.isEmpty else {
                    throw malformed("signed player tokens")
                }
                let contentID = try validatedSignedContentID(decodeReversedBase64Token(encodedHLS))
                let filePath = try validatedSignedMediaPath(decodeReversedBase64Token(encodedFile))
                let apiURL: URL
                if let existingAPI = resolvedSignedAPIURL {
                    apiURL = existingAPI
                } else {
                    apiURL = try extractSignedAPIURL(in: content, pageURL: pageURL)
                    resolvedSignedAPIURL = apiURL
                }
                var canonicalComponents = URLComponents()
                canonicalComponents.scheme = "https"
                canonicalComponents.host = signedMediaHost
                canonicalComponents.path = "/\(contentID)/\(filePath)"
                guard let placeholderURL = canonicalComponents.url,
                      isHTTPSURL(placeholderURL) else {
                    throw malformed("signed player URL")
                }
                canonicalURL = placeholderURL
                key = "post:\(postID)/media:\(signedMediaHost)/\(contentID)/\(filePath)"
                mediaSource = .signedPlayAPI(
                    apiURL: apiURL,
                    contentID: contentID,
                    filePath: filePath,
                    referer: pageURL
                )
                if player.attributes["data-chapters"] == "1" {
                    let targetName = String(tabID.dropLast(8))
                    let chapterKey: String
                    if targetName.hasPrefix("file") {
                        let suffix = String(targetName.dropFirst(4))
                        chapterKey = (suffix.isEmpty || suffix == "1") ? "chapter" : "chapter\(suffix)"
                    } else {
                        chapterKey = "chapter"
                    }
                    guard chapterPlayers[chapterKey].map({ $0 == playerID }) ?? true else {
                        throw malformed("ambiguous chapter player")
                    }
                    chapterPlayers[chapterKey] = playerID
                }
            } else {
                guard !declaredURLs.isEmpty else { throw ExternalSourceError.mediaNotFound }
                guard declaredURLs.count == 1, let url = declaredURLs.first else {
                    throw malformed("ambiguous player media")
                }
                canonicalURL = url
                key = try trackKey(postID: postID, url: url)
                mediaSource = .direct(url)
            }

            playerKeys[playerID] = key
            if let existing = media.first(where: { $0.rawTrackKey == key }) {
                guard existing.url == canonicalURL,
                      existing.source == mediaSource,
                      existing.duration == duration else {
                    throw malformed("duplicate media")
                }
            } else {
                media.append(Asmr18FansParsedMedia(
                    rawTrackKey: key,
                    title: title,
                    url: canonicalURL,
                    source: mediaSource,
                    duration: duration
                ))
            }
            if coverURL == nil, let poster = player.attributes["poster"] {
                guard let url = URL(string: poster), isHTTPSURL(url), url.host?.lowercased() == "img.dlsite.jp" else {
                    throw malformed("player poster")
                }
                coverURL = url
            }
        }
        let chapters = try parseChapters(in: content, media: media,
                                         playerKeys: playerKeys, chapterPlayers: chapterPlayers)
        return Asmr18FansParsedDetail(coverURL: coverURL, media: media, chapters: chapters)
    }

    static func trackKey(postID: Int, url: URL) throws -> String {
        guard postID > 0, let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let host = components.host else { throw malformed("track identity") }
        // 签名属于一次请求，不能进入持久轨道身份。
        return "post:\(postID)/media:\(host.lowercased())\(components.percentEncodedPath)"
    }

    /// 兼容 2026-12-26 新旧媒体协议迁移的轨道身份比对：
    /// 先精确比对；若旧身份来自 `cdn3.cloudintech.net` 等直链或改换子域名，按 `post:<id>/media:` 同名文件名比对。
    static func isCompatibleTrackKey(_ candidateKey: String, withRequestedKey requestedKey: String) -> Bool {
        if candidateKey == requestedKey { return true }
        guard let candidatePrefix = postPrefix(of: candidateKey),
              let requestedPrefix = postPrefix(of: requestedKey),
              candidatePrefix == requestedPrefix else {
            return false
        }
        guard let candidateFile = normalizedMediaFilename(of: candidateKey),
              let requestedFile = normalizedMediaFilename(of: requestedKey) else {
            return false
        }
        return candidateFile == requestedFile
    }

    static func compatibleMediaMatch(for requestedKey: String, in media: [Asmr18FansParsedMedia]) -> Asmr18FansParsedMedia? {
        if let exact = media.first(where: { $0.rawTrackKey == requestedKey }) {
            return exact
        }
        let filenameMatches = media.filter { isCompatibleTrackKey($0.rawTrackKey, withRequestedKey: requestedKey) }
        if filenameMatches.count == 1 {
            return filenameMatches[0]
        }
        if media.count == 1,
           let requestedPrefix = postPrefix(of: requestedKey),
           postPrefix(of: media[0].rawTrackKey) == requestedPrefix {
            return media[0]
        }
        return nil
    }

    private static func postPrefix(of key: String) -> Substring? {
        guard key.hasPrefix("post:"), let range = key.range(of: "/media:") else { return nil }
        return key[..<range.upperBound]
    }

    private static func normalizedMediaFilename(of key: String) -> String? {
        guard let range = key.range(of: "/media:") else { return nil }
        let suffix = String(key[range.upperBound...])
        let last = suffix.split(separator: "/").last.map(String.init)?.lowercased() ?? ""
        return last.hasSuffix(".m3u8") ? last : nil
    }

    static func isSiteURL(_ url: URL) -> Bool {
        isHTTPSURL(url) && url.host?.lowercased() == siteHost && url.query == nil && url.fragment == nil
    }

    static func plainText(_ html: String) throws -> String {
        try decodedEntities(replacing(#"<[^>]*>"#, in: html, with: " "))
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private static func mediaURL(_ raw: String) throws -> URL {
        guard let url = URL(string: raw), isHTTPSURL(url),
              let host = url.host?.lowercased(), allowedMediaHosts.contains(host),
              url.fragment == nil, !url.path.contains("\\"),
              !url.path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }) else {
            throw malformed("media URL")
        }
        guard url.pathExtension.lowercased() == "m3u8" else { throw ExternalSourceError.unsupportedMedia }
        return url
    }

    static func decodeReversedBase64Token(_ raw: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= 256 else {
            throw malformed("signed player token")
        }
        var normalized = trimmed
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = normalized.count % 4
        if remainder == 1 {
            throw malformed("signed player token")
        }
        if remainder > 0 {
            normalized.append(String(repeating: "=", count: 4 - remainder))
        }
        guard let data = Data(base64Encoded: normalized),
              let decoded = String(data: data, encoding: .utf8) else {
            throw malformed("signed player token")
        }
        let reversed = String(decoded.reversed())
        guard !reversed.isEmpty,
              reversed.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw malformed("signed player token")
        }
        return reversed
    }

    static func resolveSignedPlaylistURL(baseURLString: String, filePath: String) throws -> (url: URL, expiresAt: Date?) {
        let trimmedBase = baseURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedBase.isEmpty,
              let parsedBase = URL(string: trimmedBase),
              isHTTPSURL(parsedBase),
              let baseHost = parsedBase.host?.lowercased(),
              allowedMediaHosts.contains(baseHost),
              parsedBase.fragment == nil,
              !parsedBase.path.contains("\\"),
              var combinedComponents = URLComponents(url: parsedBase, resolvingAgainstBaseURL: false) else {
            throw malformed("signed base URL")
        }
        let safeFile = try validatedSignedMediaPath(filePath)
        var basePath = combinedComponents.path
        if !basePath.hasSuffix("/") {
            basePath += "/"
        }
        combinedComponents.path = basePath + safeFile
        guard let finalURL = combinedComponents.url,
              isHTTPSURL(finalURL),
              finalURL.host?.lowercased() == baseHost,
              finalURL.fragment == nil,
              !finalURL.path.contains("\\"),
              !finalURL.path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }),
              finalURL.pathExtension.lowercased() == "m3u8" else {
            throw malformed("signed playlist URL")
        }
        let expiresAt: Date? = {
            let comps = finalURL.pathComponents
            guard let sIdx = comps.firstIndex(of: "s"), comps.indices.contains(sIdx + 2),
                  let rawEpoch = TimeInterval(comps[sIdx + 2]), rawEpoch > 1_600_000_000 else {
                return nil
            }
            let rawDate = Date(timeIntervalSince1970: rawEpoch)
            let safeDate = rawDate.addingTimeInterval(-60)
            return safeDate > Date() ? safeDate : rawDate
        }()
        return (finalURL, expiresAt)
    }

    private static func validatedSignedContentID(_ rawID: String) throws -> String {
        let trimmed = rawID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= 128,
              !trimmed.contains("/"), !trimmed.contains("\\"),
              !trimmed.contains("?"), !trimmed.contains("#"),
              trimmed.rangeOfCharacter(from: .whitespacesAndNewlines) == nil else {
            throw malformed("signed content identity")
        }
        return trimmed
    }

    private static func validatedSignedMediaPath(_ rawPath: String) throws -> String {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        let components = trimmed.split(separator: "/", omittingEmptySubsequences: false)
        guard !trimmed.isEmpty, trimmed.utf8.count <= 256,
              !trimmed.hasPrefix("/"),
              !trimmed.contains("\\"), !trimmed.contains("?"), !trimmed.contains("#"),
              !components.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }),
              trimmed.lowercased().hasSuffix(".m3u8") else {
            throw malformed("signed media file path")
        }
        return trimmed
    }

    private static func extractSignedAPIURL(in html: String, pageURL: URL) throws -> URL {
        for script in try scripts(in: html) {
            if let attr = script.attributes["data-api"] {
                let trimmedAttr = attr.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmedAttr.isEmpty,
                      let resolved = URL(string: trimmedAttr, relativeTo: pageURL)?.absoluteURL,
                      isSiteURL(resolved) else {
                    throw malformed("signed player api")
                }
                return resolved
            }
            let pattern = #"setAttribute\(\s*(['"])data-api\1\s*,\s*("# + literalPattern + #")\s*\)"#
            if let match = try matches(pattern, in: script.body).first {
                let rawAPI = try decodeLiteral(capture(match, 2, in: script.body))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard !rawAPI.isEmpty,
                      let resolved = URL(string: rawAPI, relativeTo: pageURL)?.absoluteURL,
                      isSiteURL(resolved) else {
                    throw malformed("signed player api")
                }
                return resolved
            }
        }
        guard let fallback = URL(string: defaultSignedPlayAPIPath, relativeTo: pageURL)?.absoluteURL,
              isSiteURL(fallback) else {
            throw malformed("signed player api")
        }
        return fallback
    }

    private static func isHTTPSURL(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "https" && url.host?.isEmpty == false
            && url.user == nil && url.password == nil && (url.port == nil || url.port == 443)
    }

    private static func parseChapters(in html: String, media: [Asmr18FansParsedMedia],
                                      playerKeys: [String: String], chapterPlayers: [String: String]) throws -> [ExternalAudioChapter] {
        let groups = try elements("div", in: html) { attributes in
            guard let id = attributes["id"] else { return false }
            let suffix = id.dropFirst("chapter".count)
            return (id.hasPrefix("chapter") && suffix.allSatisfy(\.isNumber)) || chapterPlayers[id] != nil
        }
        var grouped: [String: [ExternalAudioChapter]] = [:]
        var seenGroups = Set<String>()
        for group in groups {
            guard let id = group.attributes["id"], seenGroups.insert(id).inserted else {
                throw malformed("chapter container identity")
            }
            let anchors = try elements("a", in: group.body).filter { $0.attributes["data-value"] != nil }
            if anchors.isEmpty { continue }
            let key = chapterPlayers[id].flatMap { playerKeys[$0] }
                ?? (media.count == 1 ? media.first?.rawTrackKey : nil)
            guard let key, let target = media.first(where: { $0.rawTrackKey == key }) else {
                throw malformed("chapter media binding")
            }
            for anchor in anchors {
                let title = try plainText(replacing(#"<span\b[^>]*>.*?</span\s*>"#, in: anchor.body, with: ""))
                guard !title.isEmpty, let rawTime = anchor.attributes["data-value"] else {
                    throw malformed("chapter title or start time")
                }
                let time = try seconds(rawTime, field: "chapter start time")
                guard target.duration.map({ time <= $0 }) ?? true else { throw malformed("chapter duration range") }
                grouped[key, default: []].append(ExternalAudioChapter(title: title, startTime: time, rawTrackKey: key))
            }
        }
        return try media.flatMap { item -> [ExternalAudioChapter] in
            var result: [ExternalAudioChapter] = []
            for chapter in (grouped[item.rawTrackKey] ?? []).sorted(by: { $0.startTime < $1.startTime }) {
                if let previous = result.last, previous.startTime == chapter.startTime {
                    guard previous.title == chapter.title else { throw malformed("conflicting chapter time") }
                    continue
                }
                result.append(chapter)
            }
            return result
        }
    }

    private static func seconds(_ raw: String, field: String) throws -> Double {
        guard let value = Double(raw), value.isFinite, (0...APINumericBounds.maximumSeconds).contains(value) else {
            throw malformed(field)
        }
        return value
    }

    private struct ScriptDeclarations {
        var media: [String] = []
        var chapters: [String] = []
    }

    private static func declarations(in script: String, playerID: String) throws -> ScriptDeclarations {
        let bindingPattern = #"\b(?:const|let|var)\s+("# + identifierPattern
            + #")\s*=\s*document\.(querySelector|getElementById)\(\s*("# + literalPattern + #")\s*\)"#
        var bindings: [String: String] = [:]
        for match in try matches(bindingPattern, in: script) {
            let variable = try capture(match, 1, in: script)
            let method = try capture(match, 2, in: script)
            let selector = try decodeLiteral(capture(match, 3, in: script))
            let id = method == "querySelector" && selector.hasPrefix("#") ? String(selector.dropFirst()) : selector
            if let previous = bindings[variable], previous != id { throw malformed("script player binding") }
            bindings[variable] = id
        }
        let variables = bindings.filter { $0.value == playerID }.map(\.key)
        var result = ScriptDeclarations()
        for variable in variables {
            let name = NSRegularExpression.escapedPattern(for: variable)
            for match in try matches(#"\b"# + name + #"\.src\s*=\s*("# + literalPattern + ")", in: script) {
                result.media.append(try decodeLiteral(capture(match, 1, in: script)))
            }
            let attachmentPattern = #"\b("# + identifierPattern + #")\.attachMedia\(\s*"# + name + #"\s*\)"#
            for attachment in try matches(attachmentPattern, in: script) {
                let hls = NSRegularExpression.escapedPattern(for: try capture(attachment, 1, in: script))
                let loadPattern = #"\b"# + hls + #"\.loadSource\(\s*("# + literalPattern + #")\s*\)"#
                for load in try matches(loadPattern, in: script) {
                    result.media.append(try decodeLiteral(capture(load, 1, in: script)))
                }
            }
            let seeks = try matches(#"\b("# + identifierPattern + #")\.currentTime\s*="#, in: script)
            let seekTargets = try Set(seeks.map { try capture($0, 1, in: script) })
            guard seekTargets.contains(variable) else { continue }
            guard bindings.count == 1, seekTargets == [variable] else { throw malformed("ambiguous script chapter target") }
            let selectors = try matches(#"\bdocument\.querySelectorAll\(\s*("# + literalPattern + #")\s*\)"#, in: script)
            for match in selectors {
                let selector = try decodeLiteral(capture(match, 1, in: script))
                guard let target = try matches(#"^#([A-Za-z][A-Za-z0-9_-]*)\s+a$"#, in: selector).first else { continue }
                result.chapters.append(try capture(target, 1, in: selector))
            }
        }
        return result
    }

    static func unpackScript(_ script: String) throws -> String {
        guard script.utf8.count <= maximumScriptBytes else { throw malformed("script size") }
        let trimmed = script.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("eval(function(p,a,c,k,e,d)") else { return script }
        let pattern = #"\}\s*\(\s*("# + literalPattern + #")\s*,\s*([0-9]{1,2})\s*,\s*([0-9]{1,4})\s*,\s*("#
            + literalPattern + #")\.split\(\s*['"]\|['"]\s*\)\s*,\s*0\s*,\s*\{\}\s*\)\s*\)\s*;?\s*$"#
        guard let match = try matches(pattern, in: trimmed).first,
              let radix = Int(try capture(match, 2, in: trimmed)), (2...62).contains(radix),
              let count = Int(try capture(match, 3, in: trimmed)), (1...4096).contains(count) else {
            throw malformed("packed script parameters")
        }
        let payload = try decodeLiteral(capture(match, 1, in: trimmed))
        let dictionary = try decodeLiteral(capture(match, 4, in: trimmed)).components(separatedBy: "|")
        guard dictionary.count == count else { throw malformed("packed script dictionary") }
        var output = ""
        var cursor = payload.startIndex
        for token in try matches(#"\b[0-9A-Za-z]+\b"#, in: payload) {
            guard let range = Range(token.range, in: payload) else { throw malformed("packed token range") }
            output += payload[cursor..<range.lowerBound]
            let raw = String(payload[range])
            if let index = dictionaryIndex(raw, radix: radix, count: count), !dictionary[index].isEmpty {
                output += dictionary[index]
            } else { output += raw }
            guard output.utf8.count <= maximumUnpackedBytes else { throw malformed("unpacked script size") }
            cursor = range.upperBound
        }
        output += payload[cursor...]
        guard output.utf8.count <= maximumUnpackedBytes else { throw malformed("unpacked script size") }
        return output
    }

    private static func dictionaryIndex(_ token: String, radix: Int, count: Int) -> Int? {
        guard token.count == 1 || token.first != "0" else { return nil }
        var number = 0
        for byte in token.utf8 {
            let digit: Int
            switch byte {
            case 48...57: digit = Int(byte - 48)
            case 97...122: digit = Int(byte - 97) + 10
            case 65...90: digit = Int(byte - 65) + 36
            default: return nil
            }
            guard digit < radix, number <= count else { return nil }
            number = number * radix + digit
        }
        return number < count ? number : nil
    }

    private static func decodeLiteral(_ literal: String) throws -> String {
        guard let quote = literal.first, quote == "'" || quote == "\"", literal.last == quote else {
            throw malformed("JavaScript string literal")
        }
        let scalars = Array(literal.dropFirst().dropLast().unicodeScalars)
        var output = String.UnicodeScalarView()
        var index = 0
        while index < scalars.count {
            let scalar = scalars[index]
            index += 1
            guard scalar == "\\" else { output.append(scalar); continue }
            guard index < scalars.count else { throw malformed("JavaScript escape") }
            let escaped = scalars[index]
            index += 1
            let simple: [UnicodeScalar: UnicodeScalar] = ["\\": "\\", "'": "'", "\"": "\"", "/": "/",
                "n": "\n", "r": "\r", "t": "\t", "b": "\u{08}", "f": "\u{0C}", "v": "\u{0B}"]
            if let value = simple[escaped] { output.append(value); continue }
            let length = escaped == "x" ? 2 : escaped == "u" ? 4 : 0
            guard length > 0, index + length <= scalars.count,
                  let code = UInt32(String(String.UnicodeScalarView(scalars[index..<(index + length)])), radix: 16) else {
                throw malformed("JavaScript escape")
            }
            index += length
            if (0xD800...0xDBFF).contains(code) {
                guard index + 6 <= scalars.count, scalars[index] == "\\", scalars[index + 1] == "u",
                      let low = UInt32(String(String.UnicodeScalarView(scalars[(index + 2)..<(index + 6)])), radix: 16),
                      (0xDC00...0xDFFF).contains(low),
                      let value = UnicodeScalar(0x10000 + (code - 0xD800) * 0x400 + low - 0xDC00) else {
                    throw malformed("JavaScript surrogate")
                }
                output.append(value)
                index += 6
            } else {
                guard let value = UnicodeScalar(code) else { throw malformed("JavaScript scalar") }
                output.append(value)
            }
        }
        return String(output)
    }

    private struct Element {
        let attributes: [String: String]
        let body: String
        let range: Range<String.Index>
    }

    /// 原始脚本块先按 HTML 的结束标签截断，结构扫描不把脚本字符串当作页面标签。
    private static func scripts(in html: String) throws -> [Element] {
        var result: [Element] = []
        var cursor = html.startIndex
        for match in try matches(#"<script\b[^>]{0,4096}>"#, in: html) {
            guard let range = Range(match.range, in: html), range.lowerBound >= cursor else { continue }
            guard let close = html.range(of: "</script", options: .caseInsensitive, range: range.upperBound..<html.endIndex),
                  let end = html[close.lowerBound...].firstIndex(of: ">") else { throw malformed("script closing tag") }
            let upper = html.index(after: end)
            result.append(Element(attributes: try attributes(String(html[range])),
                                  body: String(html[range.upperBound..<close.lowerBound]),
                                  range: range.lowerBound..<upper))
            guard result.count <= 128 else { throw malformed("script count") }
            cursor = upper
        }
        return result
    }

    private static func elements(_ name: String, in html: String,
                                 matching predicate: ([String: String]) -> Bool = { _ in true }) throws -> [Element] {
        let skipped = try scripts(in: html).map(\.range)
        let pattern = "</?" + name + #"\b(?:[^"'<>]|"[^"]*"|'[^']*')*>"#
        var result: [Element] = []
        var opening: Range<String.Index>?
        var values: [String: String] = [:]
        var depth = 0
        for match in try matches(pattern, in: html) {
            guard let range = Range(match.range, in: html) else { throw malformed("HTML element range") }
            if skipped.contains(where: { $0.contains(range.lowerBound) }) { continue }
            let raw = String(html[range])
            if raw.hasPrefix("</") {
                guard depth > 0 else { continue }
                depth -= 1
                if depth == 0, let start = opening {
                    result.append(Element(attributes: values, body: String(html[start.upperBound..<range.lowerBound]),
                                          range: start.lowerBound..<range.upperBound))
                    opening = nil
                }
            } else if depth > 0 { depth += 1 }
            else {
                let parsed = try attributes(raw)
                guard predicate(parsed) else { continue }
                opening = range
                values = parsed
                depth = 1
            }
        }
        guard depth == 0 else { throw malformed("unclosed " + name) }
        return result
    }

    private static func tags(_ name: String, in html: String) throws -> [[String: String]] {
        let skipped = try scripts(in: html).map(\.range)
        return try matches("<" + name + #"\b(?:[^"'<>]|"[^"]*"|'[^']*')*>"#, in: html).compactMap { match in
            guard let range = Range(match.range, in: html) else { throw malformed("HTML tag range") }
            guard !skipped.contains(where: { $0.contains(range.lowerBound) }) else { return nil }
            return try attributes(String(html[range]))
        }
    }

    private static func attributes(_ tag: String) throws -> [String: String] {
        let pattern = #"([A-Za-z_:][A-Za-z0-9_.:-]*)\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'=<>`]+))"#
        var result: [String: String] = [:]
        for match in try matches(pattern, in: tag) {
            let key = try capture(match, 1, in: tag).lowercased()
            guard let range = (2...4).compactMap({ Range(match.range(at: $0), in: tag) }).first else {
                throw malformed("HTML attribute")
            }
            guard result[key] == nil else { throw malformed("duplicate HTML attribute") }
            result[key] = try decodedEntities(String(tag[range]))
        }
        return result
    }

    private static func hasClass(_ name: String, attributes: [String: String]) -> Bool {
        attributes["class"]?.split(whereSeparator: \.isWhitespace).contains(Substring(name)) == true
    }

    private static func decodedEntities(_ text: String) throws -> String {
        let named = ["amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": " ",
                     "hellip": "…", "ndash": "–", "mdash": "—", "lsquo": "‘", "rsquo": "’",
                     "ldquo": "“", "rdquo": "”", "hearts": "♥", "copy": "©", "reg": "®"]
        var output = text
        for match in try matches(#"&(#x[0-9a-f]+|#[0-9]+|[a-z]+);"#, in: text).reversed() {
            let key = try capture(match, 1, in: text)
            let value: String?
            if key.lowercased().hasPrefix("#x") {
                value = UInt32(key.dropFirst(2), radix: 16).flatMap(UnicodeScalar.init).map(String.init)
            } else if key.hasPrefix("#") {
                value = UInt32(key.dropFirst()).flatMap(UnicodeScalar.init).map(String.init)
            } else { value = named[key] }
            if let value, let range = Range(match.range, in: output) { output.replaceSubrange(range, with: value) }
        }
        return output
    }

    private static func capture(_ match: NSTextCheckingResult, _ index: Int, in text: String) throws -> String {
        guard let range = Range(match.range(at: index), in: text) else { throw malformed("capture range") }
        return String(text[range])
    }

    private static func matches(_ pattern: String, in text: String) throws -> [NSTextCheckingResult] {
        try NSRegularExpression(pattern: pattern, options: [.dotMatchesLineSeparators])
            .matches(in: text, range: NSRange(text.startIndex..., in: text))
    }

    private static func replacing(_ pattern: String, in text: String, with replacement: String) throws -> String {
        try NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators])
            .stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: replacement)
    }

    private static func malformed(_ field: String) -> ExternalSourceError {
        .malformedResponse(endpoint: "ASMR18Fans HTML", field: field)
    }
}
