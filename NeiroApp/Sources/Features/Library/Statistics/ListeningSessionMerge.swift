import Foundation

/// 展开卡片中的一次收听；保留真实会话标识，音轨编号仅用于展示。
struct TimelineListeningEntry: Sendable, Equatable, Identifiable {
    let id: String
    let record: ListeningSessionRecord
    let trackNumber: Int
    let hasDuplicateTitle: Bool
    let hasUniqueSessionID: Bool

    var uniqueSessionID: String? {
        guard hasUniqueSessionID else { return nil }
        return TimelineIdentity.validSessionID(record.sessionID)
    }
}

/// 相邻同作品会话的展示快照，原始记录按开始时间升序保留。
struct TimelineListeningSession: Sendable, Equatable, Identifiable {
    /// 使用最早会话标识；活跃会话刷新时保持展开状态。
    let id: String
    let workID: Int
    let workTitle: String
    let circleName: String
    let lastTrackTitle: String
    let coverURL: URL?
    let listenSeconds: Double
    let trackCount: Int
    let sessionCount: Int
    let sessionIDs: [String]
    let startedAt: Date
    let endedAt: Date?
    let completed: Bool
    let sourceID: String
    let statisticalDay: String
    let records: [ListeningSessionRecord]

    var isMerged: Bool { sessionCount > 1 }

    /// 所有原始标识均有效且唯一时才可整组删除，不能静默跳过异常记录。
    var deletableSessionIDs: [String]? {
        guard !sessionIDs.isEmpty,
              sessionIDs.count == sessionCount,
              sessionIDs.allSatisfy({ TimelineIdentity.validSessionID($0) != nil }),
              Set(sessionIDs).count == sessionIDs.count else { return nil }
        return sessionIDs
    }

    var isIndividuallyDeletable: Bool { uniqueSessionID != nil }

    /// 保留单条删除语义；整组操作必须使用完整的 deletableSessionIDs。
    var uniqueSessionID: String? {
        guard let ids = deletableSessionIDs, ids.count == 1 else { return nil }
        return ids[0]
    }

    var entries: [TimelineListeningEntry] {
        let identities = records.enumerated().map { TimelineIdentity.track($0.element, fallbackIndex: $0.offset) }
        let sessionIDCounts = Dictionary(grouping: records, by: \.sessionID).mapValues(\.count)
        var numbers: [TimelineIdentity.Track: Int] = [:]
        var titleIdentities: [String: Set<TimelineIdentity.Track>] = [:]
        for (record, identity) in zip(records, identities) {
            if numbers[identity] == nil { numbers[identity] = numbers.count + 1 }
            titleIdentities[record.trackTitle, default: []].insert(identity)
        }
        var occurrences: [String: Int] = [:]
        return zip(records, identities).map { record, identity in
            let baseID = TimelineIdentity.displayID(record)
            let occurrence = occurrences[baseID, default: 0]
            occurrences[baseID] = occurrence + 1
            return TimelineListeningEntry(
                id: occurrence == 0 ? baseID : "\(baseID)|occurrence:\(occurrence)",
                record: record,
                trackNumber: numbers[identity]!,
                hasDuplicateTitle: (titleIdentities[record.trackTitle]?.count ?? 0) > 1,
                hasUniqueSessionID: sessionIDCounts[record.sessionID] == 1)
        }
    }

    init(id: String, workID: Int, workTitle: String, circleName: String,
         lastTrackTitle: String, coverURL: URL?, listenSeconds: Double,
         trackCount: Int, sessionCount: Int, sessionIDs: [String],
         startedAt: Date, endedAt: Date?, completed: Bool,
         sourceID: String = "", statisticalDay: String = "",
         records: [ListeningSessionRecord] = []) {
        self.id = id
        self.workID = workID
        self.workTitle = workTitle
        self.circleName = circleName
        self.lastTrackTitle = lastTrackTitle
        self.coverURL = coverURL
        self.listenSeconds = listenSeconds
        self.trackCount = trackCount
        self.sessionCount = sessionCount
        self.sessionIDs = sessionIDs
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.completed = completed
        self.sourceID = sourceID
        self.statisticalDay = statisticalDay
        self.records = records
    }
}

enum ListeningSessionMerge {
    /// 同来源、同统计日、同作品的连续记录合并；另一作品会中断分组。
    /// gapTolerance 默认 0 仅合并接续/重叠会话，.infinity 允许同日相邻记录有间隔。
    /// 结果按开始时间降序排列，组内保留每次原始会话，不按标题合并音轨。
    static func mergeAdjacent(
        _ sessions: [ListeningSessionRecord],
        gapTolerance: TimeInterval = 0,
        coverURL provider: ((ListeningSessionRecord) -> URL?)? = nil
    ) -> [TimelineListeningSession] {
        let sorted = sessions.sorted(by: isEarlier)
        var groups: [TimelineListeningSession] = []
        var records: [ListeningSessionRecord] = []
        var groupEnd: Date?

        for record in sorted {
            if let first = records.first {
                let gap = max(0, record.startedAt.timeIntervalSince(groupEnd ?? first.startedAt))
                let sameGroup = first.workID == record.workID
                    && first.sourceID == record.sourceID
                    && !first.statisticalDay.isEmpty
                    && first.statisticalDay == record.statisticalDay
                    && gap <= gapTolerance
                if !sameGroup {
                    groups.append(makeGroup(records, coverURL: provider?(first)))
                    records.removeAll(keepingCapacity: true)
                    groupEnd = nil
                }
            }
            records.append(record)
            groupEnd = max(groupEnd ?? record.startedAt, effectiveEnd(record))
        }
        if let first = records.first {
            groups.append(makeGroup(records, coverURL: provider?(first)))
        }
        return Array(groups.reversed())
    }

    static func single(from record: ListeningSessionRecord, coverURL: URL? = nil) -> TimelineListeningSession {
        makeGroup([record], coverURL: coverURL)
    }

    private static func makeGroup(_ records: [ListeningSessionRecord], coverURL: URL?) -> TimelineListeningSession {
        precondition(!records.isEmpty)
        let first = records[0]
        let last = records[records.count - 1]
        let identities = records.enumerated().map { TimelineIdentity.track($0.element, fallbackIndex: $0.offset) }
        return TimelineListeningSession(
            id: TimelineIdentity.displayID(first),
            workID: first.workID,
            workTitle: last.workTitle,
            circleName: last.circleName,
            lastTrackTitle: last.trackTitle,
            coverURL: coverURL,
            listenSeconds: records.reduce(0) { $0 + safeSeconds($1.listenSeconds) },
            trackCount: Set(identities).count,
            sessionCount: records.count,
            sessionIDs: records.map(\.sessionID),
            startedAt: first.startedAt,
            endedAt: records.map(effectiveEnd).max(),
            completed: records.contains(where: \.completed),
            sourceID: first.sourceID,
            statisticalDay: first.statisticalDay,
            records: records)
    }

    /// 同时开始的不同会话按持久化身份排序，数据库返回顺序变化不会改变卡片身份。
    private static func isEarlier(_ lhs: ListeningSessionRecord, _ rhs: ListeningSessionRecord) -> Bool {
        if lhs.startedAt != rhs.startedAt { return lhs.startedAt < rhs.startedAt }
        return TimelineIdentity.displayID(lhs) < TimelineIdentity.displayID(rhs)
    }

    private static func effectiveEnd(_ record: ListeningSessionRecord) -> Date {
        record.endedAt ?? record.lastActiveAt
    }

    private static func safeSeconds(_ seconds: Double) -> Double {
        seconds.isFinite && seconds > 0 ? seconds : 0
    }
}

/// 音轨身份与会话身份分开：标题相同不代表音轨相同。
private enum TimelineIdentity {
    enum Track: Hashable {
        case hash(String)
        case session(String)
        case unidentified(Int)
    }

    static func validSessionID(_ value: String) -> String? {
        value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : value
    }

    static func track(_ record: ListeningSessionRecord, fallbackIndex: Int) -> Track {
        if let hash = record.trackHash, !hash.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .hash(hash)
        }
        if let id = validSessionID(record.sessionID) { return .session(id) }
        return .unidentified(fallbackIndex)
    }

    static func displayID(_ record: ListeningSessionRecord) -> String {
        if let id = validSessionID(record.sessionID) { return id }
        return "missing|\(record.sourceID)|\(record.workID)|\(record.statisticalDay)|\(record.startedAt.timeIntervalSince1970)|\(record.trackHash ?? "")|\(record.trackTitle)"
    }
}
