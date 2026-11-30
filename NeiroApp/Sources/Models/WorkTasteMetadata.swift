import Foundation

// MARK: - 性癖画像元数据模型（仅主站）

/// 作品标签快照。只保留聚合与导航需要的整数字段，不复制 `Tag` 的投票态。
///
/// `Tag.id` 是主站全站唯一的整数标签 ID（见 `Models/Work.swift` 的 `struct Tag`），
/// 因此本地画像可以直接按 ID 聚合，不需要跨源假名同义词表。
struct WorkTagItem: Codable, Equatable, Hashable, Sendable, Identifiable {
    let id: Int
    let name: String
}

/// 声优快照，使用服务端字符串标识。
struct WorkVaItem: Codable, Equatable, Hashable, Sendable, Identifiable {
    let id: String
    let name: String
}

/// 单部主站作品的画像元数据。
///
/// 只存"能被一个整数 workID 唯一定位"的数据：主站作品天然满足这一点，
/// 因此这里不做任何来源抽象，也不引入外部源字段。
struct WorkTasteMetadata: Codable, Equatable, Hashable, Sendable {
    let workID: Int
    /// 真实 RJ 番号（`Work.sourceId`），缺失为空串。
    let sourceID: String
    let title: String
    let circleID: Int?
    let circleName: String
    let tags: [WorkTagItem]
    let vas: [WorkVaItem]
    let updatedAt: Date

    init(workID: Int,
         sourceID: String = "",
         title: String = "",
         circleID: Int? = nil,
         circleName: String = "",
         tags: [WorkTagItem] = [],
         vas: [WorkVaItem] = [],
         updatedAt: Date) {
        self.workID = workID
        self.sourceID = sourceID
        self.title = title
        self.circleID = circleID
        self.circleName = circleName
        self.tags = tags
        self.vas = vas
        self.updatedAt = updatedAt
    }

    /// 格式化作品编号（优先使用真实 RJ 号，缺失使用 workID 格式化兜底）。
    var displayId: String {
        !sourceID.isEmpty ? sourceID : String(format: "RJ%06d", workID)
    }

    /// 至少有一项可参与画像聚合的内容；全空的记录不值得占位。
    var hasTasteContent: Bool { !tags.isEmpty || !vas.isEmpty }

    /// 从主站作品建立快照；外源作品返回 `nil`（本特性严格仅适配主站）。
    ///
    /// 标签统一走 `Work.visibleTags`，它已剔除被用户点踩反对（`visibility == .downvoted`）
    /// 的标签；声优按 `Va.id` 去重并丢弃空名，避免画像被脏数据放大。
    init?(mainSiteWork work: Work, at date: Date) {
        guard work.sourceMount == nil else { return nil }
        let circleTitle = work.circleTitle
        var seenVa = Set<String>()
        let vaItems = (work.vas ?? []).compactMap { va -> WorkVaItem? in
            let name = va.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let identifier = va.id.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, !identifier.isEmpty, seenVa.insert(identifier).inserted else { return nil }
            return WorkVaItem(id: identifier, name: name)
        }
        var seenTag = Set<Int>()
        let tagItems = work.visibleTags.compactMap { tag -> WorkTagItem? in
            let name = tag.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, seenTag.insert(tag.id).inserted else { return nil }
            return WorkTagItem(id: tag.id, name: name)
        }
        let normalizedCircleID = (work.circleId ?? 0) > 0 ? work.circleId : nil
        let normalizedSourceID = work.sourceId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.init(workID: work.id,
                  sourceID: normalizedSourceID,
                  title: work.title,
                  circleID: normalizedCircleID,
                  circleName: circleTitle,
                  tags: tagItems,
                  vas: vaItems,
                  updatedAt: date)
    }
}
