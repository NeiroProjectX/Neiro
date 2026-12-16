import Foundation

// MARK: - 导入单元与分卷分组模型

/// 经过分卷归并后的逻辑导入单元；单文件、散装集合或整套分卷产出一部作品，含多压缩包的目录按包拆分。
enum LocalImportWorkUnit: Equatable, Sendable {
    /// 单个常规文件（单卷压缩包、伪装后缀压缩包或单个音频文件）。
    case singleFile(url: URL, displayName: String)
    /// 多选散装媒体集合（同批选中的多轨音频及附带字幕/封面图片），聚合为同一部作品。
    case looseMediaBundle(urls: [URL], displayName: String)
    /// 本地目录（可能直接包含散装音频，或包含待解包的压缩包/分卷包）。
    case directory(url: URL, displayName: String)
    /// 字节切分型分卷（如 `.7z.001/.002`、`.zip.001/.002`、`.rar.001/.002`、`.001/.002`），按序拼接后解包。
    case byteSplitArchive(urls: [URL], displayName: String, innerExtension: String)
    /// 原生 RAR 多卷（如 `.part1.rar/.part2.rar` 或 `.rar + .r00/.r01`），同目录保留规范文件名由 UnRAR 换卷解包。
    case rarMultiVolume(entries: [StagedVolumeEntry], firstVolumeFileName: String, displayName: String)
    /// 标准 PKWARE Split ZIP（`.z01` + `.z02` + ... + `.zip`），拼接并重写中心目录偏移后解包。
    case splitZipArchive(volumeURLs: [URL], finalZipURL: URL, displayName: String)
    /// 检测到分卷命名但缺少必要卷（如漏选 `.002` 或 `.zip` 尾卷）。
    case missingVolume(displayName: String, missingVolumeName: String)

    struct StagedVolumeEntry: Equatable, Sendable {
        let sourceURL: URL
        /// 落盘到临时分卷目录时使用的规范文件名（已剥离 `.r删除ar` / `.r删00` 等防和谐占位字符）。
        let canonicalFileName: String
    }
}

// MARK: - 分卷识别与归组规划器

enum LocalAudioArchiveVolumePlanner {
    private struct ByteSplitMatch {
        let baseKey: String
        let displayBase: String
        let partNumber: Int
        let digitWidth: Int
        let innerExtension: String
    }

    private struct RarPartMatch {
        let baseKey: String
        let displayBase: String
        let partNumber: Int
        let digitWidth: Int
    }

    private struct RarOldVolumeMatch {
        let baseKey: String
        let displayBase: String
        let sequenceIndex: Int // .r00 = 0, .r01 = 1, ..., .s00 = 100
    }

    private struct SplitZipPartMatch {
        let baseKey: String
        let displayBase: String
        let partNumber: Int // .z01 = 1, .z02 = 2, ...
    }

    /// 将多选文件或目录扫描出的 URL 列表按分卷规则分组排序，独立文件保持原有相对顺序。
    static func plan(urls: [URL], isDirectoryProvider: ((URL) -> Bool)? = nil) -> [LocalImportWorkUnit] {
        guard !urls.isEmpty else { return [] }

        let checkDir: (URL) -> Bool = isDirectoryProvider ?? { url in
            (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
        }

        // 先分类收集潜在分卷，记录首次出现位置以保持稳定顺序。
        var directories: [(order: Int, url: URL)] = []
        var byteSplitGroups: [String: (firstOrder: Int, displayBase: String, innerExt: String, digitWidth: Int, parts: [(Int, URL)])] = [:]
        var rarPartGroups: [String: (firstOrder: Int, displayBase: String, digitWidth: Int, parts: [(Int, URL, String)])] = [:]
        var rarOldGroups: [String: (firstOrder: Int, displayBase: String, parts: [(Int, URL, String)])] = [:]
        var splitZipPartGroups: [String: (firstOrder: Int, displayBase: String, parts: [(Int, URL)])] = [:]
        var plainZipCandidates: [(order: Int, baseKey: String, displayBase: String, canonicalName: String, url: URL)] = []
        var plainRarCandidates: [(order: Int, baseKey: String, displayBase: String, canonicalName: String, url: URL)] = []
        var standaloneFiles: [(order: Int, displayName: String, url: URL)] = []
        var looseMediaFiles: [(order: Int, url: URL)] = []

        for (index, url) in urls.enumerated() {
            if checkDir(url) {
                directories.append((index, url))
                continue
            }
            let rawFileName = url.lastPathComponent
            let canonicalFileName = sanitizeAntiCensorshipArchiveName(rawFileName)
            if let m = matchByteSplit(canonicalFileName) {
                var group = byteSplitGroups[m.baseKey] ?? (index, m.displayBase, m.innerExtension, m.digitWidth, [])
                group.parts.append((m.partNumber, url))
                group.digitWidth = max(group.digitWidth, m.digitWidth)
                byteSplitGroups[m.baseKey] = group
                continue
            }
            if let m = matchRarPart(canonicalFileName) {
                var group = rarPartGroups[m.baseKey] ?? (index, m.displayBase, m.digitWidth, [])
                group.parts.append((m.partNumber, url, canonicalFileName))
                group.digitWidth = max(group.digitWidth, m.digitWidth)
                rarPartGroups[m.baseKey] = group
                continue
            }
            if let m = matchRarOldVolume(canonicalFileName) {
                var group = rarOldGroups[m.baseKey] ?? (index, m.displayBase, [])
                group.parts.append((m.sequenceIndex, url, canonicalFileName))
                rarOldGroups[m.baseKey] = group
                continue
            }
            if let m = matchSplitZipPart(canonicalFileName) {
                var group = splitZipPartGroups[m.baseKey] ?? (index, m.displayBase, [])
                group.parts.append((m.partNumber, url))
                splitZipPartGroups[m.baseKey] = group
                continue
            }

            let canonicalURL = URL(fileURLWithPath: canonicalFileName)
            let ext = canonicalURL.pathExtension.lowercased()
            let stem = canonicalURL.deletingPathExtension().lastPathComponent
            if ext == "zip" {
                plainZipCandidates.append((index, stem.lowercased(), stem, canonicalFileName, url))
            } else if ext == "rar" {
                plainRarCandidates.append((index, stem.lowercased(), stem, canonicalFileName, url))
            } else if LocalAudioSource.isArchiveExtension(ext) {
                standaloneFiles.append((index, canonicalFileName, url))
            } else if LocalAudioSource.isPlayableAudioExtension(ext)
                        || LocalAudioSource.isSubtitleExtension(ext)
                        || LocalAudioSource.isImageExtension(ext) {
                looseMediaFiles.append((index, url))
            } else {
                standaloneFiles.append((index, canonicalFileName, url))
            }
        }

        var orderedUnits: [(order: Int, unit: LocalImportWorkUnit)] = []

        for dir in directories {
            orderedUnits.append((dir.order, .directory(url: dir.url, displayName: dir.url.lastPathComponent)))
        }
        for file in standaloneFiles {
            orderedUnits.append((file.order, .singleFile(url: file.url, displayName: file.displayName)))
        }

        // 多选散装音频（及同批选中的字幕、封面图）聚合成同一部作品；单选音频沿用 singleFile。
        if !looseMediaFiles.isEmpty {
            let hasPlayableAudio = looseMediaFiles.contains {
                LocalAudioSource.isPlayableAudioExtension(LocalAudioSource.normalizedExtension(for: $0.url))
            }
            if hasPlayableAudio && looseMediaFiles.count >= 2 {
                let firstOrder = looseMediaFiles[0].order
                let bundleURLs = looseMediaFiles.map(\.url)
                let bundleTitle = preferredLooseBundleTitle(for: bundleURLs)
                orderedUnits.append((firstOrder, .looseMediaBundle(urls: bundleURLs, displayName: bundleTitle)))
            } else {
                for item in looseMediaFiles {
                    orderedUnits.append((item.order, .singleFile(url: item.url, displayName: item.url.lastPathComponent)))
                }
            }
        }

        // 1. 字节切分型分卷（.7z.001 / .zip.001 / .rar.001 / .001）
        for (_, group) in byteSplitGroups {
            let sorted = deduplicateSorted(group.parts)
            let width = max(3, group.digitWidth)
            let expectedMax = sorted.last?.0 ?? 1
            if let missingPart = firstMissingIndex(in: sorted.map(\.0), startingAt: 1, upTo: max(expectedMax, 2)) {
                let padded = String(format: "%0*d", width, missingPart)
                orderedUnits.append((
                    group.firstOrder,
                    .missingVolume(displayName: group.displayBase, missingVolumeName: "\(group.displayBase).\(padded)")
                ))
            } else {
                orderedUnits.append((
                    group.firstOrder,
                    .byteSplitArchive(
                        urls: sorted.map(\.1),
                        displayName: group.displayBase,
                        innerExtension: group.innerExt
                    )
                ))
            }
        }

        // 2. 现代 RAR 分卷（.part1.rar / .part2.rar）；统一规范文件名大小写以兼容大小写敏感的 iOS APFS。
        for (_, group) in rarPartGroups {
            let sorted = deduplicateSortedNamed(group.parts)
            let width = group.digitWidth
            let canonicalDisplayBase = matchRarPart(sorted[0].2)?.displayBase ?? group.displayBase
            func canonicalPartName(_ num: Int) -> String {
                let padded = width > 1 ? String(format: "%0*d", width, num) : "\(num)"
                return "\(canonicalDisplayBase).part\(padded).rar"
            }
            if sorted.count == 1, sorted[0].0 == 1 {
                let normalizedName = canonicalPartName(1)
                let entry = LocalImportWorkUnit.StagedVolumeEntry(sourceURL: sorted[0].1, canonicalFileName: normalizedName)
                orderedUnits.append((
                    group.firstOrder,
                    .rarMultiVolume(
                        entries: [entry],
                        firstVolumeFileName: normalizedName,
                        displayName: "\(canonicalDisplayBase).rar"
                    )
                ))
                continue
            }
            let expectedMax = sorted.last?.0 ?? 1
            if let missingPart = firstMissingIndex(in: sorted.map(\.0), startingAt: 1, upTo: expectedMax) {
                orderedUnits.append((
                    group.firstOrder,
                    .missingVolume(
                        displayName: "\(canonicalDisplayBase).rar",
                        missingVolumeName: canonicalPartName(missingPart)
                    )
                ))
            } else {
                let entries = sorted.map {
                    LocalImportWorkUnit.StagedVolumeEntry(sourceURL: $0.1, canonicalFileName: canonicalPartName($0.0))
                }
                orderedUnits.append((
                    group.firstOrder,
                    .rarMultiVolume(
                        entries: entries,
                        firstVolumeFileName: entries[0].canonicalFileName,
                        displayName: "\(canonicalDisplayBase).rar"
                    )
                ))
            }
        }

        // 3. 旧式 RAR 分卷（.rar + .r00 / .r01 ...）；统一规范基名与小写扩展名以兼容 APFS 大小写敏感。
        var consumedRarOrders = Set<Int>()
        for (baseKey, group) in rarOldGroups {
            let sortedSub = deduplicateSortedNamed(group.parts)
            let matchingMain = plainRarCandidates.first(where: { $0.baseKey == baseKey })
            let order = min(group.firstOrder, matchingMain?.order ?? group.firstOrder)
            if let main = matchingMain {
                consumedRarOrders.insert(main.order)
                let stem = main.displayBase
                let mainCanonicalName = "\(stem).rar"
                let expectedMax = sortedSub.last?.0 ?? 0
                if let missingSeq = firstMissingIndex(in: sortedSub.map(\.0), startingAt: 0, upTo: expectedMax) {
                    let ext = formatOldRarExtension(sequenceIndex: missingSeq)
                    orderedUnits.append((
                        order,
                        .missingVolume(
                            displayName: mainCanonicalName,
                            missingVolumeName: "\(stem).\(ext)"
                        )
                    ))
                } else {
                    let mainEntry = LocalImportWorkUnit.StagedVolumeEntry(sourceURL: main.url, canonicalFileName: mainCanonicalName)
                    let subEntries = sortedSub.map {
                        let ext = formatOldRarExtension(sequenceIndex: $0.0)
                        return LocalImportWorkUnit.StagedVolumeEntry(sourceURL: $0.1, canonicalFileName: "\(stem).\(ext)")
                    }
                    orderedUnits.append((
                        order,
                        .rarMultiVolume(
                            entries: [mainEntry] + subEntries,
                            firstVolumeFileName: mainCanonicalName,
                            displayName: mainCanonicalName
                        )
                    ))
                }
            } else {
                orderedUnits.append((
                    order,
                    .missingVolume(
                        displayName: "\(group.displayBase).rar",
                        missingVolumeName: "\(group.displayBase).rar"
                    )
                ))
            }
        }
        for rar in plainRarCandidates where !consumedRarOrders.contains(rar.order) {
            orderedUnits.append((rar.order, .singleFile(url: rar.url, displayName: rar.canonicalName)))
        }

        // 4. 标准 PKWARE Split ZIP（.z01 + .z02 + ... + .zip）
        var consumedZipOrders = Set<Int>()
        for (baseKey, group) in splitZipPartGroups {
            let sortedSub = deduplicateSorted(group.parts)
            let matchingFinal = plainZipCandidates.first(where: { $0.baseKey == baseKey })
            let order = min(group.firstOrder, matchingFinal?.order ?? group.firstOrder)
            let expectedMax = sortedSub.last?.0 ?? 1
            if let missingPart = firstMissingIndex(in: sortedSub.map(\.0), startingAt: 1, upTo: expectedMax) {
                let ext = String(format: "z%02d", missingPart)
                orderedUnits.append((
                    order,
                    .missingVolume(
                        displayName: "\(group.displayBase).zip",
                        missingVolumeName: "\(group.displayBase).\(ext)"
                    )
                ))
            } else if let finalZip = matchingFinal {
                consumedZipOrders.insert(finalZip.order)
                orderedUnits.append((
                    order,
                    .splitZipArchive(
                        volumeURLs: sortedSub.map(\.1),
                        finalZipURL: finalZip.url,
                        displayName: finalZip.canonicalName
                    )
                ))
            } else {
                orderedUnits.append((
                    order,
                    .missingVolume(
                        displayName: "\(group.displayBase).zip",
                        missingVolumeName: "\(group.displayBase).zip"
                    )
                ))
            }
        }
        for zip in plainZipCandidates where !consumedZipOrders.contains(zip.order) {
            orderedUnits.append((zip.order, .singleFile(url: zip.url, displayName: zip.canonicalName)))
        }

        return orderedUnits
            .sorted { $0.order < $1.order }
            .map(\.unit)
    }

    /// 嗅探文件头魔数，用于识别网盘改后缀或无标准扩展名的压缩包。
    static func sniffArchiveFormatExtension(at url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        let header = (try? handle.read(upToCount: 512)) ?? Data()
        guard header.count >= 4 else { return nil }
        let bytes = [UInt8](header)

        // ZIP / Split ZIP
        if bytes[0] == 0x50, bytes[1] == 0x4B {
            if (bytes[2] == 0x03 && bytes[3] == 0x04)
                || (bytes[2] == 0x05 && bytes[3] == 0x06)
                || (bytes[2] == 0x07 && bytes[3] == 0x08) {
                return "zip"
            }
        }
        // 7z: 37 7A BC AF 27 1C
        if bytes.count >= 6,
           bytes[0] == 0x37, bytes[1] == 0x7A, bytes[2] == 0xBC,
           bytes[3] == 0xAF, bytes[4] == 0x27, bytes[5] == 0x1C {
            return "7z"
        }
        // RAR4 / RAR5: 52 61 72 21 1A 07 (00 | 01 00)
        if bytes.count >= 7,
           bytes[0] == 0x52, bytes[1] == 0x61, bytes[2] == 0x72,
           bytes[3] == 0x21, bytes[4] == 0x1A, bytes[5] == 0x07,
           (bytes[6] == 0x00 || (bytes.count >= 8 && bytes[6] == 0x01 && bytes[7] == 0x00)) {
            return "rar"
        }
        // GZIP: 1F 8B
        if bytes[0] == 0x1F, bytes[1] == 0x8B {
            return "tar.gz"
        }
        // XZ: FD 37 7A 58 5A 00
        if bytes.count >= 6,
           bytes[0] == 0xFD, bytes[1] == 0x37, bytes[2] == 0x7A,
           bytes[3] == 0x58, bytes[4] == 0x5A, bytes[5] == 0x00 {
            return "tar.xz"
        }
        // CAB: MSCF
        if bytes[0] == 0x4D, bytes[1] == 0x53, bytes[2] == 0x43, bytes[3] == 0x46 {
            return "cab"
        }
        // LHA/LZH: -lh?- / -lz?- at offset 2
        if bytes.count >= 7,
           bytes[2] == 0x2D, bytes[3] == 0x6C, (bytes[4] == 0x68 || bytes[4] == 0x7A), bytes[6] == 0x2D {
            return "lzh"
        }
        // POSIX TAR: "ustar" at offset 257
        if bytes.count >= 262,
           bytes[257] == 0x75, bytes[258] == 0x73, bytes[259] == 0x74, bytes[260] == 0x61, bytes[261] == 0x72 {
            return "tar"
        }
        return nil
    }

    /// 判断文件名（含防和谐占位后缀、分卷编号与扩展归档格式）是否属于压缩包或分卷文件。
    static func isRecognizedArchiveOrVolumeName(_ fileName: String) -> Bool {
        let canonical = sanitizeAntiCensorshipArchiveName(fileName)
        if matchByteSplit(canonical) != nil
            || matchRarPart(canonical) != nil
            || matchRarOldVolume(canonical) != nil
            || matchSplitZipPart(canonical) != nil {
            return true
        }
        let ext = URL(fileURLWithPath: canonical).pathExtension.lowercased()
        return LocalAudioSource.isArchiveExtension(ext)
    }

    // MARK: - 防和谐占位后缀还原

    private static let placeholderTailKeywords: Set<String> = [
        "del", "delete", "remove", "rm", "bak", "backup", "rename", "tmp", "temp", "fake"
    ]

    private static let disguisedTailExtensions: Set<String> = [
        "txt", "jpg", "jpeg", "png", "webp", "bmp", "gif", "mp4", "mkv", "mov", "avi", "pdf", "exe", "bin", "dat"
    ]

    /// 识别并还原网盘常见的防和谐占位扩展名，支持后缀内嵌、压缩方式后附占位、括号/下划线占位、
    /// 分卷中段占位与伪装尾后缀（如 `.z删除01`、`.zip删除`、`.zip.del`、`.7z_删`、`.zip(删除)`、
    /// `.7z.删除.001`、`.7z.001.mp4`、`.z01.txt`），不改动文件主体标题；仅当还原后命中合法归档或分卷模式时生效。
    static func sanitizeAntiCensorshipArchiveName(_ fileName: String) -> String {
        let parts = fileName.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        guard parts.count >= 2 else { return fileName }

        var working = parts

        // 1. 剥离末尾独立占位段或套在归档/分卷之后的伪装扩展名段（例如 `.zip.删除`、`.zip.del`、`.7z.001.mp4`）。
        while working.count >= 3 {
            let last = working.last!
            let prefixCandidate = working.dropLast().joined(separator: ".")
            if isPurePlaceholderSegment(last) {
                working.removeLast()
                continue
            }
            let lowerLast = last.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if disguisedTailExtensions.contains(lowerLast),
               isRecognizedCanonicalArchiveOrVolume(prefixCandidate) {
                working.removeLast()
                continue
            }
            break
        }

        // 2. 剥离分卷中段纯占位（例如 `RJ01410749.7z.删除.001` -> `RJ01410749.7z.001`、`RJ01410749.part1.del.rar` -> `RJ01410749.part1.rar`）。
        if working.count >= 4 {
            let midIndex = working.count - 2
            let prevIndex = working.count - 3
            if isPurePlaceholderSegment(working[midIndex]) {
                let cleanedPrev = extractAsciiAlnum(from: working[prevIndex]).lowercased()
                let cleanedTail = extractCleanedExtensionSegment(working[working.count - 1]).lowercased()
                if isValidCompoundArchivePair(prev: cleanedPrev, tail: cleanedTail) {
                    working.remove(at: midIndex)
                }
            }
        }

        // 3. 清洗末尾扩展名段（覆盖内嵌汉字如 `.z删除01`、尾部占位如 `.zip删除` / `.zip(删除)` / `.7z_删` / `.zip_del` / `.7z.001删`）。
        let lastIndex = working.count - 1
        let cleanedLast = extractCleanedExtensionSegment(working[lastIndex])
        if !cleanedLast.isEmpty {
            working[lastIndex] = cleanedLast
        }

        // 4. 仅当倒数第二段清洗后本身是复合归档/分卷标记（`7z`/`zip`/`rar`/`tar`/`partN`）
        //    且与尾段构成合法双后缀组合时才清洗，不触碰标题中包含点号与中日文的普通段（如 `Ver1.2 【中文】.zip`）。
        if working.count >= 3 {
            let prevIndex = working.count - 2
            let rawPrev = working[prevIndex]
            let cleanedPrev = extractCleanedExtensionSegment(rawPrev).lowercased()
            let tailLower = working[lastIndex].lowercased()
            if !cleanedPrev.isEmpty,
               cleanedPrev != rawPrev.lowercased(),
               isValidCompoundArchivePair(prev: cleanedPrev, tail: tailLower) {
                working[prevIndex] = cleanedPrev
            }
        }

        let candidate = working.joined(separator: ".")
        guard candidate != fileName else { return fileName }

        // 仅当清洗后确实命中合法压缩包或分卷命名时才采用，避免误伤含点号的常规音频标题。
        if isRecognizedCanonicalArchiveOrVolume(candidate) {
            return candidate
        }
        return fileName
    }

    private static func isRecognizedCanonicalArchiveOrVolume(_ candidate: String) -> Bool {
        if matchByteSplit(candidate) != nil
            || matchRarPart(candidate) != nil
            || matchRarOldVolume(candidate) != nil
            || matchSplitZipPart(candidate) != nil {
            return true
        }
        let lowerExt = URL(fileURLWithPath: candidate).pathExtension.lowercased()
        return LocalAudioSource.isArchiveExtension(lowerExt)
    }

    private static func isValidCompoundArchivePair(prev: String, tail: String) -> Bool {
        let isCompoundTar = prev == "tar" && ["gz", "xz", "lzma"].contains(tail)
        let isCompoundRarPart = prev.hasPrefix("part")
            && prev.count > 4
            && prev.dropFirst(4).allSatisfy(\.isNumber)
            && tail == "rar"
        let isCompoundByteSplit = ["7z", "zip", "rar", "tar"].contains(prev)
            && tail.count >= 2
            && tail.allSatisfy(\.isNumber)
        return isCompoundTar || isCompoundRarPart || isCompoundByteSplit
    }

    private static func extractAsciiAlnum(from raw: String) -> String {
        raw.filter { $0.isASCII && ($0.isLetter || $0.isNumber) }
    }

    private static func isPurePlaceholderSegment(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        let asciiAlnum = extractAsciiAlnum(from: trimmed).lowercased()
        if asciiAlnum.isEmpty { return true }
        if placeholderTailKeywords.contains(asciiAlnum) { return true }
        // 若剥离非 ASCII 后仍是合法归档或分卷后缀（例如 `r删除ar`、`002删除`），交由步骤 3 还原，不得整段删掉。
        if isCleanArchiveOrVolumeToken(asciiAlnum) {
            return false
        }
        // 含中文/非 ASCII 占位字且本身不含合法归档/分卷扩展核心（如 `改zip`、`删1`、`去掉我`）。
        if trimmed.contains(where: { !$0.isASCII }) {
            if trimmed.contains("删") || trimmed.contains("去") || trimmed.contains("改") || trimmed.contains("抹") {
                return true
            }
        }
        return false
    }

    private static func isCleanArchiveOrVolumeToken(_ asciiLower: String) -> Bool {
        LocalAudioSource.isArchiveExtension(asciiLower)
            || (asciiLower.count >= 2 && asciiLower.allSatisfy(\.isNumber))
            || (asciiLower.count == 3 && (asciiLower.first == "z" || asciiLower.first == "r")
                && asciiLower.dropFirst().allSatisfy(\.isNumber))
            || (asciiLower.hasPrefix("part") && asciiLower.count > 4 && asciiLower.dropFirst(4).allSatisfy(\.isNumber))
    }

    /// 清洗单个扩展名段中的防和谐占位（括号注释、下划线/连字符/空白后附占位词、以及内嵌非 ASCII 占位字）。
    private static func extractCleanedExtensionSegment(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        var text = trimmed
        guard !text.isEmpty else { return raw }

        // 先去掉末尾括号/方括号包裹的说明（如 `zip(删除)`、`7z（删）`、`rar【去】`、`zip (1)`）。
        let openBrackets: [Character] = ["(", "（", "[", "【", "{"]
        if let bracketIdx = text.firstIndex(where: { openBrackets.contains($0) }) {
            let head = String(text[..<bracketIdx]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !head.isEmpty {
                text = head
            }
        }
        let strippedBrackets = text != trimmed

        // 若包含空白、下划线或连字符分隔（如 `7z_删`、`zip_del`、`zip 改后缀`、`001-delete`），检查前段是否已是合法归档/分卷标记。
        let separators: [Character] = [" ", "_", "-"]
        if let sepIdx = text.firstIndex(where: { separators.contains($0) }) {
            let head = String(text[..<sepIdx])
            let tail = String(text[text.index(after: sepIdx)...])
            let cleanedHead = extractAsciiAlnum(from: head)
            if !cleanedHead.isEmpty, isPurePlaceholderSegment(tail) {
                return cleanedHead
            }
        }

        // 若含非 ASCII 字符，先移除非 ASCII 占位，再按后缀剥离常见附加关键词（如 `zip删除`、`z删除01`、`7z删del`）。
        if text.contains(where: { !$0.isASCII }) {
            let stripped = extractAsciiAlnum(from: text)
            if !stripped.isEmpty {
                return stripTrailingPlaceholderKeyword(from: stripped)
            }
        }

        // 纯 ASCII 组合（如 `zipdel`、`7zbak`），仅当去掉尾部占位词后命中已知归档后缀才剥离。
        let strippedKeyword = stripTrailingPlaceholderKeyword(from: text)
        if strippedKeyword != text {
            return strippedKeyword
        }

        return strippedBrackets ? text : raw
    }

    private static func stripTrailingPlaceholderKeyword(from ascii: String) -> String {
        let lower = ascii.lowercased()
        for kw in ["delete", "remove", "rename", "backup", "del", "bak", "tmp"] {
            if lower.hasSuffix(kw), ascii.count > kw.count {
                let stem = String(ascii.dropLast(kw.count))
                let stemLower = stem.lowercased()
                if LocalAudioSource.isArchiveExtension(stemLower)
                    || (stemLower.count >= 2 && stemLower.allSatisfy(\.isNumber))
                    || (stemLower.count == 3 && (stemLower.first == "z" || stemLower.first == "r") && stemLower.dropFirst().allSatisfy(\.isNumber)) {
                    return stem
                }
            }
        }
        return ascii
    }

    private static func preferredLooseBundleTitle(for urls: [URL]) -> String {
        for url in urls {
            if let rj = LocalWorkMetadataResolver.extractRJCode(from: url.lastPathComponent) {
                return rj
            }
        }
        if let firstAudio = urls.first(where: { LocalAudioSource.isPlayableAudioExtension(LocalAudioSource.normalizedExtension(for: $0)) }) {
            let stem = firstAudio.deletingPathExtension().lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines)
            if !stem.isEmpty { return stem }
        }
        return urls.first?.deletingPathExtension().lastPathComponent ?? NeiroLocalization.string("本地作品")
    }

    // MARK: - 命名解析辅助

    private static func matchByteSplit(_ fileName: String) -> ByteSplitMatch? {
        guard let dot = fileName.lastIndex(of: ".") else { return nil }
        let suffix = String(fileName[fileName.index(after: dot)...])
        guard suffix.allSatisfy(\.isASCII), suffix.allSatisfy(\.isNumber),
              let number = Int(suffix), number >= 1 else {
            return nil
        }
        let base = String(fileName[..<dot])
        guard !base.isEmpty else { return nil }
        let innerExt = URL(fileURLWithPath: base).pathExtension.lowercased()
        // 3 位及以上数字后缀（.001/.002）通用识别；2 位数字后缀（.01/.02）仅当内层已是已知压缩包后缀（如 .7z.01/.zip.01）时识别。
        let minDigits = LocalAudioSource.isArchiveExtension(innerExt) ? 2 : 3
        guard suffix.count >= minDigits else { return nil }
        return ByteSplitMatch(
            baseKey: base.lowercased(),
            displayBase: base,
            partNumber: number,
            digitWidth: suffix.count,
            innerExtension: innerExt.isEmpty ? "bin" : innerExt
        )
    }

    private static func matchRarPart(_ fileName: String) -> RarPartMatch? {
        let lower = fileName.lowercased()
        guard lower.hasSuffix(".rar") else { return nil }
        let withoutRar = String(fileName.dropLast(4))
        guard let dot = withoutRar.lastIndex(of: ".") else { return nil }
        let partSegment = String(withoutRar[withoutRar.index(after: dot)...])
        let lowerPart = partSegment.lowercased()
        guard lowerPart.hasPrefix("part") else { return nil }
        let digits = String(lowerPart.dropFirst(4))
        guard !digits.isEmpty, digits.allSatisfy(\.isASCII), digits.allSatisfy(\.isNumber),
              let number = Int(digits), number >= 1 else {
            return nil
        }
        let base = String(withoutRar[..<dot])
        guard !base.isEmpty else { return nil }
        return RarPartMatch(
            baseKey: base.lowercased(),
            displayBase: base,
            partNumber: number,
            digitWidth: digits.count
        )
    }

    private static func matchRarOldVolume(_ fileName: String) -> RarOldVolumeMatch? {
        guard let dot = fileName.lastIndex(of: ".") else { return nil }
        let ext = String(fileName[fileName.index(after: dot)...]).lowercased()
        guard ext.count == 3,
              let first = ext.first, first >= "r", first <= "z" else {
            return nil
        }
        let digits = String(ext.dropFirst())
        guard digits.allSatisfy(\.isASCII), digits.allSatisfy(\.isNumber),
              let num = Int(digits) else {
            return nil
        }
        // `.z01` 等由 Split ZIP 处理器识别，避免与旧式 RAR `.r00/.s00` 混淆。
        if first == "z" { return nil }
        let letterOffset = Int(first.asciiValue! - Character("r").asciiValue!)
        let base = String(fileName[..<dot])
        guard !base.isEmpty else { return nil }
        return RarOldVolumeMatch(
            baseKey: base.lowercased(),
            displayBase: base,
            sequenceIndex: letterOffset * 100 + num
        )
    }

    private static func matchSplitZipPart(_ fileName: String) -> SplitZipPartMatch? {
        guard let dot = fileName.lastIndex(of: ".") else { return nil }
        let ext = String(fileName[fileName.index(after: dot)...]).lowercased()
        guard ext.count >= 3, ext.first == "z" else { return nil }
        let digits = String(ext.dropFirst())
        guard digits.allSatisfy(\.isASCII), digits.allSatisfy(\.isNumber),
              let number = Int(digits), number >= 1 else {
            return nil
        }
        let base = String(fileName[..<dot])
        guard !base.isEmpty else { return nil }
        return SplitZipPartMatch(
            baseKey: base.lowercased(),
            displayBase: base,
            partNumber: number
        )
    }

    private static func formatOldRarExtension(sequenceIndex: Int) -> String {
        let letterIndex = max(0, sequenceIndex / 100)
        let num = max(0, sequenceIndex % 100)
        let scalar = UInt8(Int(Character("r").asciiValue!) + min(letterIndex, 7))
        return String(format: "%c%02d", scalar, num)
    }

    private static func deduplicateSorted(_ parts: [(Int, URL)]) -> [(Int, URL)] {
        var seen = Set<Int>()
        return parts
            .sorted { $0.0 < $1.0 }
            .filter { seen.insert($0.0).inserted }
    }

    private static func deduplicateSortedNamed(_ parts: [(Int, URL, String)]) -> [(Int, URL, String)] {
        var seen = Set<Int>()
        return parts
            .sorted { $0.0 < $1.0 }
            .filter { seen.insert($0.0).inserted }
    }

    private static func firstMissingIndex(in sortedIndices: [Int], startingAt start: Int, upTo end: Int) -> Int? {
        guard end >= start else { return nil }
        let present = Set(sortedIndices)
        for idx in start...end where !present.contains(idx) {
            return idx
        }
        return nil
    }
}

// MARK: - Split ZIP（.z01 + .z02 + ... + .zip）合并器

/// 将 PKWARE 标准分卷 ZIP（`.z01`..`.zNN` + `.zip`）流式合并为单卷标准 ZIP/ZIP64，
/// 并精确重写中心目录（Central Directory）及 EOCD / ZIP64 EOCD 中的磁盘号与绝对偏移量。
enum SplitZipMerger {
    enum MergeError: Error, Equatable {
        case emptyInput
        case invalidEndRecord
        case unsupportedDiskReference
        case ioFailed
    }

    private static let splitSignature: [UInt8] = [0x50, 0x4B, 0x07, 0x08]
    private static let cdEntrySignature: UInt32 = 0x02014B50
    private static let eocdSignature: UInt32 = 0x06054B50
    private static let zip64EocdSignature: UInt32 = 0x06064B50
    private static let zip64LocatorSignature: UInt32 = 0x07064B50
    private static let chunkSize = 1024 * 1024

    static func merge(
        orderedParts: [URL],
        finalZipURL: URL,
        destinationURL: URL,
        onProgress: (@Sendable (Int64) -> Void)? = nil
    ) throws {
        let allVolumes = orderedParts + [finalZipURL]
        guard allVolumes.count >= 2 else { throw MergeError.emptyInput }

        let fm = FileManager.default
        if fm.fileExists(atPath: destinationURL.path) {
            try? fm.removeItem(at: destinationURL)
        }
        guard fm.createFile(atPath: destinationURL.path, contents: nil) else {
            throw MergeError.ioFailed
        }

        let outHandle = try FileHandle(forUpdating: destinationURL)
        defer { try? outHandle.close() }

        // 1. 探测首卷是否携带 4 字节 Split Signature (`PK\x07\x08`)，记录每卷基准偏移。
        var hasSplitPrefix = false
        do {
            let firstReader = try FileHandle(forReadingFrom: allVolumes[0])
            defer { try? firstReader.close() }
            let lead = (try? firstReader.read(upToCount: 4)) ?? Data()
            if lead.count == 4, Array(lead) == splitSignature {
                hasSplitPrefix = true
            }
        }

        var diskBaseOffsets: [Int64] = []
        diskBaseOffsets.reserveCapacity(allVolumes.count)
        var cumulativeRawBytes: Int64 = 0
        var totalWritten: Int64 = 0
        let stripOffset: Int64 = hasSplitPrefix ? 4 : 0
        var lastReportAt = ContinuousClock.now

        for (diskIndex, volumeURL) in allVolumes.enumerated() {
            try Task.checkCancellation()
            diskBaseOffsets.append(cumulativeRawBytes - stripOffset)

            let reader = try FileHandle(forReadingFrom: volumeURL)
            defer { try? reader.close() }

            var volumeRawBytes: Int64 = 0
            if diskIndex == 0, hasSplitPrefix {
                try reader.seek(toOffset: 4)
                volumeRawBytes = 4
            }

            while true {
                try Task.checkCancellation()
                guard let chunk = try reader.read(upToCount: chunkSize), !chunk.isEmpty else {
                    break
                }
                try outHandle.write(contentsOf: chunk)
                let count = Int64(chunk.count)
                volumeRawBytes += count
                totalWritten += count
                if let onProgress {
                    let now = ContinuousClock.now
                    if now - lastReportAt >= .milliseconds(90) {
                        lastReportAt = now
                        onProgress(totalWritten)
                    }
                }
            }
            cumulativeRawBytes += volumeRawBytes
        }
        onProgress?(totalWritten)

        let mergedFileSize = try outHandle.seekToEnd()
        guard mergedFileSize >= 22 else { throw MergeError.invalidEndRecord }

        // 2. 在合并文件末尾定位 EOCD（及可选 ZIP64 EOCD Locator）。
        let tailLen = Int(min(mergedFileSize, UInt64(65557 + 20)))
        let tailStart = mergedFileSize - UInt64(tailLen)
        try outHandle.seek(toOffset: tailStart)
        guard let tailData = try outHandle.read(upToCount: tailLen), tailData.count == tailLen else {
            throw MergeError.invalidEndRecord
        }

        guard let eocdPosInTail = findEOCD(in: tailData) else {
            throw MergeError.invalidEndRecord
        }
        let eocdFileOffset = tailStart + UInt64(eocdPosInTail)
        let eocdCommentLen = Int(readU16(tailData, at: eocdPosInTail + 20))
        let eocdComment = tailData.subdata(in: (eocdPosInTail + 22)..<(eocdPosInTail + 22 + eocdCommentLen))

        var currentDisk = Int(readU16(tailData, at: eocdPosInTail + 4))
        var cdStartDisk = Int(readU16(tailData, at: eocdPosInTail + 6))
        var totalEntries = UInt64(readU16(tailData, at: eocdPosInTail + 10))
        var cdSize = UInt64(readU32(tailData, at: eocdPosInTail + 12))
        var cdRelOffset = UInt64(readU32(tailData, at: eocdPosInTail + 16))
        var hasZip64 = false
        var zip64VersionMadeBy: UInt16 = 45
        var zip64VersionNeeded: UInt16 = 45

        if eocdPosInTail >= 20, readU32(tailData, at: eocdPosInTail - 20) == zip64LocatorSignature {
            let locPos = eocdPosInTail - 20
            let zip64Disk = Int(readU32(tailData, at: locPos + 4))
            let zip64RelOffset = readU64(tailData, at: locPos + 8)
            guard zip64Disk >= 0, zip64Disk < diskBaseOffsets.count else {
                throw MergeError.unsupportedDiskReference
            }
            let zip64Abs = try resolvedAbsoluteOffset(relative: zip64RelOffset, diskBase: diskBaseOffsets[zip64Disk])
            guard zip64Abs <= mergedFileSize, mergedFileSize - zip64Abs >= 56 else {
                throw MergeError.invalidEndRecord
            }
            try outHandle.seek(toOffset: zip64Abs)
            guard let z64Header = try outHandle.read(upToCount: 56),
                  z64Header.count == 56,
                  readU32(z64Header, at: 0) == zip64EocdSignature else {
                throw MergeError.invalidEndRecord
            }
            hasZip64 = true
            zip64VersionMadeBy = readU16(z64Header, at: 12)
            zip64VersionNeeded = readU16(z64Header, at: 14)
            currentDisk = Int(readU32(z64Header, at: 16))
            cdStartDisk = Int(readU32(z64Header, at: 20))
            totalEntries = readU64(z64Header, at: 32)
            cdSize = readU64(z64Header, at: 40)
            cdRelOffset = readU64(z64Header, at: 48)
        }

        // 校验尾卷记录的磁盘编号与实际提供的分卷总数一致，及时拦截漏选中间卷。
        guard currentDisk == allVolumes.count - 1 else {
            throw MergeError.unsupportedDiskReference
        }
        guard cdStartDisk >= 0, cdStartDisk < diskBaseOffsets.count else {
            throw MergeError.unsupportedDiskReference
        }
        let newCDOffset = try resolvedAbsoluteOffset(relative: cdRelOffset, diskBase: diskBaseOffsets[cdStartDisk])
        let maxCentralDirectoryBytes: UInt64 = 256 * 1024 * 1024
        guard cdSize <= maxCentralDirectoryBytes,
              cdSize <= eocdFileOffset,
              newCDOffset <= eocdFileOffset - cdSize,
              let cdByteCount = Int(exactly: cdSize) else {
            throw MergeError.invalidEndRecord
        }

        // 3. 读取整个中心目录并逐条重写 `diskNumberStart = 0` 及合并后的绝对 `localHeaderOffset`。
        try outHandle.seek(toOffset: newCDOffset)
        guard let rawCD = try outHandle.read(upToCount: cdByteCount), rawCD.count == cdByteCount else {
            throw MergeError.invalidEndRecord
        }

        var patchedCD = Data(capacity: rawCD.count + 256)
        var cursor = 0
        var entryCount: UInt64 = 0
        var needsZip64 = hasZip64 || newCDOffset > UInt64(UInt32.max) || totalEntries > UInt64(UInt16.max)

        while cursor < rawCD.count {
            guard cursor + 46 <= rawCD.count, readU32(rawCD, at: cursor) == cdEntrySignature else {
                throw MergeError.invalidEndRecord
            }
            let nameLen = Int(readU16(rawCD, at: cursor + 28))
            let extraLen = Int(readU16(rawCD, at: cursor + 30))
            let commentLen = Int(readU16(rawCD, at: cursor + 32))
            let entryTotalLen = 46 + nameLen + extraLen + commentLen
            guard cursor + entryTotalLen <= rawCD.count else {
                throw MergeError.invalidEndRecord
            }

            var header = rawCD.subdata(in: cursor..<(cursor + 46))
            let nameBytes = rawCD.subdata(in: (cursor + 46)..<(cursor + 46 + nameLen))
            let extraBytes = rawCD.subdata(in: (cursor + 46 + nameLen)..<(cursor + 46 + nameLen + extraLen))
            let commentBytes = rawCD.subdata(in: (cursor + 46 + nameLen + extraLen)..<(cursor + entryTotalLen))

            let rawCompSize = readU32(header, at: 20)
            let rawUncompSize = readU32(header, at: 24)
            let rawDisk = readU16(header, at: 34)
            let rawLocalOffset = readU32(header, at: 42)

            let (patchedExtra, actualDisk, actualRelOffset) = try patchExtraFieldIfZip64(
                extraBytes,
                rawUncompSize: rawUncompSize,
                rawCompSize: rawCompSize,
                rawLocalOffset: rawLocalOffset,
                rawDisk: rawDisk,
                diskBaseOffsets: diskBaseOffsets
            )

            if rawLocalOffset == UInt32.max && actualRelOffset == nil {
                throw MergeError.invalidEndRecord
            }
            if rawDisk == UInt16.max && actualDisk == nil {
                throw MergeError.invalidEndRecord
            }

            let effectiveDisk = actualDisk ?? Int(rawDisk)
            let effectiveRelOffset = actualRelOffset ?? UInt64(rawLocalOffset)
            guard effectiveDisk >= 0, effectiveDisk < diskBaseOffsets.count else {
                throw MergeError.unsupportedDiskReference
            }
            let newLocalOffset = try resolvedAbsoluteOffset(
                relative: effectiveRelOffset,
                diskBase: diskBaseOffsets[effectiveDisk]
            )

            var finalExtra = patchedExtra
            writeU16(&header, at: 34, value: 0) // diskNumberStart = 0

            if newLocalOffset <= UInt64(UInt32.max) && rawLocalOffset != UInt32.max {
                writeU32(&header, at: 42, value: UInt32(newLocalOffset))
            } else if rawLocalOffset == UInt32.max {
                // 已在 ZIP64 扩展块中原地改写为 64 位新偏移。
                writeU32(&header, at: 42, value: UInt32.max)
                needsZip64 = true
            } else {
                // 合并前为 32 位偏移且合并后超过 4GB：在已有 0x0001 块内按规格顺序插入或新增 ZIP64 块。
                writeU32(&header, at: 42, value: UInt32.max)
                finalExtra = try upsertZip64LocalOffset(
                    in: finalExtra,
                    rawUncompSize: rawUncompSize,
                    rawCompSize: rawCompSize,
                    localOffset: newLocalOffset
                )
                needsZip64 = true
            }

            guard let finalExtraLen = UInt16(exactly: finalExtra.count) else {
                throw MergeError.invalidEndRecord
            }
            writeU16(&header, at: 30, value: finalExtraLen)
            patchedCD.append(header)
            patchedCD.append(nameBytes)
            patchedCD.append(finalExtra)
            patchedCD.append(commentBytes)

            cursor += entryTotalLen
            entryCount += 1
        }

        let newCDSize = UInt64(patchedCD.count)
        if newCDSize > UInt64(UInt32.max) { needsZip64 = true }

        // 4. 写回修正后的中心目录 + ZIP64 EOCD（按需）+ 标准 EOCD，并截断尾部多余字节。
        try outHandle.seek(toOffset: newCDOffset)
        try outHandle.write(contentsOf: patchedCD)

        if needsZip64 {
            let zip64EocdOffset = newCDOffset + newCDSize
            var z64 = Data(count: 56)
            writeU32(&z64, at: 0, value: zip64EocdSignature)
            writeU64(&z64, at: 4, value: 44)
            writeU16(&z64, at: 12, value: zip64VersionMadeBy)
            writeU16(&z64, at: 14, value: zip64VersionNeeded)
            writeU32(&z64, at: 16, value: 0) // disk number
            writeU32(&z64, at: 20, value: 0) // cd start disk
            writeU64(&z64, at: 24, value: entryCount)
            writeU64(&z64, at: 32, value: entryCount)
            writeU64(&z64, at: 40, value: newCDSize)
            writeU64(&z64, at: 48, value: newCDOffset)
            try outHandle.write(contentsOf: z64)

            var loc = Data(count: 20)
            writeU32(&loc, at: 0, value: zip64LocatorSignature)
            writeU32(&loc, at: 4, value: 0)
            writeU64(&loc, at: 8, value: zip64EocdOffset)
            writeU32(&loc, at: 16, value: 1)
            try outHandle.write(contentsOf: loc)
        }

        var eocd = Data(count: 22)
        writeU32(&eocd, at: 0, value: eocdSignature)
        writeU16(&eocd, at: 4, value: 0)
        writeU16(&eocd, at: 6, value: 0)
        let eocdEntries = entryCount > UInt64(UInt16.max) ? UInt16.max : UInt16(entryCount)
        writeU16(&eocd, at: 8, value: eocdEntries)
        writeU16(&eocd, at: 10, value: eocdEntries)
        writeU32(&eocd, at: 12, value: newCDSize > UInt64(UInt32.max) ? UInt32.max : UInt32(newCDSize))
        writeU32(&eocd, at: 16, value: newCDOffset > UInt64(UInt32.max) ? UInt32.max : UInt32(newCDOffset))
        writeU16(&eocd, at: 20, value: UInt16(eocdComment.count))
        try outHandle.write(contentsOf: eocd)
        if !eocdComment.isEmpty {
            try outHandle.write(contentsOf: eocdComment)
        }

        let finalLength = try outHandle.offset()
        try outHandle.truncate(atOffset: finalLength)
    }

    // MARK: - ZIP 二进制辅助

    private static func findEOCD(in tail: Data) -> Int? {
        guard tail.count >= 22 else { return nil }
        for pos in stride(from: tail.count - 22, through: 0, by: -1) {
            if readU32(tail, at: pos) == eocdSignature {
                let commentLen = Int(readU16(tail, at: pos + 20))
                if pos + 22 + commentLen == tail.count {
                    return pos
                }
            }
        }
        return nil
    }

    private static func patchExtraFieldIfZip64(
        _ extra: Data,
        rawUncompSize: UInt32,
        rawCompSize: UInt32,
        rawLocalOffset: UInt32,
        rawDisk: UInt16,
        diskBaseOffsets: [Int64]
    ) throws -> (Data, Int?, UInt64?) {
        guard rawLocalOffset == UInt32.max || rawDisk == UInt16.max else {
            return (extra, nil, nil)
        }
        var mutable = extra
        var pos = 0
        while pos + 4 <= mutable.count {
            let headerID = readU16(mutable, at: pos)
            let dataSize = Int(readU16(mutable, at: pos + 2))
            guard pos + 4 + dataSize <= mutable.count else { break }
            if headerID == 0x0001 {
                var fieldOffset = pos + 4
                let fieldEnd = fieldOffset + dataSize
                if rawUncompSize == UInt32.max { fieldOffset += 8 }
                if rawCompSize == UInt32.max { fieldOffset += 8 }

                var parsedOffset: UInt64?
                var offsetFieldPos: Int?
                if rawLocalOffset == UInt32.max, fieldOffset + 8 <= fieldEnd {
                    offsetFieldPos = fieldOffset
                    parsedOffset = readU64(mutable, at: fieldOffset)
                    fieldOffset += 8
                }

                var parsedDisk: Int?
                var diskFieldPos: Int?
                if rawDisk == UInt16.max, fieldOffset + 4 <= fieldEnd {
                    diskFieldPos = fieldOffset
                    parsedDisk = Int(readU32(mutable, at: fieldOffset))
                }

                let effectiveDisk = parsedDisk ?? Int(rawDisk)
                let effectiveRel = parsedOffset ?? UInt64(rawLocalOffset)
                guard effectiveDisk >= 0, effectiveDisk < diskBaseOffsets.count else {
                    throw MergeError.unsupportedDiskReference
                }
                let absOffset = try resolvedAbsoluteOffset(
                    relative: effectiveRel,
                    diskBase: diskBaseOffsets[effectiveDisk]
                )
                if let offsetFieldPos {
                    writeU64(&mutable, at: offsetFieldPos, value: absOffset)
                }
                if let diskFieldPos {
                    writeU32(&mutable, at: diskFieldPos, value: 0)
                }
                return (mutable, parsedDisk, parsedOffset)
            }
            pos += 4 + dataSize
        }
        return (mutable, nil, nil)
    }

    private static func resolvedAbsoluteOffset(relative: UInt64, diskBase: Int64) throws -> UInt64 {
        if diskBase >= 0 {
            let (sum, overflow) = relative.addingReportingOverflow(UInt64(diskBase))
            if overflow { throw MergeError.invalidEndRecord }
            return sum
        } else {
            let absNeg = UInt64(bitPattern: diskBase == Int64.min ? Int64.max : -diskBase)
            guard diskBase != Int64.min, relative >= absNeg else {
                throw MergeError.invalidEndRecord
            }
            return relative - absNeg
        }
    }

    /// 若条目已有 `0x0001` ZIP64 扩展块，按 PKWARE 规范顺序在 `uncompSize`/`compSize` 之后、`diskNumber` 之前插入 8 字节 `localOffset`；
    /// 否则追加新的 `0x0001` 扩展块，杜绝产生重复双 `0x0001` 块。
    static func upsertZip64LocalOffset(
        in extra: Data,
        rawUncompSize: UInt32,
        rawCompSize: UInt32,
        localOffset: UInt64
    ) throws -> Data {
        var pos = 0
        while pos + 4 <= extra.count {
            let headerID = readU16(extra, at: pos)
            let dataSize = Int(readU16(extra, at: pos + 2))
            guard pos + 4 + dataSize <= extra.count else { break }
            if headerID == 0x0001 {
                let prefixLen = (rawUncompSize == UInt32.max ? 8 : 0) + (rawCompSize == UInt32.max ? 8 : 0)
                guard prefixLen <= dataSize,
                      let newDataSize = UInt16(exactly: dataSize + 8) else {
                    throw MergeError.invalidEndRecord
                }
                let insertPos = pos + 4 + prefixLen
                var out = Data(capacity: extra.count + 8)
                out.append(extra.subdata(in: 0..<(pos + 2)))
                var sizeBytes = Data(count: 2)
                writeU16(&sizeBytes, at: 0, value: newDataSize)
                out.append(sizeBytes)
                out.append(extra.subdata(in: (pos + 4)..<insertPos))
                var offsetBytes = Data(count: 8)
                writeU64(&offsetBytes, at: 0, value: localOffset)
                out.append(offsetBytes)
                out.append(extra.subdata(in: insertPos..<extra.count))
                return out
            }
            pos += 4 + dataSize
        }

        var out = extra
        var block = Data(count: 12)
        writeU16(&block, at: 0, value: 0x0001)
        writeU16(&block, at: 2, value: 8)
        writeU64(&block, at: 4, value: localOffset)
        out.append(block)
        return out
    }

    private static func readU16(_ data: Data, at offset: Int) -> UInt16 {
        UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
    }

    private static func readU32(_ data: Data, at offset: Int) -> UInt32 {
        UInt32(data[offset])
            | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16)
            | (UInt32(data[offset + 3]) << 24)
    }

    private static func readU64(_ data: Data, at offset: Int) -> UInt64 {
        UInt64(readU32(data, at: offset)) | (UInt64(readU32(data, at: offset + 4)) << 32)
    }

    private static func writeU16(_ data: inout Data, at offset: Int, value: UInt16) {
        data[offset] = UInt8(value & 0xFF)
        data[offset + 1] = UInt8((value >> 8) & 0xFF)
    }

    private static func writeU32(_ data: inout Data, at offset: Int, value: UInt32) {
        data[offset] = UInt8(value & 0xFF)
        data[offset + 1] = UInt8((value >> 8) & 0xFF)
        data[offset + 2] = UInt8((value >> 16) & 0xFF)
        data[offset + 3] = UInt8((value >> 24) & 0xFF)
    }

    private static func writeU64(_ data: inout Data, at offset: Int, value: UInt64) {
        writeU32(&data, at: offset, value: UInt32(value & 0xFFFF_FFFF))
        writeU32(&data, at: offset + 4, value: UInt32((value >> 32) & 0xFFFF_FFFF))
    }
}
