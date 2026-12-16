import XCTest
@testable import Neiro

final class SeriesTimelineExtractorTests: XCTestCase {

    private var previousLanguageValue: Any?

    override func setUp() {
        super.setUp()
        previousLanguageValue = UserDefaults.standard.object(forKey: LanguagePreference.storageKey)
        UserDefaults.standard.set("zh-Hans", forKey: LanguagePreference.storageKey)
    }

    override func tearDown() {
        if let previousLanguageValue {
            UserDefaults.standard.set(previousLanguageValue, forKey: LanguagePreference.storageKey)
        } else {
            UserDefaults.standard.removeObject(forKey: LanguagePreference.storageKey)
        }
        previousLanguageValue = nil
        super.tearDown()
    }

    func testUserProvidedDownerSeriesExtraction() throws {
        let work1 = try makeWork(
            id: 101,
            sourceID: "RJ000101",
            title: "ダウナー系クラスメイトとどこでもハメまくり! ～デート編～",
            release: "2023-01-15"
        )
        let work2 = try makeWork(
            id: 102,
            sourceID: "RJ000102",
            title: "ダウナー系クラスメイトとどこでもハメまくり! ～密着セックス編～",
            release: "2023-04-20"
        )
        let work3 = try makeWork(
            id: 103,
            sourceID: "RJ000103",
            title: "【10/22まで！購入特典EXトラック付き！】ダウナー系クラスメイトとどこでもハメまくり! 6",
            release: "2024-05-10"
        )

        let circleWorks = [work1, work2, work3]

        // 以 work3 为当前作品进行提取
        let result = SeriesTimelineExtractor.extract(currentWork: work3, circleWorks: circleWorks)

        XCTAssertNotNil(result, "三部作品应成功聚类为一个系列")
        guard let group = result else { return }

        XCTAssertEqual(group.totalCount, 3)
        // 验证主词干
        XCTAssertTrue(group.seriesStem.contains("ダウナー系クラスメイトとどこでもハメまくり"))

        // 验证排序：正传第 6 部有卷号排前，其余两部篇章排后
        let items = group.items
        let item6 = items.first { $0.id == 103 }
        XCTAssertNotNil(item6)
        XCTAssertTrue(item6!.isCurrent)
        XCTAssertEqual(item6!.volumeNumber, 6)
        XCTAssertTrue(item6!.badgeText.contains("+EX"))

        let itemDate = items.first { $0.id == 101 }
        XCTAssertNotNil(itemDate)
        XCTAssertEqual(itemDate!.badgeText, "第 1 作", "首部作品按发售时间排在第 1 位")
    }

    func testBilingualMergingDefaultsToChineseWork() throws {
        let jaWork = try makeWork(
            id: 201,
            sourceID: "RJ01697219",
            title: "被調教成了高潮時會喊「最喜歡了」的清純溺愛女僕小姐-莉莉卡 Vol.1",
            release: "2022-05-01"
        )
        let zhWork = try makeWork(
            id: 202,
            sourceID: "RJ01697219_zh",
            title: "【简体中文版】被调教成了高潮时会喊「最喜欢了」的清纯溺爱女仆小姐-莉莉卡 Vol.1",
            release: "2022-06-01"
        )
        let vol2Work = try makeWork(
            id: 203,
            sourceID: "RJ01697220",
            title: "被調教成了高潮時會喊「最喜歡了」的清純溺愛女僕小姐-莉莉卡 Vol.2",
            release: "2022-09-01"
        )

        let result = SeriesTimelineExtractor.extract(currentWork: jaWork, circleWorks: [jaWork, zhWork, vol2Work])

        XCTAssertNotNil(result)
        guard let group = result else { return }

        // Vol.1 的日文与中文应合流为 1 部，加 Vol.2 共 2 部
        XCTAssertEqual(group.totalCount, 2)

        let first = group.items[0]
        XCTAssertEqual(first.volumeNumber, 1)
        XCTAssertTrue(first.isBilingual)
        // 核心契约：双语合流默认展示与跳转中文版
        XCTAssertEqual(first.primaryWork.id, zhWork.id)
    }

    func testAllElevenDownerSeriesTitlesAreFoundAndLabelsArePreserved() throws {
        let sourceTitles: [(String, String, String)] = [
            ("RJ01001", "ダウナー系クラスメイトとどこでもハメまくり!【バイノーラル/KU100】", "2023-01-01"),
            ("RJ01002", "ダウナー系クラスメイトとどこでもハメまくり!2【バイノーラル/KU100】", "2023-02-01"),
            ("RJ01003", "ダウナー系クラスメイトとどこでもハメまくり!～温泉旅行編～【バイノーラル/KU100】", "2023-03-01"),
            ("RJ01004", "ダウナー系クラスメイトとどこでもハメまくり!3【バイノーラル/KU100】", "2023-04-01"),
            ("RJ01005", "ダウナー系クラスメイトとどこでもハメまくり! ～キャンプ編～", "2023-05-01"),
            ("RJ01006", "ダウナー系クラスメイトとどこでもハメまくり!4", "2023-06-01"),
            ("RJ01007", "ダウナー系クラスメイトとどこでもハメまくり!～修学旅行編～", "2023-07-01"),
            ("RJ01008", "ダウナー系クラスメイトとどこでもハメまくり!5", "2023-08-01"),
            ("RJ01009", "ダウナー系クラスメイトとどこでもハメまくり! ～デート編～", "2023-09-01"),
            ("RJ01010", "ダウナー系クラスメイトとどこでもハメまくり! ～密着セックス編～", "2023-10-01"),
            ("RJ01011", "【10/22まで！購入特典EXトラック付き！】ダウナー系クラスメイトとどこでもハメまくり! 6", "2023-11-01")
        ]
        let entries = try sourceTitles.enumerated().map { index, tuple in
            try makeWork(id: 1_001 + index, sourceID: tuple.0, title: tuple.1, release: tuple.2)
        }

        let result = SeriesTimelineExtractor.extract(currentWork: entries[10], circleWorks: entries)
        XCTAssertEqual(result?.items.count, 11)
        XCTAssertEqual(result?.items.first?.badgeText, "第 1 作", "主篇发售时间最早，应排在第 1 位并显示第 1 作")
        XCTAssertEqual(result?.items.last?.badgeText, "第 11 作 · +EX", "第 6 部附带 EX 发售时间最晚，应排在末尾并显示 +EX")
        XCTAssertEqual(result?.items.map(\.badgeText), (1...10).map { "第 \($0) 作" } + ["第 11 作 · +EX"])
    }

    func testCharacterChaptersExcludeTrailingVoiceActorMetadata() throws {
        let titles = [
            "世界を救った勇者と添い遂げたい『救世主様、私が永久に癒して差し上げます』～聖女アナスタシア～【CV.村田綾香】",
            "世界を救った勇者と添い遂げたい『わたくしを勇者様の伴侶にしてください』～王女フォティーナ～【CV.菅野真衣】",
            "世界を救った勇者と添い遂げたい『勇者よ、余の夫にならないか?』～魔王プリン、主を骨抜きにしてやるのじゃ！～【CV.春瀬なつみ】"
        ]
        let entries = try titles.enumerated().map {
            try makeWork(id: 2_001 + $0.offset, sourceID: "RJ02\($0.offset)", title: $0.element, release: "2024-0\($0.offset + 1)-01")
        }
        let group = SeriesTimelineExtractor.extract(currentWork: entries[0], circleWorks: entries)
        XCTAssertEqual(group?.items.count, 3)
        XCTAssertEqual(group?.items.map(\.badgeText), ["第 1 作", "第 2 作", "第 3 作"])
        for title in group?.items.map(\.badgeText) ?? [] {
            XCTAssertFalse(title.contains("CV"))
            XCTAssertFalse(title.contains("村田"))
            XCTAssertFalse(title.contains("菅野"))
            XCTAssertFalse(title.contains("春瀬"))
        }
    }

    func testAfterSchoolCharacterChaptersFoldOnlyExactEarlyPurchaseDuplicates() throws {
        let baseA = "放課後デート『彼女と絶対ナイショの恋モノガタリ』～褐色美人で勝気なスポーツ少女の悪友、四綾 華鈴～【CV.紫月杏朱彩】"
        let baseB = "放課後デート『彼女と絶対ナイショの恋モノガタリ』シリーズ～物静かで儚げな幼なじみ、御池 桜波～【CV.天音ゆかり】"
        let works = try [
            makeWork(id: 3_001, sourceID: "RJ03001", title: baseA, release: "2025-01-01"),
            makeWork(id: 3_002, sourceID: "RJ03001", title: "28日間限定早期購入特典_" + baseA, release: "2025-01-01"),
            makeWork(id: 3_003, sourceID: "RJ03002", title: baseB, release: "2025-02-01"),
            makeWork(id: 3_004, sourceID: "RJ03002", title: "28日間限定早期購入特典_" + baseB, release: "2025-02-01")
        ]
        let group = SeriesTimelineExtractor.extract(currentWork: works[0], circleWorks: works)
        XCTAssertEqual(group?.items.count, 2)
        XCTAssertEqual(group?.items.map(\.badgeText), ["第 1 作 · +特典", "第 2 作 · +特典"])
        XCTAssertTrue(group?.items.contains(where: { $0.rjCode == "RJ03001" }) == true)
        XCTAssertTrue(group?.items.contains(where: { $0.rjCode == "RJ03002" }) == true)
    }

    func testSeriesSignalsTriggerCatalogOnlyForStructuredTitles() {
        XCTAssertTrue(SeriesTimelineExtractor.shouldLoadCircleCatalog(for: "ダウナー系クラスメイトとどこでもハメまくり!【バイノーラル/KU100】"))
        XCTAssertTrue(SeriesTimelineExtractor.shouldLoadCircleCatalog(for: "ダウナー系クラスメイトとどこでもハメまくり!2【バイノーラル/KU100】"))
        XCTAssertTrue(SeriesTimelineExtractor.shouldLoadCircleCatalog(for: "世界を救った勇者と添い遂げたい『救世主』～聖女～【CV.出演者】"))
        XCTAssertFalse(SeriesTimelineExtractor.shouldLoadCircleCatalog(for: "独立した単篇作品【CV.出演者】"))
    }

    func testShortSharedPrefixDoesNotCreateSeries() throws {
        let first = try makeWork(id: 4_001, sourceID: "RJ04001", title: "共有タイトルの短い断片Aの作品", release: "2024-01-01")
        let second = try makeWork(id: 4_002, sourceID: "RJ04002", title: "共有タイトルの短い断片Bの作品", release: "2024-02-01")
        XCTAssertNil(SeriesTimelineExtractor.extract(currentWork: first, circleWorks: [first, second]))
    }

    private func makeWork(
        id: Int,
        sourceID: String,
        title: String,
        release: String?,
        otherLanguageEditions: [[String: Any]]? = nil,
        translationInfo: [String: Any]? = nil,
        languageEditions: [[String: Any]]? = nil,
        originalWorkno: String? = nil
    ) throws -> Work {
        var object: [String: Any] = ["id": id, "source_id": sourceID, "title": title]
        if let release {
            object["release"] = release
        }
        if let otherLanguageEditions {
            object["other_language_editions_in_db"] = otherLanguageEditions
        }
        if let translationInfo {
            object["translation_info"] = translationInfo
        }
        if let languageEditions {
            object["language_editions"] = languageEditions
        }
        if let originalWorkno {
            object["original_workno"] = originalWorkno
        }
        let data = try JSONSerialization.data(withJSONObject: object)
        return try JSONDecoder().decode(Work.self, from: data)
    }

    func testStandaloneWorkFailsSilently() throws {
        let standalone = try makeWork(
            id: 999,
            sourceID: "RJ099999",
            title: "这是一部完全独立的单行本作品没有任何同系列作品",
            release: "2024-01-01"
        )
        let other = try makeWork(
            id: 888,
            sourceID: "RJ088888",
            title: "社团另一部完全不相干的作品",
            release: "2024-02-01"
        )

        let result = SeriesTimelineExtractor.extract(currentWork: standalone, circleWorks: [standalone, other])
        XCTAssertNil(result, "无系列作品时必须静默失效")
    }

    func testSortNodesStrictWeakOrderingTransitivityOnMixedNodes() throws {
        let specs: [(id: Int, title: String, release: String?, volume: Int?)] = [
            (1, "テストシリーズ Vol.3", "2024-01-01", 3),
            (2, "テストシリーズ Vol.2", nil, 2),
            (3, "テストシリーズ Vol.1", "2024-02-01", 1),
            (4, "テストシリーズ Vol.1", "2024-01-01", 1),
            (5, "テストシリーズ ～特別編～", "2024-01-01", nil),
            (6, "テストシリーズ ～番外編A～", nil, nil),
            (7, "テストシリーズ ～番外編B～", nil, nil),
            (8, "テストシリーズ Vol.1", nil, 1)
        ]
        let nodes: [SeriesTimelineExtractor.MergedNode] = try specs.map { spec in
            let work = try makeWork(
                id: spec.id,
                sourceID: "RJ9000\(spec.id)",
                title: spec.title,
                release: spec.release
            )
            let parsed = SeriesTimelineExtractor.parseTitle(spec.title)
            return SeriesTimelineExtractor.MergedNode(
                primaryWork: work,
                parsed: parsed,
                isBilingual: false,
                hasEX: false,
                hasBonus: false,
                originalJapaneseWork: nil,
                chineseWork: nil,
                currentWorkIDs: [spec.id],
                chronologicalRelease: spec.release,
                sortVolumeNumber: spec.volume
            )
        }

        // 严格弱序公理：非自反、非对称、传递性与不可比关系传递性。
        for a in nodes {
            XCTAssertFalse(SeriesTimelineExtractor.compareNodes(a, a), "比较器必须满足非自反性")
            for b in nodes {
                let ab = SeriesTimelineExtractor.compareNodes(a, b)
                let ba = SeriesTimelineExtractor.compareNodes(b, a)
                if ab {
                    XCTAssertFalse(ba, "比较器必须满足非对称性")
                }
                for c in nodes {
                    let bc = SeriesTimelineExtractor.compareNodes(b, c)
                    let ac = SeriesTimelineExtractor.compareNodes(a, c)
                    if ab && bc {
                        XCTAssertTrue(ac, "比较器必须满足传递性：\(a.primaryWork.id) < \(b.primaryWork.id) < \(c.primaryWork.id)")
                    }
                    let cb = SeriesTimelineExtractor.compareNodes(c, b)
                    let ca = SeriesTimelineExtractor.compareNodes(c, a)
                    if !ab && !ba && !bc && !cb {
                        XCTAssertFalse(ac)
                        XCTAssertFalse(ca)
                    }
                }
            }
        }

        let sortedIDs = SeriesTimelineExtractor.sortNodes(nodes).map(\.primaryWork.id)
        XCTAssertEqual(sortedIDs, [4, 1, 5, 3, 8, 2, 6, 7], "有发售日优先按时间排序，同日或无日期按卷号（缺失置后）与 ID 稳定排序")
    }

    func testBilingualMergedNodeUsesOriginalJapaneseReleaseDateForSorting() throws {
        let vol1JA = try makeWork(
            id: 501,
            sourceID: "RJ0501",
            title: "甘い耳かき日和コレクション Vol.1",
            release: "2022-05-01"
        )
        // 中文译本晚于第 2 卷发售，排序仍须以日文原版时间为准。
        let vol1ZH = try makeWork(
            id: 502,
            sourceID: "RJ0501_zh",
            title: "【简体中文版】甘い耳かき日和コレクション Vol.1",
            release: "2023-08-01"
        )
        let vol2JA = try makeWork(
            id: 503,
            sourceID: "RJ0502",
            title: "甘い耳かき日和コレクション Vol.2",
            release: "2022-09-01"
        )

        let group = SeriesTimelineExtractor.extract(currentWork: vol1ZH, circleWorks: [vol1JA, vol1ZH, vol2JA])
        XCTAssertNotNil(group)
        XCTAssertEqual(group?.totalCount, 2)
        XCTAssertEqual(group?.items.map(\.volumeNumber), [1, 2])
        XCTAssertEqual(group?.items.first?.primaryWork.id, vol1ZH.id)
        XCTAssertEqual(group?.items.first?.originalJapaneseWork?.id, vol1JA.id)
    }

    func testEpisodeUnitsTraditionalAndSimplifiedAreParsed() throws {
        XCTAssertTrue(SeriesTimelineExtractor.shouldLoadCircleCatalog(for: "おやすみ囁きコレクション 第1話"))
        XCTAssertTrue(SeriesTimelineExtractor.shouldLoadCircleCatalog(for: "晚安耳语轻声合集 第1话"))
        XCTAssertEqual(SeriesTimelineExtractor.parseTitle("おやすみ囁きコレクション 第1話").volumeNumber, 1)
        XCTAssertEqual(SeriesTimelineExtractor.parseTitle("おやすみ囁きコレクション 第12話").volumeNumber, 12)
        XCTAssertEqual(SeriesTimelineExtractor.parseTitle("晚安耳语轻声合集 第1话").volumeNumber, 1)
        XCTAssertEqual(SeriesTimelineExtractor.parseTitle("晚安耳语轻声合集 第2话").volumeNumber, 2)

        let jp1 = try makeWork(id: 601, sourceID: "RJ0601", title: "おやすみ囁きコレクション 第1話", release: "2024-01-01")
        let jp2 = try makeWork(id: 602, sourceID: "RJ0602", title: "おやすみ囁きコレクション 第2話", release: "2024-02-01")
        let jpGroup = SeriesTimelineExtractor.extract(currentWork: jp1, circleWorks: [jp1, jp2])
        XCTAssertEqual(jpGroup?.totalCount, 2)
        XCTAssertEqual(jpGroup?.items.map(\.volumeNumber), [1, 2])

        let zh1 = try makeWork(id: 603, sourceID: "RJ0603", title: "晚安耳语轻声合集 第1话", release: "2024-03-01")
        let zh2 = try makeWork(id: 604, sourceID: "RJ0604", title: "晚安耳语轻声合集 第2话", release: "2024-04-01")
        let zhGroup = SeriesTimelineExtractor.extract(currentWork: zh2, circleWorks: [zh1, zh2])
        XCTAssertEqual(zhGroup?.totalCount, 2)
        XCTAssertEqual(zhGroup?.items.map(\.volumeNumber), [1, 2])
    }

    func testThreeEditionChainMergesTransitivelyIntoSingleNode() throws {
        // ZH-Hans(701) <-> JA(702) <-> ZH-Hant(703)，简繁两者之间无直连。
        let zhHans = try makeWork(
            id: 701,
            sourceID: "RJ0701",
            title: "【简体中文版】星空下的深夜耳语物语 Vol.1",
            release: "2023-05-01",
            otherLanguageEditions: [
                ["id": 702, "lang": "JPN", "title": "星空の下の深夜ささやき物語 Vol.1", "source_id": "RJ0702", "is_original": true, "source_type": "dlsite"]
            ]
        )
        let ja = try makeWork(
            id: 702,
            sourceID: "RJ0702",
            title: "星空の下の深夜ささやき物語 Vol.1",
            release: "2023-01-01",
            otherLanguageEditions: [
                ["id": 701, "lang": "CHI_HANS", "title": "【简体中文版】星空下的深夜耳语物语 Vol.1", "source_id": "RJ0701", "is_original": false, "source_type": "dlsite"],
                ["id": 703, "lang": "CHI_HANT", "title": "【繁體中文版】星空下的深夜耳語物語 Vol.1", "source_id": "RJ0703", "is_original": false, "source_type": "dlsite"]
            ]
        )
        let zhHant = try makeWork(
            id: 703,
            sourceID: "RJ0703",
            title: "【繁體中文版】星空下的深夜耳語物語 Vol.1",
            release: "2023-06-01",
            otherLanguageEditions: [
                ["id": 702, "lang": "JPN", "title": "星空の下の深夜ささやき物語 Vol.1", "source_id": "RJ0702", "is_original": true, "source_type": "dlsite"]
            ]
        )
        let vol2JA = try makeWork(
            id: 704,
            sourceID: "RJ0704",
            title: "星空の下の深夜ささやき物語 Vol.2",
            release: "2023-03-01"
        )

        let groupFromHant = SeriesTimelineExtractor.extract(
            currentWork: zhHant,
            circleWorks: [zhHans, ja, zhHant, vol2JA]
        )
        XCTAssertNotNil(groupFromHant)
        XCTAssertEqual(groupFromHant?.totalCount, 2, "简中/日文/繁中三语链应合并为同一节点")

        let vol1Item = groupFromHant?.items.first
        XCTAssertEqual(vol1Item?.primaryWork.id, zhHans.id, "双语合并优先以简体中文为主展示")
        XCTAssertEqual(vol1Item?.originalJapaneseWork?.id, ja.id, "原版日文必须指向日文条目而非繁中条目")
        XCTAssertEqual(vol1Item?.chineseWork?.id, zhHans.id)
        XCTAssertEqual(vol1Item?.isBilingual, true)
        XCTAssertEqual(vol1Item?.isCurrent, true, "当前查看链中任一译本都应高亮合并节点")
        XCTAssertEqual(groupFromHant?.items.last?.primaryWork.id, vol2JA.id)
    }

    @MainActor
    func testNonChineseOtherEditionsAreNotMislabeledAsChinese() throws {
        let jaWithEngOnly = try makeWork(
            id: 801,
            sourceID: "RJ0801",
            title: "静かな夜のささやき",
            release: "2024-01-01",
            otherLanguageEditions: [
                ["id": 802, "lang": "ENG", "title": "Quiet Night Whispers", "source_id": "RJ0802", "is_original": false, "source_type": "dlsite"]
            ]
        )
        let vmEngOnly = WorkDetailViewModel(work: jaWithEngOnly, api: AsmrAPI())
        XCTAssertNil(vmEngOnly.editionsState, "仅含英文译本时不得误标为中文切换")

        let jaWithKoAndZh = try makeWork(
            id: 803,
            sourceID: "RJ0803",
            title: "静かな夜のささやき2",
            release: "2024-02-01",
            otherLanguageEditions: [
                ["id": 804, "lang": "KO_KR", "title": "조용한 밤의 속삭임", "source_id": "RJ0804", "is_original": false, "source_type": "dlsite"],
                ["id": 805, "lang": "CHI_HANS", "title": "静谧夜晚的低语", "source_id": "RJ0805", "is_original": false, "source_type": "dlsite"]
            ]
        )
        let vmMixed = WorkDetailViewModel(work: jaWithKoAndZh, api: AsmrAPI())
        XCTAssertEqual(
            vmMixed.editionsState,
            WorkEditionsState(
                items: [
                    .init(kind: .japanese, workID: 803),
                    .init(kind: .simplifiedChinese, workID: 805)
                ],
                activeKind: .japanese
            )
        )
    }

    @MainActor
    func testThreeEditionSwitcherShowsJapaneseSimplifiedAndTraditionalChinese() throws {
        let jaWork = try makeWork(
            id: 901,
            sourceID: "RJ0901",
            title: "星空のささやき",
            release: "2024-01-01",
            otherLanguageEditions: [
                ["id": 902, "lang": "CHI_HANS", "title": "【简中版】星空低语", "source_id": "RJ0902", "is_original": false, "source_type": "dlsite"],
                ["id": 903, "lang": "CHI_HANT", "title": "【繁中版】星空低語", "source_id": "RJ0903", "is_original": false, "source_type": "dlsite"]
            ],
            translationInfo: ["lang": "JPN", "is_original": true]
        )
        let vm = WorkDetailViewModel(work: jaWork, api: AsmrAPI())
        XCTAssertEqual(
            vm.editionsState,
            WorkEditionsState(
                items: [
                    .init(kind: .japanese, workID: 901),
                    .init(kind: .simplifiedChinese, workID: 902),
                    .init(kind: .traditionalChinese, workID: 903)
                ],
                activeKind: .japanese
            )
        )
    }

    @MainActor
    func testTwoChineseEditionsWithoutJapaneseAreStillSwitchable() throws {
        let scWork = try makeWork(
            id: 911,
            sourceID: "RJ0911",
            title: "甜蜜日常",
            release: "2024-03-01",
            otherLanguageEditions: [
                ["id": 912, "lang": "CHI_HANT", "title": "甜蜜日常", "source_id": "RJ0912", "is_original": false, "source_type": "dlsite"]
            ],
            translationInfo: ["lang": "CHI_HANS", "is_original": false, "original_workno": "RJ0910"]
        )
        let vmFromSC = WorkDetailViewModel(work: scWork, api: AsmrAPI())
        XCTAssertEqual(
            vmFromSC.editionsState,
            WorkEditionsState(
                items: [
                    .init(kind: .simplifiedChinese, workID: 911),
                    .init(kind: .traditionalChinese, workID: 912)
                ],
                activeKind: .simplifiedChinese
            )
        )

        // 当 title 不含“简体/繁体”且 other_language_editions_in_db 的 lang 为空时，由 language_editions 补全区分。
        let tcWork = try makeWork(
            id: 912,
            sourceID: "RJ0912",
            title: "甜蜜日常",
            release: "2024-03-02",
            otherLanguageEditions: [
                ["id": 911, "lang": "", "title": "甜蜜日常", "source_id": "RJ0911", "is_original": false, "source_type": "dlsite"]
            ],
            languageEditions: [
                ["lang": "CHI_HANS", "label": "简中", "workno": "RJ0911"],
                ["lang": "CHI_HANT", "label": "繁中", "workno": "RJ0912"]
            ]
        )
        let vmFromTC = WorkDetailViewModel(work: tcWork, api: AsmrAPI())
        XCTAssertEqual(
            vmFromTC.editionsState,
            WorkEditionsState(
                items: [
                    .init(kind: .simplifiedChinese, workID: 911),
                    .init(kind: .traditionalChinese, workID: 912)
                ],
                activeKind: .traditionalChinese
            )
        )
    }

    @MainActor
    func testSeriesTimelineMergesSimplifiedAndTraditionalChineseWithoutFakeJapanese() throws {
        let scVol1 = try makeWork(
            id: 921,
            sourceID: "RJ0921_cn",
            title: "【简中】深夜陪伴 Vol.1",
            release: "2024-01-01",
            translationInfo: ["lang": "CHI_HANS", "is_original": false, "original_workno": "RJ0920"]
        )
        let tcVol1 = try makeWork(
            id: 922,
            sourceID: "RJ0922_tw",
            title: "【繁中】深夜陪伴 Vol.1",
            release: "2024-02-01",
            translationInfo: ["lang": "CHI_HANT", "is_original": false, "original_workno": "RJ0920"]
        )
        let scVol2 = try makeWork(
            id: 923,
            sourceID: "RJ0923_cn",
            title: "【简中】深夜陪伴 Vol.2",
            release: "2024-03-01"
        )

        let group = SeriesTimelineExtractor.extract(
            currentWork: tcVol1,
            circleWorks: [scVol1, tcVol1, scVol2]
        )
        XCTAssertEqual(group?.totalCount, 2)
        let vol1 = try XCTUnwrap(group?.items.first)
        XCTAssertEqual(vol1.primaryWork.id, scVol1.id)
        XCTAssertNil(vol1.originalJapaneseWork, "仅简中与繁中存在时不得把繁中误判为日文原版")
        XCTAssertFalse(vol1.isBilingual)
        XCTAssertTrue(vol1.isCurrent)
    }
}
