import Foundation

/// 将主站同 RJ 作品的分轨时长树与外源单轨长音频自动对齐，仅在总时长吻合时生成章节列表。
enum SingleTrackChapterAligner {
    /// 最多允许的整轨时长偏差：短片宽容 15s，超长 2h 拼接按 1.5% 封顶 45s。
    static func allowedDurationDelta(for singleTrackDuration: Double) -> Double {
        max(15.0, min(45.0, singleTrackDuration * 0.015))
    }

    static func numericRJID(from catalogRJ: String?) -> Int? {
        guard let catalogRJ, let normalized = ExternalRJPattern.normalized(catalogRJ) else {
            return nil
        }
        return Int(normalized.dropFirst(2))
    }

    static func align(
        singleTrackKey: String?,
        singleTrackDuration: Double,
        catalogTracks: [TrackNode]
    ) -> [ExternalAudioChapter] {
        guard singleTrackDuration.isFinite, singleTrackDuration >= 120, !catalogTracks.isEmpty else {
            return []
        }

        let groups = candidateGroups(in: catalogTracks)
        let allowedDelta = allowedDurationDelta(for: singleTrackDuration)

        var bestMatch: (tracks: [TrackNode], delta: Double)?
        for group in groups {
            guard group.count >= 2 else { continue }
            var totalDuration: Double = 0
            var allValid = true
            for track in group {
                guard let d = track.duration, d.isFinite, d > 0 else {
                    allValid = false
                    break
                }
                totalDuration += d
            }
            guard allValid else { continue }
            let delta = abs(totalDuration - singleTrackDuration)
            guard delta <= allowedDelta else { continue }
            if let currentBest = bestMatch {
                if delta < currentBest.delta - 0.5 {
                    bestMatch = (group, delta)
                }
            } else {
                bestMatch = (group, delta)
            }
        }

        guard let resolved = bestMatch?.tracks else { return [] }
        var cursor: Double = 0
        var chapters: [ExternalAudioChapter] = []
        chapters.reserveCapacity(resolved.count)
        for (index, item) in resolved.enumerated() {
            let cleaned = TrackTitleFormatter.displayTitle(from: item.title)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let title = cleaned.isEmpty ? String(format: "Track %02d", index + 1) : cleaned
            chapters.append(ExternalAudioChapter(title: title, startTime: cursor, rawTrackKey: singleTrackKey))
            cursor += item.duration ?? 0
        }
        return chapters
    }

    private static func candidateGroups(in nodes: [TrackNode]) -> [[TrackNode]] {
        var groups: [[TrackNode]] = []
        var seenSignatures = Set<String>()

        func appendIfUnique(_ candidate: [TrackNode]) {
            guard candidate.count >= 2 else { return }
            let signature = candidate.map { "\($0.title)#\($0.duration ?? -1)" }.joined(separator: "|")
            if seenSignatures.insert(signature).inserted {
                groups.append(candidate)
            }
        }

        // 1. 全扁平递归视图（适配单层或多 Disc 结构）
        appendIfUnique(flattenAudio(in: nodes))

        // 2. 顶层各分支（例如 mp3 / wav / SE有無 版本文件夹）及其深层分轨
        for node in nodes where node.isFolder {
            let branchAudio = flattenAudio(in: node.children ?? [])
            appendIfUnique(branchAudio)
        }

        // 3. 每个具体子文件夹内直接包含的同级音轨
        func visitFolders(_ list: [TrackNode]) {
            for node in list where node.isFolder {
                let children = node.children ?? []
                let directAudio = children.filter(\.isAudio)
                appendIfUnique(directAudio)
                visitFolders(children)
            }
        }
        visitFolders(nodes)
        return groups
    }

    private static func flattenAudio(in nodes: [TrackNode]) -> [TrackNode] {
        var result: [TrackNode] = []
        for node in nodes {
            if node.isAudio {
                result.append(node)
            } else if node.isFolder, let children = node.children {
                result.append(contentsOf: flattenAudio(in: children))
            }
        }
        return result
    }
}

/// 会话级 RJ 分轨查询缓存：避免在同一会话内反复查询同一 RJ 号（包含 404/未命中负缓存）。
actor SingleTrackChapterCatalogCache {
    static let shared = SingleTrackChapterCatalogCache()
    private static let capacity = 64

    private var entries: [Int: [TrackNode]] = [:]
    private var order: [Int] = []

    func tracks(for rjID: Int) -> [TrackNode]? {
        entries[rjID]
    }

    func store(_ tracks: [TrackNode], for rjID: Int) {
        if entries.updateValue(tracks, forKey: rjID) == nil {
            order.append(rjID)
            while order.count > Self.capacity {
                let oldest = order.removeFirst()
                entries[oldest] = nil
            }
        }
    }

    func invalidate(rjID: Int) {
        entries[rjID] = nil
        order.removeAll { $0 == rjID }
    }
}
