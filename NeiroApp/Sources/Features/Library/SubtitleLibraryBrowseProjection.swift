import Foundation

struct SubtitleWorkFolder: Identifiable, Sendable {
    let id: String
    let title: String
    let sourceID: String?
    let groupIDs: Set<String>
    let fileCount: Int
    let associationSummary: String
    let isFullyAssociated: Bool

    var localizedAssociationSummary: String {
        NeiroLocalization.string(associationSummary)
    }
}

struct SubtitleFileItem: Identifiable, Sendable {
    let id: String
    let assetID: String
    let entryIDs: Set<String>
    let title: String
    let matchSummary: String
    var format: String = ""
    var encoding: SubtitleTextEncoding = .automatic
    var boundTrackCount: Int = 0
    var needsParseReview: Bool = false

    var localizedMatchSummary: String {
        NeiroLocalization.string(matchSummary)
    }
}

    /// 统计、文件夹和删除范围均由同一索引投影，不另存一份目录。
struct SubtitleLibraryBrowseProjection: Sendable {
    let folders: [SubtitleWorkFolder]
    private let associatedFolders: [SubtitleWorkFolder]
    private let unassociatedFolders: [SubtitleWorkFolder]
    private let entries: [SubtitleLibraryEntry]
    private let assets: [String: SubtitleLibraryAsset]
    private let groups: [String: SubtitleWorkGroup]
    private let entryIndicesByGroup: [String: [Int]]
    private let workKeysByGroup: [String: String]
    private let folderIndicesByGroup: [String: Int]
    private let folderIndicesByRJ: [String: Set<Int>]
    private let folderIndicesByWorkIdentity: [String: Set<Int>]
    private let sortedFolderIndicesByPackage: [String: [Int]]
    private let countsByPackage: [String: (all: Int, associated: Int, pending: Int)]
    private let boundTrackCounts: [WorkAssetKey: Int]
    private let boundTrackBindings: [WorkAssetKey: [SubtitleTrackBinding]]
    let totalAssetByteCount: Int64
    let associatedCount: Int
    let pendingCount: Int
    /// 待自动匹配与已确认未收录的组数量；视图渲染按 revision 缓存，避免逐帧全表扫描。
    let pendingLookupGroupCount: Int
    let lookupMissedGroupCount: Int

    init(snapshot: SubtitleLibrarySnapshot) {
        let groups = Dictionary(uniqueKeysWithValues: snapshot.groups.map { ($0.id, $0) })
        let workKeysByGroup = groups.mapValues(Self.workKey)
        let entryIndicesByGroup = Dictionary(grouping: snapshot.entries.indices) { snapshot.entries[$0].groupID }
        self.entries = snapshot.entries
        self.assets = Dictionary(uniqueKeysWithValues: snapshot.assets.map { ($0.id, $0) })
        self.totalAssetByteCount = snapshot.assets.reduce(0) { $0 + $1.byteCount }
        self.groups = groups
        self.entryIndicesByGroup = entryIndicesByGroup
        self.workKeysByGroup = workKeysByGroup
        let bindingData = Self.bindingEntries(snapshot.bindings)
        self.boundTrackCounts = bindingData.counts
        self.boundTrackBindings = bindingData.bindings
        let grouped = Dictionary(grouping: snapshot.groups.filter { entryIndicesByGroup[$0.id] != nil }) {
            workKeysByGroup[$0.id]!
        }
        let folders = grouped.map { key, members in
            let sorted = members.sorted { $0.id < $1.id }
            let work = sorted.compactMap(\.resolvedWork).first
            let sourceID = work?.sourceID ?? sorted.compactMap(\.detectedSourceID).first
            let title = work.flatMap { $0.title.isEmpty ? nil : $0.title } ?? sourceID ?? "待关联作品"
            var files: Set<FileKey> = []
            for member in members {
                for index in entryIndicesByGroup[member.id] ?? [] {
                    files.insert(FileKey(snapshot.entries[index]))
                }
            }
            return SubtitleWorkFolder(id: key, title: title, sourceID: sourceID,
                                      groupIDs: Set(members.map(\.id)), fileCount: files.count,
                                      associationSummary: Self.associationSummary(members),
                                      isFullyAssociated: members.allSatisfy { $0.resolvedWork != nil && $0.associationIssue == nil })
        }.sorted {
            let comparison = $0.title.localizedStandardCompare($1.title)
            return comparison == .orderedSame ? $0.id < $1.id : comparison == .orderedAscending
        }
        self.folders = folders
        var associatedList: [SubtitleWorkFolder] = []
        var unassociatedList: [SubtitleWorkFolder] = []
        associatedList.reserveCapacity(folders.count)
        for folder in folders {
            if folder.isFullyAssociated {
                associatedList.append(folder)
            } else {
                unassociatedList.append(folder)
            }
        }
        self.associatedFolders = associatedList
        self.unassociatedFolders = unassociatedList
        self.associatedCount = associatedList.count
        self.pendingCount = unassociatedList.count
        var folderIndicesByGroup: [String: Int] = [:]
        for (index, folder) in folders.enumerated() {
            for groupID in folder.groupIDs { folderIndicesByGroup[groupID] = index }
        }
        self.folderIndicesByGroup = folderIndicesByGroup
        var folderIndicesByRJ: [String: Set<Int>] = [:]
        var folderIndicesByWorkIdentity: [String: Set<Int>] = [:]
        var folderIndicesByPackage: [String: Set<Int>] = [:]
        for group in snapshot.groups {
            guard let index = folderIndicesByGroup[group.id] else { continue }
            for sourceID in [group.detectedSourceID, group.resolvedWork?.sourceID].compactMap(SubtitleRJ.normalized) {
                folderIndicesByRJ[sourceID, default: []].insert(index)
            }
            if let work = group.resolvedWork {
                folderIndicesByWorkIdentity[work.identityKey, default: []].insert(index)
            }
            folderIndicesByPackage[group.packageID, default: []].insert(index)
        }
        self.folderIndicesByRJ = folderIndicesByRJ
        self.folderIndicesByWorkIdentity = folderIndicesByWorkIdentity
        var sortedByPkg: [String: [Int]] = [:]
        var countsByPkg: [String: (all: Int, associated: Int, pending: Int)] = [:]
        for (pkgID, indexSet) in folderIndicesByPackage {
            let sortedIndices = indexSet.sorted()
            sortedByPkg[pkgID] = sortedIndices
            var associated = 0
            for idx in sortedIndices where folders[idx].isFullyAssociated { associated += 1 }
            countsByPkg[pkgID] = (sortedIndices.count, associated, sortedIndices.count - associated)
        }
        self.sortedFolderIndicesByPackage = sortedByPkg
        self.countsByPackage = countsByPkg
        pendingLookupGroupCount = snapshot.groups.lazy.filter(Self.canAutoLookup).count
        lookupMissedGroupCount = snapshot.groups.lazy.filter { $0.lookupMissed && $0.resolvedWork == nil }.count
    }

    private static func canAutoLookup(_ group: SubtitleWorkGroup) -> Bool {
        group.resolvedWork == nil && group.recognitionIssue == nil
            && group.associationIssue == nil && group.detectedSourceID != nil && !group.lookupMissed
    }

    func scopeCounts(packageID: String?) -> (all: Int, associated: Int, pending: Int) {
        if let packageID {
            return countsByPackage[packageID] ?? (0, 0, 0)
        }
        return (folders.count, associatedCount, pendingCount)
    }

    /// 播放主站作品前判定本地库是否存在需建立或刷新关联的字幕组，避免无字幕作品触发整库重压写盘。
    func hasPendingPlaybackAssociation(for work: SubtitleWorkReference) -> Bool {
        var candidates: Set<Int> = []
        if let normalizedRJ = SubtitleRJ.normalized(work.sourceID),
           let byRJ = folderIndicesByRJ[normalizedRJ] {
            candidates.formUnion(byRJ)
        }
        if let byWork = folderIndicesByWorkIdentity[work.identityKey] {
            candidates.formUnion(byWork)
        }
        guard !candidates.isEmpty else { return false }
        for folderIndex in candidates {
            for groupID in folders[folderIndex].groupIDs {
                guard let group = groups[groupID],
                      !group.isManuallyAssociated,
                      group.recognitionIssue == nil else { continue }
                if group.resolvedWork == nil
                    || (group.resolvedWork?.catalogueID == work.catalogueID && group.resolvedWork != work) {
                    return true
                }
            }
        }
        return false
    }

    /// 指定包内含字幕的 folder 列表，查表实现，避免渲染时全库过滤。
    func folders(inPackage packageID: String) -> [SubtitleWorkFolder] {
        (sortedFolderIndicesByPackage[packageID] ?? []).map { folders[$0] }
    }

    /// 统一主页关键词搜索与可选批次范围过滤，支持 RJ 编号及作品标题。
    func folders(matchingQuery query: String,
                 association: SubtitleWorkAssociationFilter = .all,
                 packageID: String? = nil) -> [SubtitleWorkFolder] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if packageID == nil && trimmed.isEmpty {
            switch association {
            case .all: return folders
            case .associated: return associatedFolders
            case .unassociated: return unassociatedFolders
            }
        }
        let base: [SubtitleWorkFolder]
        if let packageID {
            base = (sortedFolderIndicesByPackage[packageID] ?? []).map { folders[$0] }
        } else {
            base = folders
        }
        let byAssociation = association == .all ? base : base.filter(association.includes)
        guard !trimmed.isEmpty else { return byAssociation }
        let normalizedRJ = SubtitleRJ.normalized(trimmed)
        return byAssociation.filter { folder in
            if let normalizedRJ,
               folder.sourceID == normalizedRJ || (folderIndicesByRJ[normalizedRJ].map { indices in
                   indices.contains { folders[$0].id == folder.id }
               } ?? false) {
                return true
            }
            if folder.title.localizedCaseInsensitiveContains(trimmed) { return true }
            if let sourceID = folder.sourceID, sourceID.localizedCaseInsensitiveContains(trimmed) { return true }
            return false
        }
    }

    func folders(matching filter: SubtitleWorkFilter,
                 association: SubtitleWorkAssociationFilter = .all) -> [SubtitleWorkFolder] {
        let matches: [SubtitleWorkFolder]
        switch filter {
        case .all: matches = folders
        case .invalid: matches = []
        case .sourceID(let sourceID):
            matches = (folderIndicesByRJ[sourceID] ?? []).sorted().map { folders[$0] }
        }
        return association == .all ? matches : matches.filter(association.includes)
    }

    func removalScope(in groupIDs: Set<String>) -> SubtitleWorkRemovalScope {
        let selected = groupIDs.intersection(folderIndicesByGroup.keys)
        var entryIDs: Set<String> = []
        for groupID in selected {
            for index in entryIndicesByGroup[groupID] ?? [] { entryIDs.insert(entries[index].id) }
        }
        let fileCount = groupedEntries(in: selected).keys.reduce(0) { count, key in
            count + (assets[key.file.assetID] == nil ? 0 : 1)
        }
        return SubtitleWorkRemovalScope(groupIDs: selected, entryIDs: entryIDs,
            workCount: Set(selected.compactMap { folderIndicesByGroup[$0] }).count, fileCount: fileCount)
    }

    func files(in groupIDs: Set<String>) -> [SubtitleFileItem] {
        groupedEntries(in: groupIDs).compactMap { key, indices -> SubtitleFileItem? in
            guard let firstIndex = indices.min(by: { left, right in
                let lhs = entries[left].originalPath, rhs = entries[right].originalPath
                return lhs == rhs ? left < right : lhs < rhs
            }), let asset = assets[key.file.assetID] else { return nil }
            let first = entries[firstIndex]
            let sourceGroups = Set(indices.map { entries[$0].groupID }).compactMap { groups[$0] }
            let boundTracks = boundTrackCounts[WorkAssetKey(work: key.work, assetID: asset.id)] ?? 0
            let summary: String
            if asset.parseIssue != nil && !asset.isSynchronized { summary = "字幕解析需检查" }
            else if boundTracks > 0 { summary = "已绑定 \(boundTracks) 个音轨" }
            else if sourceGroups.contains(where: { $0.resolvedWork == nil || $0.associationIssue != nil }) {
                summary = Self.associationSummary(sourceGroups)
            } else { summary = "已关联作品 · 播放时匹配" }
            return SubtitleFileItem(
                id: key.id,
                assetID: asset.id,
                entryIDs: Set(indices.map { entries[$0].id }),
                title: first.fileName,
                matchSummary: summary,
                format: asset.format.uppercased(),
                encoding: asset.encoding,
                boundTrackCount: boundTracks,
                needsParseReview: asset.parseIssue != nil && !asset.isSynchronized
            )
        }.sorted {
            let comparison = $0.title.localizedStandardCompare($1.title)
            return comparison == .orderedSame ? $0.id < $1.id : comparison == .orderedAscending
        }
    }

    func folder(containing groupIDs: Set<String>) -> SubtitleWorkFolder? {
        let matches = Set(groupIDs.compactMap { folderIndicesByGroup[$0] })
        guard matches.count == 1, let index = matches.first else { return nil }
        let folder = folders[index]
        let scope = folder.groupIDs.intersection(groupIDs)
        let fileCount = groupedEntries(in: scope).keys.reduce(0) { count, key in
            count + (assets[key.file.assetID] == nil ? 0 : 1)
        }
        return SubtitleWorkFolder(id: folder.id, title: folder.title, sourceID: folder.sourceID,
                                  groupIDs: scope, fileCount: fileCount,
                                  associationSummary: folder.associationSummary,
                                  isFullyAssociated: scope.allSatisfy {
                                      groups[$0]?.resolvedWork != nil && groups[$0]?.associationIssue == nil
                                  })
    }

    func boundTracks(in groupIDs: Set<String>, assetID: String) -> [SubtitleTrackBinding] {
        let works = Set(groupIDs.compactMap { workKeysByGroup[$0] })
        var seen: Set<String> = []
        var result: [SubtitleTrackBinding] = []
        for work in works {
            for binding in boundTrackBindings[WorkAssetKey(work: work, assetID: assetID)] ?? [] {
                if seen.insert(binding.id).inserted { result.append(binding) }
            }
        }
        return result.sorted {
            let lhs = $0.context.relativePath.joined(separator: "/")
            let rhs = $1.context.relativePath.joined(separator: "/")
            return lhs == rhs ? $0.id < $1.id : lhs < rhs
        }
    }

    private func groupedEntries(in groupIDs: Set<String>) -> [ScopedFileKey: [Int]] {
        var grouped: [ScopedFileKey: [Int]] = [:]
        // 来源只保存行位置；展开一个作品时不扫描或复制其他作品的条目。
        for groupID in groupIDs {
            let work = workKeysByGroup[groupID] ?? "group:\(groupID)"
            for index in entryIndicesByGroup[groupID] ?? [] {
                grouped[ScopedFileKey(work: work, file: FileKey(entries[index])), default: []].append(index)
            }
        }
        return grouped
    }

    private static func bindingEntries(_ bindings: [SubtitleTrackBinding])
        -> (counts: [WorkAssetKey: Int], bindings: [WorkAssetKey: [SubtitleTrackBinding]]) {
        var counts: [WorkAssetKey: Int] = [:]
        var grouped: [WorkAssetKey: [SubtitleTrackBinding]] = [:]
        for binding in bindings {
            guard case .asset(let assetID) = binding.selection else { continue }
            let work = SubtitleContentHash.identity([binding.context.catalogueID, String(binding.context.workID)])
            let key = WorkAssetKey(work: "work:\(work)", assetID: assetID)
            counts[key, default: 0] += 1
            grouped[key, default: []].append(binding)
        }
        return (counts, grouped)
    }

    private static func workKey(_ group: SubtitleWorkGroup) -> String {
        if let work = group.resolvedWork { return "work:\(work.identityKey)" }
        if group.recognitionIssue == nil, group.associationIssue == nil,
           let sourceID = SubtitleRJ.normalized(group.detectedSourceID) {
            return "unresolved:\(sourceID)"
        }
        return "group:\(group.id)"
    }

    private struct FileKey: Hashable, Sendable {
        let assetID: String
        let path: String

        init(_ entry: SubtitleLibraryEntry) {
            assetID = entry.assetID
            path = entry.relativeTrackPath.precomposedStringWithCanonicalMapping
        }
    }

    private struct ScopedFileKey: Hashable, Sendable {
        let work: String
        let file: FileKey

        var id: String {
            let fileID = SubtitleContentHash.identity([file.assetID, file.path])
            return SubtitleContentHash.identity([work, fileID])
        }
    }

    private struct WorkAssetKey: Hashable, Sendable {
        let work: String
        let assetID: String
    }

    private static func associationSummary(_ groups: [SubtitleWorkGroup]) -> String {
        if groups.contains(where: { $0.associationIssue != nil }) { return "关联需确认" }
        return groups.allSatisfy { $0.resolvedWork != nil } ? "已关联作品" : "待关联作品"
    }
}
