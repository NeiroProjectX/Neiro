import Foundation
import AVFoundation
import UIKit

/// 本地导入作品的文件夹树扫描、封面筛选、时长探测与 DLsite 资料拉取器。
enum LocalWorkMetadataResolver {
    struct DirectoryScanSummary: Equatable, Sendable {
        let tree: [LocalTrackNodeRecord]
        let audioTrackCount: Int
        let subtitleCount: Int
        let skippedUnsupportedAudioCount: Int
        let totalBytes: Int64
        let totalDurationSeconds: Int
        let bestLocalCoverRelativePath: String?
        /// 剥离冗余外壳目录时保留的原始目录名，供编号嗅探回溯。
        let peeledFolderNames: [String]
        let fallbackTitle: String
    }

    // MARK: - RJ 编号识别

    private static let rjCodeRegex: NSRegularExpression? = {
        try? NSRegularExpression(pattern: #"(?i)(?<![0-9a-zA-Z])(RJ|VJ|BJ)(\d{6,8})(?![0-9a-zA-Z])"#)
    }()

    /// 从文本或链接（DLsite URL、压缩包名、手输番号）提取规范化编号，例如 `RJ01254820`。
    static func extractRJCode(from raw: String?) -> String? {
        guard let raw, !raw.isEmpty else { return nil }
        if let matched = RJClipboardMatcher.match(raw) {
            return matched.rjCode.uppercased()
        }
        guard let regex = rjCodeRegex else { return nil }
        let ns = raw as NSString
        let range = NSRange(location: 0, length: ns.length)
        guard let match = regex.firstMatch(in: raw, options: [], range: range),
              match.numberOfRanges >= 3 else {
            return nil
        }
        let prefix = ns.substring(with: match.range(at: 1)).uppercased()
        let digits = ns.substring(with: match.range(at: 2))
        guard Int(digits) != nil else { return nil }
        return "\(prefix)\(digits)"
    }

    /// 依次嗅探文件名、已剥离外壳目录名、子路径与小文本文件以识别 RJ 编号。
    static func sniffRJCode(archiveOrFolderName: String,
                            filesDirectoryURL: URL,
                            additionalHints: [String] = []) -> String? {
        if let code = extractRJCode(from: archiveOrFolderName) {
            return code
        }
        for hint in additionalHints {
            if let code = extractRJCode(from: hint) {
                return code
            }
        }
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: filesDirectoryURL,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }
        var textCandidates: [URL] = []
        for case let itemURL as URL in enumerator {
            let values = try? itemURL.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey])
            if values?.isSymbolicLink == true {
                if values?.isDirectory == true { enumerator.skipDescendants() }
                continue
            }
            let name = itemURL.lastPathComponent
            if LocalAudioSource.isIgnoredJunkComponent(name) { continue }
            if let code = extractRJCode(from: name) {
                return code
            }
            if values?.isDirectory != true,
               (values?.fileSize ?? Int.max) <= 32 * 1024,
               ["txt", "url", "nfo", "md"].contains(LocalAudioSource.normalizedExtension(for: itemURL)) {
                textCandidates.append(itemURL)
            }
        }
        let sortedTexts = textCandidates.sorted { lhs, rhs in
            let lName = lhs.lastPathComponent.lowercased()
            let rName = rhs.lastPathComponent.lowercased()
            let lPri = (lName.contains("readme") || lName.contains("info") || LocalAudioSource.normalizedExtension(for: lhs) == "url") ? 0 : 1
            let rPri = (rName.contains("readme") || rName.contains("info") || LocalAudioSource.normalizedExtension(for: rhs) == "url") ? 0 : 1
            if lPri != rPri { return lPri < rPri }
            return lhs.path.localizedStandardCompare(rhs.path) == .orderedAscending
        }
        for txtURL in sortedTexts.prefix(8) {
            if let data = try? Data(contentsOf: txtURL, options: .mappedIfSafe),
               let content = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .shiftJIS),
               let code = extractRJCode(from: String(content.prefix(4096))) {
                return code
            }
        }
        return nil
    }

    // MARK: - DLsite 远端资料拉取

    /// 仅根据 RJ 编号拉取 DLsite 商品基础指标、富文本标签声优与封面；尊重纯离线模式门禁。
    static func fetchDLsiteMetadata(for rjInput: String,
                                    forceRefresh: Bool = false) async throws -> LocalDLsiteMetadata? {
        guard !APIClient.isPureOfflineMode else { return nil }
        guard let rj = extractRJCode(from: rjInput),
              let normalized = ExternalRJPattern.normalizedCatalogCode(rj) else {
            return nil
        }
        let client = ExternalDLsiteMetadataClient.shared
        if forceRefresh {
            await client.invalidateCache(forKeys: [normalized])
        }

        async let productsTask = try? await client.products(for: [normalized])
        async let richTask = try? await client.richProduct(for: normalized)

        let (productsMap, richProduct) = await (productsTask, richTask)
        let ajaxProduct = productsMap?[normalized]
        guard ajaxProduct != nil || richProduct != nil else {
            return nil
        }

        let coverURL = richProduct?.normalizedCoverURL ?? ExternalDLsiteArtwork.coverURL(catalogRJ: normalized)
        var downloadedCover: Data? = nil
        if let coverURL, !ExternalDLsiteArtwork.isPlaceholderImageURL(coverURL) {
            downloadedCover = await downloadCoverData(from: coverURL)
        }
        let validRemoteCoverURLString: String? = (downloadedCover != nil) ? coverURL?.absoluteString : nil

        let resolvedTitle = richProduct?.normalizedTitle
            ?? ajaxProduct?.name?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedPrice = ajaxProduct?.price ?? richProduct?.price
        let resolvedOfficialPrice = ajaxProduct?.officialPrice ?? richProduct?.officialPrice
        let resolvedOnSale = ajaxProduct?.isSale ?? richProduct?.isSale
        let resolvedDiscount = ajaxProduct?.discountRate ?? richProduct?.discountRate
        let resolvedRelease = richProduct?.registDate ?? ajaxProduct?.registDate
        let resolvedRating = ajaxProduct?.rateAverage2dp ?? ajaxProduct?.rateAverage
            ?? richProduct?.rateAverage2dp ?? richProduct?.rateAverage
        let resolvedRateCount = ajaxProduct?.rateCount ?? richProduct?.rateCount
        let resolvedReviewCount = ajaxProduct?.reviewCount ?? richProduct?.reviewCount
        let resolvedDLCount = ajaxProduct?.dlCount ?? richProduct?.dlCount

        return LocalDLsiteMetadata(
            rjCode: normalized,
            title: resolvedTitle,
            circleName: richProduct?.normalizedCircleName,
            voiceActors: richProduct?.voiceActorNames ?? [],
            tagNames: richProduct?.genreNames ?? [],
            ageRating: richProduct?.normalizedAgeRating,
            releaseDate: resolvedRelease,
            price: resolvedPrice,
            officialPrice: resolvedOfficialPrice,
            isOnSale: resolvedOnSale,
            discountRate: resolvedDiscount,
            rating: resolvedRating,
            rateCount: resolvedRateCount,
            reviewCount: resolvedReviewCount,
            dlCount: resolvedDLCount,
            remoteCoverURLString: validRemoteCoverURLString,
            downloadedCoverData: downloadedCover
        )
    }

    private static let coverImageSession: URLSession = ExternalSourceRequestFactory.makeSession()

    private static func downloadCoverData(from url: URL) async -> Data? {
        guard !APIClient.isPureOfflineMode,
              !ExternalDLsiteArtwork.isPlaceholderImageURL(url) else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 12)
        request.setValue("https://www.dlsite.com/", forHTTPHeaderField: "Referer")
        request.setValue(APIClient.browserUserAgent, forHTTPHeaderField: "User-Agent")
        guard let (data, response) = try? await AppNetworkSessions.shared.current(coverImageSession).data(for: request),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode),
              http.url.map({ !ExternalDLsiteArtwork.isPlaceholderImageURL($0) }) ?? true,
              UIImage(data: data) != nil else {
            return nil
        }
        return data
    }

    // MARK: - 目录扫描与壳目录剥离

    /// 扫描已落盘的本地 `Files/` 目录，计算时长、大小、封面候选，并剥离多层冗余壳目录（全程在后台线程执行文件系统枚举）。
    static func scanDirectory(workDirectoryURL: URL,
                              filesDirectoryURL: URL,
                              fallbackTitle: String) async -> DirectoryScanSummary {
        let collected = await Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            let peeledNames = peelRedundantWrapperFoldersIfNeeded(in: filesDirectoryURL, fm: fm)

            var audioEntries: [(relativePath: String, url: URL)] = []
            var imageCandidates: [(relativePath: String, score: Int, byteCount: Int64)] = []
            var totalBytes: Int64 = 0
            var audioCount = 0
            var subtitleCount = 0
            var unsupportedAudioCount = 0

            func walk(directoryURL: URL, relativePrefix: String) -> [LocalTrackNodeRecord] {
                guard let items = try? fm.contentsOfDirectory(
                    at: directoryURL,
                    includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey],
                    options: [.skipsHiddenFiles]
                ) else {
                    return []
                }
                let sorted = items.sorted {
                    $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
                }
                var records: [LocalTrackNodeRecord] = []
                for itemURL in sorted {
                    let name = itemURL.lastPathComponent
                    if LocalAudioSource.isIgnoredJunkComponent(name) { continue }
                    let rel = relativePrefix.isEmpty ? name : "\(relativePrefix)/\(name)"
                    let values = try? itemURL.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey])
                    if values?.isSymbolicLink == true { continue }
                    if values?.isDirectory == true {
                        let children = walk(directoryURL: itemURL, relativePrefix: rel)
                        guard !children.isEmpty else { continue }
                        records.append(LocalTrackNodeRecord(
                            kind: .folder,
                            title: name,
                            relativePath: rel,
                            byteCount: 0,
                            duration: nil,
                            formatHint: nil,
                            children: children
                        ))
                        continue
                    }

                    let byteCount = Int64(values?.fileSize ?? 0)
                    let ext = LocalAudioSource.normalizedExtension(for: itemURL)
                    if LocalAudioSource.isPlayableAudioExtension(ext) {
                        totalBytes += byteCount
                        audioCount += 1
                        audioEntries.append((rel, itemURL))
                        records.append(LocalTrackNodeRecord(
                            kind: .audio,
                            title: name,
                            relativePath: rel,
                            byteCount: byteCount,
                            duration: nil,
                            formatHint: ext,
                            children: nil
                        ))
                    } else if LocalAudioSource.isUnsupportedAudioExtension(ext) {
                        totalBytes += byteCount
                        unsupportedAudioCount += 1
                        records.append(LocalTrackNodeRecord(
                            kind: .unsupportedAudio,
                            title: name,
                            relativePath: rel,
                            byteCount: byteCount,
                            duration: nil,
                            formatHint: ext,
                            children: nil
                        ))
                    } else if LocalAudioSource.isSubtitleExtension(ext) {
                        totalBytes += byteCount
                        subtitleCount += 1
                        records.append(LocalTrackNodeRecord(
                            kind: .subtitle,
                            title: name,
                            relativePath: rel,
                            byteCount: byteCount,
                            duration: nil,
                            formatHint: ext,
                            children: nil
                        ))
                    } else if LocalAudioSource.isImageExtension(ext) {
                        totalBytes += byteCount
                        let score = coverHeuristicScore(relativePath: rel, fileName: name, byteCount: byteCount)
                        imageCandidates.append((rel, score, byteCount))
                        records.append(LocalTrackNodeRecord(
                            kind: .image,
                            title: name,
                            relativePath: rel,
                            byteCount: byteCount,
                            duration: nil,
                            formatHint: ext,
                            children: nil
                        ))
                    } else {
                        totalBytes += byteCount
                        records.append(LocalTrackNodeRecord(
                            kind: .other,
                            title: name,
                            relativePath: rel,
                            byteCount: byteCount,
                            duration: nil,
                            formatHint: ext.isEmpty ? nil : ext,
                            children: nil
                        ))
                    }
                }
                return records
            }

            let rawTree = walk(directoryURL: filesDirectoryURL, relativePrefix: "")
            return (rawTree, audioEntries, imageCandidates, totalBytes, audioCount, subtitleCount, unsupportedAudioCount, peeledNames)
        }.value

        let durationsByRelativePath = await probeAudioDurations(entries: collected.1)
        let embeddedArtwork = collected.2.isEmpty
            ? await extractFirstEmbeddedArtwork(from: collected.1.map(\.url))
            : nil
        let summary = await Task.detached(priority: .userInitiated) { () -> DirectoryScanSummary in
            let enrichedTree = applyingDurations(durationsByRelativePath, in: collected.0)
            let totalDuration = Int(enrichedTree.reduce(0.0) { $0 + $1.totalDurationSeconds() }.rounded())

            let bestImage = collected.2.sorted {
                if $0.score != $1.score { return $0.score > $1.score }
                return $0.byteCount > $1.byteCount
            }.first

            var coverRel: String? = bestImage.map { "Files/\($0.relativePath)" }
            if coverRel == nil, let embedded = embeddedArtwork {
                let embeddedURL = workDirectoryURL.appendingPathComponent("embedded_cover.jpg", isDirectory: false)
                if (try? embedded.write(to: embeddedURL, options: .atomic)) != nil {
                    coverRel = "embedded_cover.jpg"
                }
            }

            return DirectoryScanSummary(
                tree: enrichedTree,
                audioTrackCount: collected.4,
                subtitleCount: collected.5,
                skippedUnsupportedAudioCount: collected.6,
                totalBytes: collected.3,
                totalDurationSeconds: totalDuration,
                bestLocalCoverRelativePath: coverRel,
                peeledFolderNames: collected.7,
                fallbackTitle: cleanDisplayTitle(from: fallbackTitle)
            )
        }.value
        return summary
    }

    /// 剥离根部连续单子目录外壳（最多 8 层）及子目录内的同名套娃空壳，返回剥离出的目录名供编号嗅探。
    private static func peelRedundantWrapperFoldersIfNeeded(in rootURL: URL, fm: FileManager) -> [String] {
        var peeledNames: [String] = []
        for _ in 0..<8 {
            guard let contents = try? fm.contentsOfDirectory(
                at: rootURL,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            ) else { break }
            let filtered = contents.filter { !LocalAudioSource.isIgnoredJunkComponent($0.lastPathComponent) }
            guard filtered.count == 1,
                  let single = filtered.first,
                  (try? single.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true,
                  let innerItems = try? fm.contentsOfDirectory(at: single, includingPropertiesForKeys: nil) else {
                break
            }
            let meaningfulInner = innerItems.filter { !LocalAudioSource.isIgnoredJunkComponent($0.lastPathComponent) }
            guard !meaningfulInner.isEmpty else { break }
            if !liftDirectoryContentsSafely(from: single, into: rootURL, fm: fm) {
                break
            }
            peeledNames.append(single.lastPathComponent)
        }
        collapseSameNameSubdirectories(in: rootURL, depth: 0, fm: fm, peeledNames: &peeledNames)
        return peeledNames
    }

    /// 仅折叠子分支内部的「同名套娃」目录（如 `01_通常版/01_通常版/WAV` -> `01_通常版/WAV`），
    /// 不删除名称不同的语义分支（如 `WAV/SEあり/Disc1` 保留 `SEあり`）。
    private static func collapseSameNameSubdirectories(in directoryURL: URL,
                                                       depth: Int,
                                                       fm: FileManager,
                                                       peeledNames: inout [String]) {
        guard depth < 6 else { return }
        guard let children = try? fm.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return }

        for child in children {
            guard !LocalAudioSource.isIgnoredJunkComponent(child.lastPathComponent),
                  (try? child.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else {
                continue
            }
            for _ in 0..<4 {
                guard let subItems = try? fm.contentsOfDirectory(
                    at: child,
                    includingPropertiesForKeys: [.isDirectoryKey],
                    options: [.skipsHiddenFiles]
                ) else { break }
                let meaningful = subItems.filter { !LocalAudioSource.isIgnoredJunkComponent($0.lastPathComponent) }
                guard meaningful.count == 1,
                      let onlySub = meaningful.first,
                      (try? onlySub.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else {
                    break
                }
                let sameName = onlySub.lastPathComponent.caseInsensitiveCompare(child.lastPathComponent) == .orderedSame
                guard sameName else { break }
                if !liftDirectoryContentsSafely(from: onlySub, into: child, fm: fm) {
                    break
                }
                peeledNames.append(onlySub.lastPathComponent)
            }
            collapseSameNameSubdirectories(in: child, depth: depth + 1, fm: fm, peeledNames: &peeledNames)
        }
    }

    /// 原子性将 `sourceDir` 内部项提升至 `parentDir`；若中途出现重名冲突或 I/O 失败，完整回滚至原目录以避免音轨滞留隐藏目录。
    private static func liftDirectoryContentsSafely(from sourceDir: URL, into parentDir: URL, fm: FileManager) -> Bool {
        let originalName = sourceDir.lastPathComponent
        let staging = parentDir.appendingPathComponent(".lift-\(UUID().uuidString)", isDirectory: true)
        do {
            try fm.moveItem(at: sourceDir, to: staging)
        } catch {
            return false
        }

        let stagedItems = (try? fm.contentsOfDirectory(at: staging, includingPropertiesForKeys: nil)) ?? []
        var movedPairs: [(from: URL, to: URL)] = []
        do {
            for item in stagedItems {
                let name = item.lastPathComponent
                if LocalAudioSource.isIgnoredJunkComponent(name) {
                    try? fm.removeItem(at: item)
                    continue
                }
                let target = parentDir.appendingPathComponent(name, isDirectory: false)
                if fm.fileExists(atPath: target.path) {
                    throw CocoaError(.fileWriteFileExists)
                }
                try fm.moveItem(at: item, to: target)
                movedPairs.append((from: item, to: target))
            }
            let remaining = (try? fm.contentsOfDirectory(at: staging, includingPropertiesForKeys: nil)) ?? []
            if remaining.isEmpty {
                try? fm.removeItem(at: staging)
                return true
            }
            throw CocoaError(.fileWriteUnknown)
        } catch {
            for pair in movedPairs.reversed() {
                try? fm.moveItem(at: pair.to, to: pair.from)
            }
            let restored = parentDir.appendingPathComponent(originalName, isDirectory: true)
            if !fm.fileExists(atPath: restored.path) {
                try? fm.moveItem(at: staging, to: restored)
            }
            return false
        }
    }

    private static func coverHeuristicScore(relativePath: String, fileName: String, byteCount: Int64) -> Int {
        let lowerName = fileName.lowercased()
        let lowerPath = relativePath.lowercased()
        let depthIsRoot = !relativePath.contains("/")
        var score = depthIsRoot ? 30 : 0
        if lowerName.contains("cover") || lowerName.contains("jacket") || lowerName.contains("main") || lowerName.contains("front") || lowerName.contains("folder") {
            score += 60
        }
        if lowerPath.contains("イラスト") || lowerPath.contains("illust") || lowerPath.contains("/cg") || lowerPath.hasPrefix("cg/") || lowerPath.contains("ジャケット") {
            score += 35
        }
        if lowerName.hasSuffix(".png") || lowerName.hasSuffix(".jpg") || lowerName.hasSuffix(".jpeg") {
            score += 10
        }
        if lowerName.contains("thumb") || lowerName.contains("icon") {
            score -= 20
        }
        if byteCount > 40 * 1024 {
            score += 10
        }
        return score
    }

    private static func cleanDisplayTitle(from raw: String) -> String {
        var trimmed = LocalAudioArchiveVolumePlanner.sanitizeAntiCensorshipArchiveName(
            raw.trimmingCharacters(in: .whitespacesAndNewlines)
        )
        let suffixes = [
            ".tar.gz", ".tar.xz", ".tar.lzma", ".tar.bz2",
            ".tgz", ".txz", ".tbz2",
            ".zip", ".rar", ".7z", ".tar", ".gz", ".xz", ".lzma", ".lzh", ".lha", ".cab", ".iso", ".cbz", ".cbr", ".cb7", ".zipx"
        ]
        let lower = trimmed.lowercased()
        for ext in suffixes {
            if lower.hasSuffix(ext) {
                trimmed = String(trimmed.dropLast(ext.count))
                break
            }
        }
        return trimmed.isEmpty ? NeiroLocalization.string("本地作品") : trimmed
    }

    private static func probeAudioDurations(entries: [(relativePath: String, url: URL)]) async -> [String: Double] {
        guard !entries.isEmpty else { return [:] }
        return await withTaskGroup(of: (String, Double?).self) { group in
            var next = 0
            let concurrency = min(4, entries.count)
            for _ in 0..<concurrency {
                let entry = entries[next]
                next += 1
                group.addTask {
                    return (entry.relativePath, await probeSingleAudioDuration(url: entry.url))
                }
            }
            var map: [String: Double] = [:]
            while let (rel, dur) = await group.next() {
                if let dur { map[rel] = dur }
                if next < entries.count {
                    let entry = entries[next]
                    next += 1
                    group.addTask {
                        return (entry.relativePath, await probeSingleAudioDuration(url: entry.url))
                    }
                }
            }
            return map
        }
    }

    private static func probeSingleAudioDuration(url: URL) async -> Double? {
        let asset = AVURLAsset(url: url)
        if let duration = try? await asset.load(.duration) {
            let seconds = duration.seconds
            if seconds.isFinite, seconds > 0 {
                return seconds
            }
        }
        // WAV / FLAC 等部分头格式在 AVURLAsset 下可能返回无效时长，回退 AVAudioFile 直接读帧长与采样率。
        if let audioFile = try? AVAudioFile(forReading: url) {
            let rate = audioFile.fileFormat.sampleRate
            if rate > 0, audioFile.length > 0 {
                let seconds = Double(audioFile.length) / rate
                if seconds.isFinite, seconds > 0 {
                    return seconds
                }
            }
        }
        return nil
    }

    private static func applyingDurations(_ map: [String: Double],
                                          in nodes: [LocalTrackNodeRecord]) -> [LocalTrackNodeRecord] {
        nodes.map { node in
            if node.isFolder {
                var copy = node
                copy.children = applyingDurations(map, in: node.children ?? [])
                return copy
            }
            guard node.kind == .audio else { return node }
            return LocalTrackNodeRecord(
                kind: node.kind,
                title: node.title,
                relativePath: node.relativePath,
                byteCount: node.byteCount,
                duration: map[node.relativePath] ?? node.duration,
                formatHint: node.formatHint,
                children: nil
            )
        }
    }

    private static func extractFirstEmbeddedArtwork(from audioURLs: [URL]) async -> Data? {
        for url in audioURLs.prefix(4) {
            let asset = AVURLAsset(url: url)
            guard let metadata = try? await asset.load(.commonMetadata) else { continue }
            for item in metadata where item.commonKey == .commonKeyArtwork {
                if let data = try? await item.load(.dataValue), UIImage(data: data) != nil {
                    return data
                }
            }
        }
        return nil
    }
}
