import Foundation

/// 表示作品文件树中的文件夹或资源节点，供媒体识别与 URL 构造。
/// 普通元数据容错解码；时长校验和子节点解码错误仍向上传播。
struct TrackNode: Codable, Identifiable, Equatable, Hashable {
    var id: String {
        let key = hash ?? title
        return sourceTrackMount == nil ? key : ExternalSourceIdentity.keyComponent(key)
    }

    let type: NodeType?
    let title: String
    /// 形如 "workId/fileId"，用于构造 stream/download URL。
    let hash: String?
    let work: WorkRef?
    let workTitle: String?
    let mediaStreamUrl: String?
    let mediaDownloadUrl: String?
    let size: Int?
    /// 时长，单位为秒；接受整数或浮点 JSON 数值。
    let duration: Double?
    let children: [TrackNode]?
    /// 外部音源的轨道身份；asmr.one 文件树没有该字段，解码为 nil。
    let sourceTrackMount: SourceTrackMount?
    /// 外源直接返回的修改时间；缺失时不以加载时间或子文件日期替代。
    let sourceModifiedAt: Date?

    enum CodingKeys: String, CodingKey {
        case type, title, hash, work
        case workTitle = "workTitle"
        case mediaStreamUrl = "mediaStreamUrl"
        case mediaDownloadUrl = "mediaDownloadUrl"
        case size, duration, children
        case sourceTrackMount
        case sourceModifiedAt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        type = (try? c.decodeIfPresent(NodeType.self, forKey: .type)) ?? nil
        title = (try? c.decodeIfPresent(String.self, forKey: .title)) ?? ""
        hash = (try? c.decodeIfPresent(String.self, forKey: .hash)) ?? nil
        work = (try? c.decodeIfPresent(WorkRef.self, forKey: .work)) ?? nil
        workTitle = (try? c.decodeIfPresent(String.self, forKey: .workTitle)) ?? nil
        mediaStreamUrl = (try? c.decodeIfPresent(String.self, forKey: .mediaStreamUrl)) ?? nil
        mediaDownloadUrl = (try? c.decodeIfPresent(String.self, forKey: .mediaDownloadUrl)) ?? nil
        size = (try? c.decodeIfPresent(Int.self, forKey: .size)) ?? nil
        duration = try APINumericBounds.optionalNumber(in: c, forKey: .duration)
        children = try c.decodeIfPresent([TrackNode].self, forKey: .children)
        sourceTrackMount = (try? c.decodeIfPresent(SourceTrackMount.self, forKey: .sourceTrackMount)) ?? nil
        sourceModifiedAt = try c.decodeIfPresent(Date.self, forKey: .sourceModifiedAt)
    }

    /// 外源节点的显式构造入口：外站文件树不经 JSON 解码。
    /// `hash` 由调用方写入稳定轨道键，避免 `id` 退化为标题而重复。
    /// 时长沿用与解码一致的数值范围校验，非法值抛错而不是静默丢弃。
    init(type: NodeType?,
         title: String,
         hash: String?,
         work: WorkRef? = nil,
         workTitle: String? = nil,
         mediaStreamUrl: String? = nil,
         mediaDownloadUrl: String? = nil,
         size: Int? = nil,
         duration: Double? = nil,
         children: [TrackNode]? = nil,
         sourceTrackMount: SourceTrackMount? = nil,
         sourceModifiedAt: Date? = nil) throws {
        let validatedDuration = try Self.validateDuration(duration)
        self.type = type
        self.title = title
        self.hash = hash
        self.work = work
        self.workTitle = workTitle
        self.mediaStreamUrl = mediaStreamUrl
        self.mediaDownloadUrl = mediaDownloadUrl
        self.size = size
        self.duration = validatedDuration
        self.children = children
        self.sourceTrackMount = sourceTrackMount
        self.sourceModifiedAt = sourceModifiedAt
    }

    /// 与 `APINumericBounds` 相同的接受范围：有限且落在 0...Int.max 内，否则抛错。
    private static func validateDuration(_ raw: Double?) throws -> Double? {
        guard let raw else { return nil }
        guard raw.isFinite, (0...APINumericBounds.maximumSeconds).contains(raw) else {
            throw DecodingError.dataCorrupted(.init(
                codingPath: [],
                debugDescription: "Numeric value outside supported range"))
        }
        return raw
    }

    /// 未知类型映射为 other，避免新增资源类型导致解码失败。
    enum NodeType: String, Codable {
        case folder, audio, video, text, image
        case other

        init(from decoder: Decoder) throws {
            let raw = try decoder.singleValueContainer().decode(String.self)
            self = NodeType(rawValue: raw.lowercased()) ?? .other
        }
    }

    var isFolder: Bool { type == .folder }
    var isAudio: Bool { type == .audio }
    var isText: Bool { type == .text }
    var isImage: Bool { type == .image }

    /// 用文件树下标定位目录，避免目录或资源重名时依赖 hash/title 误认位置。
    static func nodes(at directoryPath: [Int], in tree: [TrackNode]) -> [TrackNode]? {
        var siblings = tree
        for index in directoryPath {
            guard siblings.indices.contains(index), siblings[index].isFolder else { return nil }
            siblings = siblings[index].children ?? []
        }
        return siblings
    }

    static func node(at path: [Int], in tree: [TrackNode]) -> TrackNode? {
        guard let index = path.last,
              let siblings = nodes(at: Array(path.dropLast()), in: tree),
              siblings.indices.contains(index) else { return nil }
        return siblings[index]
    }

    /// 刷新后逐层重定位原目录；删除或身份不唯一时回到根目录，不复用碰巧有效的旧下标。
    static func rebasedDirectoryPath(_ path: [Int], from oldTree: [TrackNode], in newTree: [TrackNode]) -> [Int] {
        var oldSiblings = oldTree
        var newSiblings = newTree
        var rebased: [Int] = []
        for index in path {
            guard oldSiblings.indices.contains(index), oldSiblings[index].isFolder else { return [] }
            let original = oldSiblings[index]
            let matches = newSiblings.indices.filter { candidate in
                let folder = newSiblings[candidate]
                guard folder.isFolder else { return false }
                if let mount = original.sourceTrackMount {
                    return folder.sourceTrackMount == mount
                }
                guard folder.sourceTrackMount == nil else { return false }
                if let hash = original.hash, !hash.isEmpty { return folder.hash == hash }
                return folder.title == original.title
            }
            guard matches.count == 1, let newIndex = matches.first else { return [] }
            rebased.append(newIndex)
            oldSiblings = original.children ?? []
            newSiblings = newSiblings[newIndex].children ?? []
        }
        return rebased
    }

    var fileExtension: String {
        URL(fileURLWithPath: title).pathExtension.lowercased()
    }

    var isSubtitleFile: Bool {
        ["lrc", "vtt", "srt"].contains(fileExtension)
    }

    var isTextFile: Bool {
        type == .text || ["txt", "lrc", "vtt", "srt"].contains(fileExtension)
    }

    var isVideoFile: Bool {
        type == .video || ["mp4", "m4v", "mov", "webm"].contains(fileExtension)
    }

    var isImageFile: Bool {
        type == .image || ["jpg", "jpeg", "png", "gif", "webp", "bmp"].contains(fileExtension)
    }

    /// 按深度优先顺序收集音频节点，跳过未知类型。
    func flattenAudio() -> [TrackNode] {
        guard let type else { return [] }
        switch type {
        case .audio:
            return [self]
        case .folder:
            return children?.flatMap { $0.flattenAudio() } ?? []
        default:
            return []
        }
    }

    /// 子树内是否存在音频节点；空文件夹与未知类型均为 false。
    var containsAudio: Bool {
        guard let type else { return false }
        switch type {
        case .audio:
            return true
        case .folder:
            return children?.contains { $0.containsAudio } ?? false
        default:
            return false
        }
    }

    /// 子树内是否存在可缓存的音频节点：音频且 hash 非空。
    var containsSelectableAudio: Bool {
        guard let type else { return false }
        switch type {
        case .audio:
            guard let hash, !hash.isEmpty else { return false }
            return true
        case .folder:
            return children?.contains { $0.containsSelectableAudio } ?? false
        default:
            return false
        }
    }

    /// 按深度优先顺序收集所有非文件夹节点，包括未知类型。
    func flattenLeaves() -> [TrackNode] {
        if isFolder {
            return children?.flatMap { $0.flattenLeaves() } ?? []
        }
        return [self]
    }
}

/// 文件节点中的作品引用；各字段独立容错解码。
struct WorkRef: Codable, Equatable, Hashable {
    let id: Int?
    let sourceId: String?
    let sourceType: String?

    enum CodingKeys: String, CodingKey {
        case id
        case sourceId = "source_id"
        case sourceType = "source_type"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decodeIfPresent(Int.self, forKey: .id)) ?? nil
        sourceId = (try? c.decodeIfPresent(String.self, forKey: .sourceId)) ?? nil
        sourceType = (try? c.decodeIfPresent(String.self, forKey: .sourceType)) ?? nil
    }
}
