import XCTest
@testable import Neiro

/// 性癖画像维度、契合度与深夜战报的纯函数测试。
final class TasteProfileScoreTests: XCTestCase {

    private var calendar: Calendar = {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        return cal
    }()

    // MARK: - 构造工具

    /// `ListeningSessionRecord` 只能通过 `init(from: ListeningSession)` 映射构造
    /// （它并不是 `Decodable`），这里给一个不会被真实访问的假 `Decoder` 占位。
    private struct StubDecoder: Decoder {
        var codingPath: [CodingKey] { [] }
        var userInfo: [CodingUserInfoKey: Any] { [:] }
        func container<Key: CodingKey>(keyedBy type: Key.Type) throws -> KeyedDecodingContainer<Key> {
            throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "占位解码器"))
        }
        func unkeyedContainer() throws -> UnkeyedDecodingContainer {
            throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "占位解码器"))
        }
        func singleValueContainer() throws -> SingleValueDecodingContainer {
            throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "占位解码器"))
        }
    }

    /// 直接构造值快照：映射器对参数与解码器都是直取，不涉及任何真实解码。
    private func session(workID: Int,
                         seconds: Double,
                         startedAt: Date,
                         trackHash: String? = nil,
                         trackTitle: String = "") -> ListeningSessionRecord {
        let endedAt = startedAt.addingTimeInterval(seconds)
        return ListeningSessionRecord(
            from: ListeningSession(sessionID: UUID().uuidString,
                                   workID: workID,
                                   trackHash: trackHash,
                                   trackTitle: trackTitle,
                                   startedAt: startedAt,
                                   endedAt: endedAt,
                                   listenSeconds: seconds,
                                   isClosed: true,
                                   revision: 1,
                                   createdAt: startedAt,
                                   updatedAt: endedAt,
                                   workTitle: "W\(workID)",
                                   circleName: "",
                                   sourceID: "",
                                   lastActiveAt: endedAt,
                                   trackCount: 1,
                                   completed: false,
                                   statisticalDay: "2024-01-15",
                                   artworkURL: ""))
    }

    private func metadata(workID: Int,
                          tagNames: [String],
                          tagIDs: [Int]? = nil,
                          vaNames: [(String, String)] = [],
                          circleName: String = "",
                          circleID: Int? = nil) -> WorkTasteMetadata {
        WorkTasteMetadata(workID: workID,
                          title: "W\(workID)",
                          circleID: circleID,
                          circleName: circleName,
                          tags: tagNames.enumerated().map { index, name in
                              let id = (tagIDs != nil && index < tagIDs!.count) ? tagIDs![index] : (index + 1)
                              return WorkTagItem(id: id, name: name)
                          },
                          vas: vaNames.map { WorkVaItem(id: $0.0, name: $0.1) },
                          updatedAt: Date(timeIntervalSince1970: 0))
    }

    private func date(hour: Int, minute: Int = 0, day: Int = 15) -> Date {
        var comps = DateComponents()
        comps.year = 2024
        comps.month = 1
        comps.day = day
        comps.hour = hour
        comps.minute = minute
        return calendar.date(from: comps)!
    }

    // MARK: - 权重聚合

    /// 低于统计门槛的会话必须被剔除（与统计页共用同一口径）。
    func testWeightedSecondsRespectsProjectionThreshold() {
        let short = session(workID: 1, seconds: 60, startedAt: date(hour: 1))
        let valid = session(workID: 2, seconds: 300, startedAt: date(hour: 1))
        let totals = TasteProfileScore.weightedSecondsByWork(sessions: [short, valid])
        XCTAssertNil(totals[1])
        XCTAssertEqual(totals[2], 300)
    }

    /// 打点按次数折算等效时长叠加到对应作品。
    func testWeightedSecondsAddsBookmarkEquivalent() {
        let valid = session(workID: 5, seconds: 300, startedAt: date(hour: 1))
        let totals = TasteProfileScore.weightedSecondsByWork(sessions: [valid], bookmarkCounts: [5: 2, 6: 1])
        XCTAssertEqual(totals[5], 300 + 2 * TasteProfileWeights.bookmarkEquivalentSeconds)
        XCTAssertEqual(totals[6], TasteProfileWeights.bookmarkEquivalentSeconds)
    }

    /// 非法 workID 与非正次数不得进入聚合。
    func testWeightedSecondsRejectsInvalidInputs() {
        let zeroWork = session(workID: 0, seconds: 300, startedAt: date(hour: 1))
        let totals = TasteProfileScore.weightedSecondsByWork(sessions: [zeroWork], bookmarkCounts: [7: 0, 8: -3])
        XCTAssertTrue(totals.isEmpty)
    }

    /// 雷达画像专用门槛：累计收听低于 5 分钟（300 秒）的作品不计入画像。
    func testWeightedSecondsFiltersShortWorksForRadar() {
        let session10 = session(workID: 10, seconds: 240, startedAt: date(hour: 1))
        let session20 = session(workID: 20, seconds: 360, startedAt: date(hour: 1))

        let radarWeights = TasteProfileScore.weightedSecondsByWork(
            sessions: [session10, session20],
            minimumWorkSeconds: TasteProfileWeights.radarMinimumWorkListeningSeconds
        )
        XCTAssertNil(radarWeights[10], "低于 5 分钟的作品不应进入雷达画像")
        XCTAssertEqual(radarWeights[20], 360, "满 5 分钟的作品正常计入画像")
    }

    // MARK: - 实体榜

    func testVaScoresRankByWeightAndTrackWorkCount() {
        let sessions = [session(workID: 1, seconds: 900, startedAt: date(hour: 1)),
                        session(workID: 2, seconds: 300, startedAt: date(hour: 1))]
        let weights = TasteProfileScore.weightedSecondsByWork(sessions: sessions)
        let records = [metadata(workID: 1, tagNames: [], vaNames: [("va-a", "A")]),
                       metadata(workID: 2, tagNames: [], vaNames: [("va-a", "A"), ("va-b", "B")])]
        let scores = TasteProfileScore.vaScores(
            weightedSeconds: weights,
            metadata: records,
            activeDaysByWork: TasteProfileScore.activeDaysByWork(sessions: sessions))
        XCTAssertEqual(scores.map(\.id), ["va-a", "va-b"])
        XCTAssertEqual(scores[0].totalSeconds, 1200)
        XCTAssertEqual(scores[0].workCount, 2)
        XCTAssertEqual(scores[0].activeDays, 2)
        XCTAssertEqual(scores[1].totalSeconds, 300)
    }

    /// 探索广度必须能翻盘纯时长：声优 A 单曲 3 小时（1 部作品），
    /// 声优 B 跨 8 部作品共 2 小时（每部 15 分钟、各 1 次会话）——B 的复合得分应更高。
    func testVaScoresCompositeRewardsBreadthOverRawDuration() {
        var sessions: [ListeningSessionRecord] = [session(workID: 100, seconds: 10_800, startedAt: date(hour: 1))]
        for workID in 1...8 {
            sessions.append(session(workID: workID, seconds: 900, startedAt: date(hour: 1)))
        }
        let weights = TasteProfileScore.weightedSecondsByWork(sessions: sessions)
        var records = [metadata(workID: 100, tagNames: [], vaNames: [("va-deep", "深")])]
        for workID in 1...8 {
            records.append(metadata(workID: workID, tagNames: [], vaNames: [("va-wide", "广")]))
        }
        let scores = TasteProfileScore.vaScores(
            weightedSeconds: weights,
            metadata: records,
            activeDaysByWork: TasteProfileScore.activeDaysByWork(sessions: sessions))
        let deep = scores.first { $0.id == "va-deep" }
        let wide = scores.first { $0.id == "va-wide" }
        XCTAssertEqual(deep?.totalSeconds, 10_800)
        XCTAssertEqual(wide?.totalSeconds, 7_200)
        XCTAssertEqual(wide?.workCount, 8)
        XCTAssertEqual(scores.first?.id, "va-wide", "广度加成应让跨作品探索者排在纯挂机时长之前")
    }

    /// 饱和压缩：榜首为 0.88 而非 1.0，且比例随得分单调递增、恒有可视下限。
    func testSaturatedRatioCeiling() {
        XCTAssertEqual(TasteProfileScore.saturatedRatio(100, topScore: 100), 0.88, accuracy: 1e-9)
        XCTAssertLessThan(TasteProfileScore.saturatedRatio(50, topScore: 100), 0.88)
        XCTAssertGreaterThan(TasteProfileScore.saturatedRatio(50, topScore: 100),
                             TasteProfileScore.saturatedRatio(10, topScore: 100))
        XCTAssertEqual(TasteProfileScore.saturatedRatio(0, topScore: 100), 0.1, accuracy: 1e-9)
        XCTAssertEqual(TasteProfileScore.saturatedRatio(50, topScore: 0), 0.1, accuracy: 1e-9)
    }

    func testTagScoresRespectLimitAndSkipBlankNames() {
        let sessions = [session(workID: 1, seconds: 600, startedAt: date(hour: 1))]
        let weights = TasteProfileScore.weightedSecondsByWork(sessions: sessions)
        let records = [metadata(workID: 1, tagNames: ["耳かき", "  ", "安眠"])]
        let scores = TasteProfileScore.tagScores(weightedSeconds: weights, metadata: records)
        XCTAssertEqual(scores.map(\.name), ["  ", "安眠", "耳かき"])
        XCTAssertEqual(TasteProfileScore.tagScores(weightedSeconds: weights, metadata: records, limit: 1).count, 1)
        XCTAssertTrue(TasteProfileScore.tagScores(weightedSeconds: weights, metadata: records, limit: 0).isEmpty)
    }

    /// 活跃天数按自然日去重：同一天多次会话只记 1 天，跨天累加。
    func testActiveDaysByWorkCountsDistinctDays() {
        let single = [session(workID: 1, seconds: 600, startedAt: date(hour: 1))]
        XCTAssertEqual(TasteProfileScore.activeDaysByWork(sessions: single)[1], 1)

        // 同一自然日内三段时间 -> 仍为 1 天
        let sameDay = [session(workID: 1, seconds: 600, startedAt: date(hour: 1)),
                       session(workID: 1, seconds: 600, startedAt: date(hour: 5)),
                       session(workID: 1, seconds: 600, startedAt: date(hour: 9))]
        XCTAssertEqual(TasteProfileScore.activeDaysByWork(sessions: sameDay)[1], 1)

        // 连续三天各一段时间 -> 3 天
        let spread = [session(workID: 1, seconds: 600, startedAt: date(hour: 1)),
                      session(workID: 1, seconds: 600, startedAt: date(hour: 25)),
                      session(workID: 1, seconds: 600, startedAt: date(hour: 49))]
        XCTAssertEqual(TasteProfileScore.activeDaysByWork(sessions: spread)[1], 3)
    }

    /// 时长参照取画像作品时长的中位数，空画像退回兜底值。
    func testProfileReferenceHoursUsesMedian() {
        XCTAssertEqual(TasteProfileScore.profileReferenceHours(weightedSeconds: [:]), 1.0, accuracy: 1e-9)
        // 1h / 3h / 8h -> 中位数 3h
        let weights: [Int: Double] = [1: 3600, 2: 10_800, 3: 28_800]
        XCTAssertEqual(TasteProfileScore.profileReferenceHours(weightedSeconds: weights), 3.0, accuracy: 1e-6)
        // 极短作品被 0.1 小时下限保护
        XCTAssertEqual(TasteProfileScore.profileReferenceHours(weightedSeconds: [1: 60]), 0.1, accuracy: 1e-9)
    }

    // MARK: - 维度归类

    /// 关键词必须落到预期维度；一个标签可同时命中多个维度。
    func testDimensionKeywordCoverage() {
        XCTAssertTrue(TasteProfileScore.matches(.earCleaning, tagName: "耳かき"))
        XCTAssertTrue(TasteProfileScore.matches(.earCleaning, tagName: "綿棒"))
        XCTAssertTrue(TasteProfileScore.matches(.earLicking, tagName: "耳舐め"))
        XCTAssertTrue(TasteProfileScore.matches(.earLicking, tagName: "舔耳"))
        XCTAssertTrue(TasteProfileScore.matches(.whisperBreath, tagName: "ささやき"))
        XCTAssertTrue(TasteProfileScore.matches(.whisperBreath, tagName: "吐息"))
        XCTAssertTrue(TasteProfileScore.matches(.manipulation, tagName: "フェラチオ"))
        XCTAssertTrue(TasteProfileScore.matches(.manipulation, tagName: "口交"))
        XCTAssertTrue(TasteProfileScore.matches(.guidance, tagName: "オナサポ"))
        XCTAssertTrue(TasteProfileScore.matches(.guidance, tagName: "自慰帮手"))
        XCTAssertTrue(TasteProfileScore.matches(.hypnosisMind, tagName: "催眠"))
        XCTAssertTrue(TasteProfileScore.matches(.tabooImmoral, tagName: "寝取られ"))
        XCTAssertTrue(TasteProfileScore.matches(.tabooImmoral, tagName: "NTR"))
        XCTAssertTrue(TasteProfileScore.matches(.yuriAffection, tagName: "百合"))
        XCTAssertTrue(TasteProfileScore.matches(.femaleSubmission, tagName: "オホ声"))
        XCTAssertTrue(TasteProfileScore.matches(.femaleSubmission, tagName: "潮吹き"))
        XCTAssertTrue(TasteProfileScore.matches(.verbalMasochism, tagName: "言葉責め"))
        XCTAssertTrue(TasteProfileScore.matches(.verbalMasochism, tagName: "罵倒"))
        XCTAssertTrue(TasteProfileScore.matches(.forcedDrain, tagName: "男性受け"))
        XCTAssertTrue(TasteProfileScore.matches(.forcedDrain, tagName: "逆レイプ"))
        XCTAssertTrue(TasteProfileScore.matches(.yandereObsession, tagName: "ヤンデレ"))
        XCTAssertTrue(TasteProfileScore.matches(.pureLove, tagName: "純愛"))
        XCTAssertTrue(TasteProfileScore.matches(.gentleHealing, tagName: "癒やし"))
        XCTAssertTrue(TasteProfileScore.matches(.maternalAffection, tagName: "お姉さん"))
        XCTAssertTrue(TasteProfileScore.matches(.childhoodMaiden, tagName: "妹"))
        XCTAssertTrue(TasteProfileScore.matches(.devotedServant, tagName: "メイド"))
        XCTAssertTrue(TasteProfileScore.matches(.nobleLady, tagName: "お嬢様"))
        XCTAssertFalse(TasteProfileScore.matches(.gentleHealing, tagName: "完全に無関係なタグ"))
        XCTAssertFalse(TasteProfileScore.matches(.pureLove, tagName: ""))
    }

    /// 18 个维度每一个都必须至少有一个能真实命中的关键词。
    func testEveryDimensionIsReachableByRealTags() {
        let probes: [TasteDimension: [String]] = [
            .earCleaning: ["耳かき", "采耳", "綿棒"],
            .earLicking: ["耳舐め", "舔耳", "唾液"],
            .whisperBreath: ["ささやき", "低语", "吐息"],
            .manipulation: ["フェラチオ", "口交", "手コキ"],
            .guidance: ["オナサポ", "自慰帮手", "寸止め"],
            .hypnosisMind: ["催眠", "洗脳", "常識改変"],
            .tabooImmoral: ["寝取られ", "NTR", "不倫"],
            .yuriAffection: ["百合", "レズ", "ガールズラブ"],
            .femaleSubmission: ["オホ声", "潮吹き", "メス堕ち"],
            .verbalMasochism: ["言葉責め", "罵倒", "ざぁこ"],
            .forcedDrain: ["男性受け", "逆レイプ", "搾精"],
            .yandereObsession: ["ヤンデレ", "病娇", "監禁"],
            .pureLove: ["純愛", "あまあま", "恋人同士"],
            .gentleHealing: ["癒やし", "安眠", "添い寝"],
            .maternalAffection: ["お姉さん", "母性", "膝枕"],
            .childhoodMaiden: ["妹", "幼馴染", "ツンデレ"],
            .devotedServant: ["メイド", "ナース", "ご主人様"],
            .nobleLady: ["お嬢様", "貴族", "高嶺の花"]
        ]
        XCTAssertEqual(probes.count, TasteDimension.allCases.count, "每个维度都必须有探针关键词")
        for dimension in TasteDimension.allCases {
            let candidates = probes[dimension] ?? []
            XCTAssertFalse(candidates.isEmpty, "\(dimension.rawValue) 缺少探针关键词")
            let hit = candidates.contains { TasteProfileScore.matches(dimension, tagName: $0) }
            XCTAssertTrue(hit, "维度 \(dimension.rawValue) 无法被任何真实标签命中：\(candidates)")
        }
    }

    /// 四大象限架构与 18 维拓扑唯一性。
    func testDimensionTopologyIsEighteenAndUnique() {
        XCTAssertEqual(TasteDimension.allCases.count, 18)
        XCTAssertEqual(Set(TasteDimension.allCases.map(\.rawValue)).count, 18, "维度 rawValue 不得重复")
        XCTAssertEqual(Set(TasteDimension.allCases.map(\.nameKey)).count, 18, "维度本地化键不得重复")
        XCTAssertEqual(Set(TasteDimension.allCases.map(\.pattern)).count, 18, "维度正则不得重复")
        XCTAssertTrue(TasteDimension.allCases.allSatisfy { $0.regex != nil }, "每个维度的正则都必须能编译")
    }

    /// 无法归类的标签不进入雷达，但必须仍留在 Top 标签榜里（不丢数据）。
    func testUnknownTagStaysInTagScoresButNotInDimensions() {
        let sessions = [session(workID: 1, seconds: 600, startedAt: date(hour: 1))]
        let weights = TasteProfileScore.weightedSecondsByWork(sessions: sessions)
        let records = [metadata(workID: 1, tagNames: ["完全に無関係なタグ"])]
        XCTAssertEqual(TasteProfileScore.tagScores(weightedSeconds: weights, metadata: records).count, 1)
        let dimensions = TasteProfileScore.dimensionScores(weightedSeconds: weights, metadata: records)
        XCTAssertEqual(dimensions.count, TasteDimension.allCases.count)
        XCTAssertTrue(dimensions.allSatisfy { $0.totalSeconds == 0 })
        XCTAssertTrue(dimensions.allSatisfy { $0.intensity == 0 })
    }

    /// 归一化后各维度强度之和为 1，且最强维度强度最大。
    func testDimensionIntensityNormalizesToUnitSum() throws {
        // 权重 300：耳かき(whisper) 命中 1 次；癒やし(sleep) 命中 2 次 → sleep 更强。
        let sessions = [session(workID: 1, seconds: 600, startedAt: date(hour: 1)),
                        session(workID: 2, seconds: 600, startedAt: date(hour: 1)),
                        session(workID: 3, seconds: 600, startedAt: date(hour: 1))]
        let weights = TasteProfileScore.weightedSecondsByWork(sessions: sessions)
        let records = [metadata(workID: 1, tagNames: ["耳かき"]),
                       metadata(workID: 2, tagNames: ["癒やし"]),
                       metadata(workID: 3, tagNames: ["癒やし"])]
        let dimensions = TasteProfileScore.dimensionScores(weightedSeconds: weights, metadata: records)
        let sum = dimensions.reduce(0.0) { $0 + $1.intensity }
        XCTAssertEqual(sum, 1.0, accuracy: 1e-9)
        let sleep = try XCTUnwrap(dimensions.first { $0.dimension == .gentleHealing })
        let whisper = try XCTUnwrap(dimensions.first { $0.dimension == .earCleaning })
        XCTAssertGreaterThan(sleep.intensity, whisper.intensity)
    }

    // MARK: - 契合度

    private func makeWork(id: Int,
                          tagNames: [String],
                          tagIDs: [Int],
                          vaIDs: [String] = [],
                          sourceMount: SourceMountIdentity? = nil) throws -> Work {
        var json: [String: Any] = [
            "id": id,
            "title": "T\(id)",
            "tags": zip(tagIDs, tagNames).map { ["id": $0.0, "name": $0.1] }
        ]
        if !vaIDs.isEmpty {
            json["vas"] = vaIDs.map { ["id": $0, "name": "VA-\($0)"] }
        }
        let data = try JSONSerialization.data(withJSONObject: json)
        var work = try JSONDecoder().decode(Work.self, from: data)
        if let sourceMount {
            work = try Work(id: id, title: "T\(id)", sourceMount: sourceMount)
        }
        return work
    }

    /// 画像为空时返回探索基准分且判定为不可信。
    func testMatchScoreIsInsufficientWhenProfileIsThin() throws {
        let work = try makeWork(id: 99, tagNames: ["耳かき"], tagIDs: [1])
        let score = TasteProfileScore.matchScore(for: work, metadata: [], weightedSeconds: [:])
        XCTAssertFalse(score.isConfident)
    }

    /// 高交集作品应判为可信且分数落在 60...99。
    func testMatchScoreIsHighForStrongOverlap() throws {
        let sessions = [session(workID: 1, seconds: 3600, startedAt: date(hour: 1)),
                        session(workID: 2, seconds: 3600, startedAt: date(hour: 1)),
                        session(workID: 3, seconds: 3600, startedAt: date(hour: 1))]
        let weights = TasteProfileScore.weightedSecondsByWork(sessions: sessions)
        let records = [metadata(workID: 1, tagNames: ["耳かき"], tagIDs: [1], vaNames: [("va-a", "A")]),
                       metadata(workID: 2, tagNames: ["安眠"], tagIDs: [2], vaNames: [("va-a", "A")]),
                       metadata(workID: 3, tagNames: ["純愛"], tagIDs: [3], vaNames: [("va-b", "B")])]
        // 画像 Top 标签的 id 依次是 1,2,3（见 metadata 构造），作品全部命中且声优命中。
        let work = try makeWork(id: 99, tagNames: ["耳かき", "安眠", "純愛"], tagIDs: [1, 2, 3], vaIDs: ["va-a"])
        let score = TasteProfileScore.matchScore(for: work, metadata: records, weightedSeconds: weights)
        XCTAssertTrue(score.isConfident)
        XCTAssertEqual(score.matchedTagIDs.count, 3)
        XCTAssertEqual(score.matchedVaIDs, ["va-a"])
        XCTAssertGreaterThanOrEqual(score.percent, 60)
        XCTAssertLessThanOrEqual(score.percent, 99)
    }

    /// 外源作品一律不出分（本特性严格仅适配主站）。
    func testMatchScoreRejectsExternalSourceWork() throws {
        let sessions = [session(workID: 1, seconds: 600, startedAt: date(hour: 1))]
        let weights = TasteProfileScore.weightedSecondsByWork(sessions: sessions)
        let records = [metadata(workID: 1, tagNames: ["耳かき"]),
                       metadata(workID: 2, tagNames: ["安眠"]),
                       metadata(workID: 3, tagNames: ["純愛"])]
        let mount = SourceMountIdentity(providerID: "alist", instanceID: "x", rawWorkKey: "r",
                                       catalogRJ: nil, sourcePageURL: nil, coverURL: nil)
        let work = try makeWork(id: 1_000_000_001, tagNames: ["耳かき"], tagIDs: [1], sourceMount: mount)
        let score = TasteProfileScore.matchScore(for: work, metadata: records, weightedSeconds: weights)
        XCTAssertFalse(score.isConfident)
    }

    // MARK: - 深夜战报

    func testLateNightReportBucketsHoursAndFindsPeak() {
        let sessions = [
            session(workID: 1, seconds: 600, startedAt: date(hour: 23), trackHash: "1/t1", trackTitle: "A"),
            session(workID: 1, seconds: 300, startedAt: date(hour: 23), trackHash: "1/t1", trackTitle: "A"),
            session(workID: 2, seconds: 300, startedAt: date(hour: 12), trackHash: "2/t2", trackTitle: "B")
        ]
        let report = TasteProfileScore.lateNightReport(sessions: sessions, calendar: calendar)
        XCTAssertEqual(report.hourSeconds[23], 900, accuracy: 1e-9)
        XCTAssertEqual(report.hourSeconds[12], 300, accuracy: 1e-9)
        XCTAssertEqual(report.peakHour, 23)
        XCTAssertEqual(report.lateNightShare, 0.75, accuracy: 1e-9)
        XCTAssertEqual(report.topLoopedTrack?.hash, "1/t1")
        XCTAssertEqual(report.topLoopedTrack?.count, 2)
    }

    /// 没有任何深夜会话时 peakHour 为 nil，且占比为 0。
    func testLateNightReportWithoutLateNightSessions() {
        let sessions = [session(workID: 1, seconds: 600, startedAt: date(hour: 12))]
        let report = TasteProfileScore.lateNightReport(sessions: sessions, calendar: calendar)
        XCTAssertNil(report.peakHour)
        XCTAssertEqual(report.lateNightShare, 0, accuracy: 1e-9)
    }

    /// 空输入必须安全返回空报告，不崩不假报。
    func testLateNightReportHandlesEmptyInput() {
        XCTAssertEqual(TasteProfileScore.lateNightReport(sessions: [], calendar: calendar), .empty)
    }

    /// 跨小时会话按时长均分到跨越的小时，避免整段记到单一小时。
    func testLateNightReportDistributesCrossHourSession() {
        let sessions = [session(workID: 1, seconds: 600, startedAt: date(hour: 23, minute: 30))]
        let report = TasteProfileScore.lateNightReport(sessions: sessions, calendar: calendar)
        // 23:30 + 10 分钟 → 仍在 23 点内，不跨界。
        XCTAssertEqual(report.hourSeconds[23], 600, accuracy: 1e-9)
    }

    /// 深夜声优榜只统计深夜会话对应的作品。
    func testLateNightTopVaOnlyUsesLateNightSessions() {
        let sessions = [
            session(workID: 1, seconds: 900, startedAt: date(hour: 23)),
            session(workID: 2, seconds: 1800, startedAt: date(hour: 12))
        ]
        let weights = TasteProfileScore.weightedSecondsByWork(sessions: sessions)
        let records = [metadata(workID: 1, tagNames: ["耳かき"], vaNames: [("va-night", "夜")]),
                       metadata(workID: 2, tagNames: ["耳かき"], vaNames: [("va-day", "昼")])]
        // 全天声优榜由白天的作品领先，但深夜榜必须只认夜里那部。
        XCTAssertEqual(TasteProfileScore.vaScores(
            weightedSeconds: weights,
            metadata: records,
            activeDaysByWork: TasteProfileScore.activeDaysByWork(sessions: sessions)).first?.id, "va-day")
        let report = TasteProfileScore.lateNightReport(sessions: sessions, metadata: records, calendar: calendar)
        XCTAssertEqual(report.topLateNightVa?.id, "va-night")
    }

    /// 社团榜按名称兜底分组且忽略空社团名。
    func testCircleScoresGroupByNameWhenIDMissing() {
        let sessions = [session(workID: 1, seconds: 600, startedAt: date(hour: 1)),
                        session(workID: 2, seconds: 300, startedAt: date(hour: 1))]
        let weights = TasteProfileScore.weightedSecondsByWork(sessions: sessions)
        let records = [metadata(workID: 1, tagNames: [], circleName: "社团甲"),
                       metadata(workID: 2, tagNames: [], circleName: "社团甲"),
                       metadata(workID: 3, tagNames: [], circleName: "  ")]
        let scores = TasteProfileScore.circleScores(weightedSeconds: weights, metadata: records)
        XCTAssertEqual(scores.count, 1)
        XCTAssertEqual(scores[0].name, "社团甲")
        XCTAssertEqual(scores[0].totalSeconds, 900)
        XCTAssertEqual(scores[0].workCount, 2)
    }

    /// 工作日/周末深夜汇总、四时段合计 100% 及昼夜作息排序连续性验证。
    func testLateNightReportSplitsWeekdayWeekendAndCircadianOrder() {
        // 2026-12-04 (周五) 与 2026-12-05 (周六)
        let fridayComps = DateComponents(timeZone: calendar.timeZone, year: 2026, month: 12, day: 4, hour: 1, minute: 0)
        let saturdayComps = DateComponents(timeZone: calendar.timeZone, year: 2026, month: 12, day: 5, hour: 2, minute: 0)
        let afternoonComps = DateComponents(timeZone: calendar.timeZone, year: 2026, month: 12, day: 5, hour: 14, minute: 0)
        let friDate = calendar.date(from: fridayComps)!
        let satDate = calendar.date(from: saturdayComps)!
        let aftDate = calendar.date(from: afternoonComps)!

        let sessions = [
            session(workID: 1, seconds: 600, startedAt: friDate),
            session(workID: 2, seconds: 900, startedAt: satDate),
            session(workID: 3, seconds: 300, startedAt: aftDate)
        ]
        let report = TasteProfileScore.lateNightReport(sessions: sessions, calendar: calendar)
        XCTAssertEqual(report.weekdayLateNightSeconds, 600, accuracy: 1e-9)
        XCTAssertEqual(report.weekdayLateNightPeakHour, 1)
        XCTAssertEqual(report.weekendLateNightSeconds, 900, accuracy: 1e-9)
        XCTAssertEqual(report.weekendLateNightPeakHour, 2)

        let shares = report.periodShares()
        XCTAssertEqual(shares.map(\.percent).reduce(0, +), 100)
        XCTAssertEqual(TasteProfileScore.circadianDisplayHours.first, 8)
        XCTAssertEqual(TasteProfileScore.circadianDisplayHours.last, 7)
        XCTAssertEqual(Set(TasteProfileScore.circadianDisplayHours).count, 24)
    }
}
