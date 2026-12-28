import XCTest
@testable import Neiro

@MainActor
final class BlocklistStoreTests: XCTestCase {
    func testManualWorkIdentityIsCompletedWithoutLosingPreviouslyKnownIDs() throws {
        try withStore { store, _, _ in
            try store.addManual(kind: .work, text: "RJ123456")
            try store.blockWork(work(["id": 12, "source_id": "RJ123456"]))
            XCTAssertEqual(store.rules.count, 1)
            XCTAssertTrue(store.isBlocked(try work(["id": 12])))
            try store.blockWork(work(["id": 99, "source_id": "RJ123456"]))
            XCTAssertEqual(store.rules.count, 2)
            XCTAssertTrue(store.isBlocked(try work(["id": 12])))
            XCTAssertTrue(store.isBlocked(try work(["id": 99])))
            XCTAssertTrue(store.isBlocked(try work(["id": 101, "source_id": "RJ123456"])))
            XCTAssertFalse(store.isBlocked(try work(["id": 101])))
        }
        try withStore { store, _, _ in
            try store.addManual(kind: .work, text: "12")
            try store.blockWork(work(["id": 12, "source_id": "RJ123456"]))
            XCTAssertEqual(store.rules.count, 1)
            XCTAssertTrue(store.isBlocked(try work(["id": 99, "source_id": "RJ123456"])))
        }
    }

    func testMissingVoiceActorIDNeverPersistsTemporaryUIIdentity() throws {
        let missing = try work(["vas": [["name": "Alice"]]])
        let actor = try XCTUnwrap(missing.vas?.first)
        XCTAssertNil(actor.blockingID)
        XCTAssertFalse(actor.id.isEmpty)
        let reloaded = try JSONDecoder().decode(Work.self, from: JSONEncoder().encode(missing))
        XCTAssertNil(reloaded.vas?.first?.blockingID)
        try withStore { store, _, _ in
            try store.blockVoiceActor(id: actor.blockingID, name: actor.name)
            XCTAssertNil(store.rules.first?.entityID)
            XCTAssertTrue(store.isBlocked(reloaded))
            XCTAssertFalse(store.isBlocked(try work(["vas": [["name": "Alice B"]]])))
        }
        let numeric = try work(["vas": [["id": 123, "name": "Actor"]]])
        XCTAssertEqual(numeric.vas?.first?.blockingID, "123")
    }

    func testWorkMenuMatchesAPIIDOrRealRJWithoutUsingDisplayID() throws {
        try withStore { store, _, _ in
            try store.blockWork(work(["id": 12, "source_id": "rj123456"]))
            XCTAssertTrue(store.isBlocked(try work(["id": 12])))
            XCTAssertTrue(store.isBlocked(try work(["id": 99, "source_id": "RJ00123456"])))
            XCTAssertFalse(store.isBlocked(try work(["id": 123456])))
            XCTAssertFalse(store.isBlocked(try work(["id": 99, "source_id": "RJ654321"])))
            try store.blockWork(work(["id": 12, "source_id": "RJ123456"]))
            XCTAssertEqual(store.rules.count, 1)
        }
    }

    func testManualRJDoesNotMatchSyntheticDisplayRJAndManualIDIsSeparate() throws {
        try withStore { store, _, _ in
            try store.addManual(kind: .work, text: " rj123456 ")
            let missingSource = try work(["id": 123456])
            XCTAssertEqual(missingSource.displayId, "RJ00123456")
            XCTAssertFalse(store.isBlocked(missingSource))
            XCTAssertTrue(store.isBlocked(try work(["id": 88, "source_id": "RJ123456"])))
            try store.addManual(kind: .work, text: "00123456")
            XCTAssertTrue(store.isBlocked(missingSource))
            XCTAssertEqual(store.rules.count, 2)
        }
    }

    func testTagMenuUsesIDAndDoesNotBlockSameNameWithDifferentID() throws {
        try withStore { store, _, _ in
            let tagged = try work(["tags": [["id": 7, "name": "耳语"]]])
            try store.blockTag(XCTUnwrap(tagged.tags?.tags?.first))
            XCTAssertTrue(store.isBlocked(tagged))
            XCTAssertTrue(store.isBlocked(try work(["tags": [["id": 7, "name": "Whisper"]]])))
            XCTAssertFalse(store.isBlocked(try work(["tags": [["id": 8, "name": "耳语"]]])))
            XCTAssertFalse(store.isBlocked(try work()))
        }
    }

    func testCircleIDMatchesNestedAndFlatFieldsWithoutNameFallback() throws {
        try withStore { store, _, _ in
            try store.blockCircle(id: 5, name: "同名社团")
            XCTAssertTrue(store.isBlocked(try work(["circle": ["id": 5, "name": "新名称"]])))
            XCTAssertTrue(store.isBlocked(try work(["circle_id": 5, "name": "新名称"])))
            XCTAssertFalse(store.isBlocked(try work(["circle_id": 6, "name": "同名社团"])))
            XCTAssertFalse(store.isBlocked(try work(["name": "同名社团"])))
        }
    }

    func testRejectedTagsDoNotHideWorksButWeakTagsStillMatch() throws {
        try withStore { store, _, _ in
            try store.addManual(kind: .tag, text: "耳语")
            XCTAssertFalse(store.isBlocked(try work(["tags": [["id": 7, "name": "耳语", "voteStatus": 2]]])))
            XCTAssertTrue(store.isBlocked(try work(["tags": [["id": 7, "name": "耳语", "voteStatus": 0]]])))
            XCTAssertTrue(store.isBlocked(try work(["tags": [["id": 7, "name": "耳语", "voteStatus": 1]]])))
        }
    }

    func testVoiceActorUsesStringIDWithoutMatchingAnotherActorWithSameName() throws {
        try withStore { store, _, _ in
            try store.blockVoiceActor(id: "va-01", name: "Alice")
            XCTAssertTrue(store.isBlocked(try work(["vas": [["id": "va-01", "name": "Changed"]]])))
            XCTAssertFalse(store.isBlocked(try work(["vas": [["id": "va-02", "name": "Alice"]]])))
            XCTAssertFalse(store.isBlocked(try work()))
        }
    }

    func testManualNamesAreUnicodeNormalizedCaseInsensitiveAndExact() throws {
        try withStore { store, _, _ in
            try store.addManual(kind: .tag, text: "  ＣＡＦÉ  ")
            try store.addManual(kind: .tag, text: "cafe\u{301}")
            XCTAssertEqual(store.rules.count, 1)
            XCTAssertTrue(store.isBlocked(try work(["tags": [["id": 1, "name": "cafe\u{301}"]]])))
            XCTAssertFalse(store.isBlocked(try work(["tags": [["id": 1, "name": "café bonus"]]])))
            XCTAssertFalse(store.isBlocked(try work(["tags": [["id": 1, "name": "cafe"]]])))
            try store.addManual(kind: .circle, text: " Studio ")
            XCTAssertTrue(store.isBlocked(try work(["circle": ["id": 2, "name": "STUDIO"]])))
            XCTAssertTrue(store.isBlocked(try work(["name": "studio"])))
            XCTAssertFalse(store.isBlocked(try work(["name": "studio extra"])))
            try store.addManual(kind: .voiceActor, text: "ＡＬＩＣＥ")
            XCTAssertTrue(store.isBlocked(try work(["vas": [["id": "a", "name": "alice"]]])))
            XCTAssertFalse(store.isBlocked(try work(["vas": [["id": "a", "name": "alice b"]]])))
        }
    }

    func testLocalizedTagNamesAreResolvedByIDWithoutAliasingUnrelatedIDs() throws {
        try withStore { store, _, _ in
            try store.addManual(kind: .tag, text: "耳语")
            let entity = try searchEntity(["id": 7, "name": "囁き", "i18n": ["zh": "耳语", "en": "Whisper"]])
            store.registerTagAliases([entity])
            XCTAssertTrue(store.isBlocked(try work(["tags": [["id": 7, "name": "囁き"]]])))
            XCTAssertFalse(store.isBlocked(try work(["tags": [["id": 8, "name": "囁き"]]])))
            try store.clear(.tag)
            try store.blockTag(entity)
            XCTAssertTrue(store.isBlocked(try work(["tags": [["id": 7, "name": "Whisper"]]])))
            XCTAssertFalse(store.isBlocked(try work(["tags": [["id": 8, "name": "囁き"]]])))
        }
    }

    func testMissingEntityIDFallsBackToValidatedExactNameOnly() throws {
        try withStore { store, _, _ in
            try store.blockCircle(id: 0, name: "Circle")
            try store.blockVoiceActor(id: "", name: "Actor")
            XCTAssertTrue(store.isBlocked(try work(["name": "circle"])))
            XCTAssertTrue(store.isBlocked(try work(["vas": [["id": "a", "name": "actor"]]])))
            XCTAssertFalse(store.isBlocked(try work()))
            XCTAssertThrowsError(try store.blockCircle(id: nil, name: " "))
            XCTAssertThrowsError(try store.blockVoiceActor(id: nil, name: ""))
            XCTAssertEqual(store.rules.count, 2)
        }
    }

    func testOnlyRelevantTagAliasesPersistAndSurviveRestartAndEmptyIndex() throws {
        try withStore { store, defaults, key in
            let tag = try searchEntity(["id": 7, "name": "囁き", "i18n": ["zh": "耳语", "en": "Whisper"]])
            let unrelated = try searchEntity(["id": 8, "name": "unrelated tag"])
            store.registerTagAliases([tag, unrelated])
            try store.addManual(kind: .tag, text: "耳语")
            let original = try XCTUnwrap(defaults.data(forKey: key))
            let storedText = String(decoding: original, as: UTF8.self)
            XCTAssertFalse(storedText.contains("unrelated tag"))
            XCTAssertFalse(storedText.contains("Whisper"))
            let reloaded = BlocklistStore(defaults: defaults, key: key)
            XCTAssertNil(reloaded.diagnostic)
            XCTAssertTrue(reloaded.isBlocked(try work(["tags": [["id": 7, "name": "囁き"]]])))
            reloaded.registerTagAliases([])
            XCTAssertEqual(defaults.data(forKey: key), original)
            XCTAssertTrue(reloaded.isBlocked(try work(["tags": [["id": 7, "name": "囁き"]]])))

            let replacement = try searchEntity(["id": 9, "name": "new original", "i18n": ["zh": "耳语"]])
            reloaded.registerTagAliases([replacement])
            XCTAssertFalse(reloaded.isBlocked(try work(["tags": [["id": 7, "name": "囁き"]]])))
            XCTAssertTrue(reloaded.isBlocked(try work(["tags": [["id": 9, "name": "new original"]]])))
            let changed = BlocklistStore(defaults: defaults, key: key)
            XCTAssertTrue(changed.isBlocked(try work(["tags": [["id": 9, "name": "new original"]]])))
            try changed.clear(.tag)
            let cleared = BlocklistStore(defaults: defaults, key: key)
            XCTAssertNil(cleared.diagnostic)
            XCTAssertFalse(cleared.isBlocked(try work(["tags": [["id": 9, "name": "new original"]]])))
        }
    }

    func testManualNameAddedBeforeIndexLoadPersistsResolvedAlias() throws {
        try withStore { store, defaults, key in
            try store.addManual(kind: .tag, text: "耳语")
            store.registerTagAliases([try searchEntity(["id": 7, "name": "囁き", "i18n": ["zh": "耳语"]])])
            let reloaded = BlocklistStore(defaults: defaults, key: key)
            XCTAssertNil(reloaded.diagnostic)
            XCTAssertTrue(reloaded.isBlocked(try work(["tags": [["id": 7, "name": "囁き"]]])))
        }
    }

    func testInvalidAndOversizedStoredAliasMapsArePreservedWithoutOverwrite() throws {
        try withStore { store, defaults, key in
            try store.addManual(kind: .tag, text: "耳语")
            let cases: [[Int: Set<String>]] = [
                [0: ["耳语"]],
                [7: ["unrelated name"]],
                Dictionary(uniqueKeysWithValues: (1...(BlocklistStore.maximumAliasIdentities + 1)).map { ($0, Set(["耳语"])) })
            ]
            for aliases in cases {
                let envelope = TestEnvelope(version: 1, rules: store.rules, tagAliases: aliases)
                let original = try JSONEncoder().encode(envelope)
                defaults.set(original, forKey: key)
                let reloaded = BlocklistStore(defaults: defaults, key: key)
                XCTAssertNotNil(reloaded.diagnostic)
                XCTAssertThrowsError(try reloaded.clear(.tag))
                XCTAssertEqual(defaults.data(forKey: key), original)
            }
        }
    }

    func testRoundTripPreservesAllKindsAndOnlyStoresRuleEnvelope() throws {
        try withStore { store, defaults, key in
            try store.blockWork(work(["id": 9, "source_id": "RJ123456", "progress": "listened"]))
            try store.addManual(kind: .tag, text: "耳语")
            try store.blockCircle(id: 4, name: "Circle")
            try store.blockVoiceActor(id: "va", name: "Actor")
            let reloaded = BlocklistStore(defaults: defaults, key: key)
            XCTAssertNil(reloaded.diagnostic)
            XCTAssertEqual(reloaded.rules, store.rules)
            let data = try XCTUnwrap(defaults.data(forKey: key))
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(Set(json.keys), ["version", "rules", "tagAliases"])
            let text = String(decoding: data, as: UTF8.self)
            XCTAssertFalse(text.contains("listened"))
            XCTAssertFalse(text.contains("\"results\""))
            XCTAssertFalse(text.contains("\"account\""))
        }
    }

    func testRemovalAndClearImmediatelyRestoreProjectionWithoutMutatingSource() throws {
        try withStore { store, _, _ in
            let raw = try [work(["id": 1]), work(["id": 2, "tags": [["id": 7, "name": "耳语"]]])]
            try store.blockWork(raw[0])
            let workRuleID = try XCTUnwrap(store.rules.first?.id)
            try store.addManual(kind: .tag, text: "耳语")
            XCTAssertTrue(store.filter(raw).isEmpty)
            XCTAssertEqual(raw.count, 2)
            try store.clear(.tag)
            XCTAssertEqual(store.filter(raw).map(\.id), [2])
            try store.remove(workRuleID)
            XCTAssertEqual(store.filter(raw).map(\.id), [1, 2])
            XCTAssertTrue(store.rules.isEmpty)
        }
    }

    func testBadJSONAndWrongStorageTypeRemainUntouchedAfterAllMutationAttempts() throws {
        try withStore { _, defaults, key in
            let original = Data("broken-json".utf8)
            defaults.set(original, forKey: key)
            let corrupt = BlocklistStore(defaults: defaults, key: key)
            XCTAssertNotNil(corrupt.diagnostic)
            XCTAssertThrowsError(try corrupt.addManual(kind: .tag, text: "耳语"))
            XCTAssertThrowsError(try corrupt.remove(UUID()))
            XCTAssertThrowsError(try corrupt.clear(.tag))
            XCTAssertEqual(defaults.data(forKey: key), original)
            defaults.set("wrong-type", forKey: key)
            let wrongType = BlocklistStore(defaults: defaults, key: key)
            XCTAssertNotNil(wrongType.diagnostic)
            XCTAssertThrowsError(try wrongType.clear(.work))
            XCTAssertEqual(defaults.string(forKey: key), "wrong-type")
        }
    }

    func testUnknownVersionAndInvalidRuleDoNotGetSilentlyReplaced() throws {
        try withStore { _, defaults, key in
            let unknown = try JSONEncoder().encode(TestEnvelope(version: 99, rules: []))
            defaults.set(unknown, forKey: key)
            let future = BlocklistStore(defaults: defaults, key: key)
            XCTAssertNotNil(future.diagnostic)
            XCTAssertThrowsError(try future.addManual(kind: .work, text: "12"))
            XCTAssertEqual(defaults.data(forKey: key), unknown)
            let invalid = BlockRule(id: UUID(), kind: .circle, entityID: nil, sourceID: nil,
                                    name: "", displayName: "Invalid", addedAt: Date())
            let badRule = try JSONEncoder().encode(TestEnvelope(version: 1, rules: [invalid]))
            defaults.set(badRule, forKey: key)
            let malformed = BlocklistStore(defaults: defaults, key: key)
            XCTAssertNotNil(malformed.diagnostic)
            XCTAssertThrowsError(try malformed.clear(.circle))
            XCTAssertEqual(defaults.data(forKey: key), badRule)
        }
    }

    func testRuleLimitStillAllowsDuplicateAndRemovalButRejectsNewRule() throws {
        try withStore { _, defaults, key in
            let rules = (1...BlocklistStore.maximumRules).map { value in
                BlockRule(id: UUID(), kind: .work, entityID: String(value), sourceID: nil,
                          name: nil, displayName: "Work \(value)", addedAt: Date())
            }
            defaults.set(try JSONEncoder().encode(TestEnvelope(version: 1, rules: rules)), forKey: key)
            let full = BlocklistStore(defaults: defaults, key: key)
            XCTAssertNil(full.diagnostic)
            try full.addManual(kind: .work, text: "1")
            XCTAssertEqual(full.rules.count, BlocklistStore.maximumRules)
            XCTAssertThrowsError(try full.addManual(kind: .work, text: "99999")) {
                XCTAssertEqual($0 as? BlocklistError, .capacityReached(BlocklistStore.maximumRules))
            }
            try full.remove(rules[0].id)
            try full.addManual(kind: .work, text: "99999")
            XCTAssertEqual(full.rules.count, BlocklistStore.maximumRules)
        }
    }

    func testInvalidInputNeverChangesStoredRules() throws {
        try withStore { store, defaults, key in
            try store.addManual(kind: .work, text: "1")
            let original = defaults.data(forKey: key)
            for text in ["", " ", "0", "-1", "RJ000000", "RJ123", "RJ１２３４５６", "a work title"] {
                XCTAssertThrowsError(try store.addManual(kind: .work, text: text))
            }
            XCTAssertThrowsError(try store.addManual(kind: .tag, text: String(repeating: "字", count: 201)))
            XCTAssertThrowsError(try store.addManual(kind: .tag, text: "ear\nwhisper"))
            XCTAssertEqual(defaults.data(forKey: key), original)
            XCTAssertEqual(store.rules.count, 1)
        }
    }

    func testExternalWorkWithoutRJBlocksByNormalizedTitleAndSurvivesReload() throws {
        let suite = "BlocklistStoreTests.ExternalTitle.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let key = "isolated.blocklist.external"

        let descriptor = ExternalSourceDescriptor(
            providerID: ExternalSourceID.jasmrProvider,
            instanceID: ExternalSourceID.jasmrInstance,
            displayName: "JASMR", badgeName: "JASMR",
            baseURL: URL(string: "https://www.jasmr.net/")!,
            capabilities: .readOnlyExternal
        )
        let mount = SourceMountIdentity(
            providerID: descriptor.providerID, instanceID: descriptor.instanceID,
            rawWorkKey: "id:9001", catalogRJ: nil,
            sourcePageURL: URL(string: "https://www.jasmr.net/zh/watch/9001")!,
            coverURL: nil, displayTitle: "External Untitled RJ", sourceBadge: "JASMR"
        )
        let externalWork = try Work(id: 1001, title: "  External Title  ", sourceMount: mount)

        let store = BlocklistStore(defaults: defaults, key: key)
        try store.blockWork(externalWork)
        XCTAssertTrue(store.isBlocked(externalWork))
        XCTAssertEqual(store.rules.count, 1)

        let reloaded = BlocklistStore(defaults: defaults, key: key)
        XCTAssertTrue(reloaded.isBlocked(externalWork))
        XCTAssertEqual(reloaded.rules.count, 1)
    }

    func testCrossSourceIDsNeverCollideAndFallbackSafelyToNamesOrRJ() throws {
        let suite = "BlocklistStoreTests.CrossScope.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let key = "isolated.blocklist.crossScope"

        let serverA = UUID()
        let serverB = UUID()
        var currentScope: BlockRuleScope = .official
        let store = BlocklistStore(defaults: defaults, key: key, activeScopeProvider: { currentScope })

        // 主站屏蔽 ID 为 123 的「伪娘」标签与 ID 为 77 的社团、声优、作品
        let officialWork = try work([
            "id": 77,
            "title": "Main Site Work",
            "source_id": "RJ123456",
            "circle": ["id": 77, "name": "OfficialCircle"],
            "vas": [["id": "88", "name": "OfficialVA"]],
            "tags": ["tags": [["id": 123, "name": "伪娘"]]]
        ])
        try store.blockTag(XCTUnwrap(officialWork.tags?.tags?.first))
        try store.blockCircle(id: 77, name: "OfficialCircle")
        try store.blockVoiceActor(id: "88", name: "OfficialVA")
        try store.blockWork(officialWork)
        store.registerTagAliases([try searchEntity(["id": 123, "name": "伪娘", "i18n": ["zh": "伪娘"]])])

        // 切换到自建服务器 A：同数字 ID 123 / 77 / 88 对应完全不同的条目，不得误屏蔽
        currentScope = .selfHosted(serverID: serverA)
        let unrelatedSelfHosted = try work([
            "id": 77,
            "title": "Self Hosted Clean Work",
            "circle": ["id": 77, "name": "CleanCircle"],
            "vas": [["id": "88", "name": "CleanVA"]],
            "tags": ["tags": [["id": 123, "name": "透明水压"], ["id": 124, "name": "舔耳"]]]
        ])
        XCTAssertFalse(store.isBlocked(unrelatedSelfHosted))
        XCTAssertFalse(store.isBlocked(workID: 77, sourceID: nil, circleName: "CleanCircle"))

        // 自建服务器 A 上真实命中相同名称标签（ID 不同）或真实 RJ 番号时仍须生效
        let sameTagNameSelfHosted = try work([
            "id": 901,
            "title": "Self Hosted Matching Name",
            "tags": ["tags": [["id": 999, "name": "伪娘"]]]
        ])
        XCTAssertTrue(store.isBlocked(sameTagNameSelfHosted))

        let sameRJSelfHosted = try work(["id": 902, "source_id": "RJ00123456", "title": "Self Hosted RJ Match"])
        XCTAssertTrue(store.isBlocked(sameRJSelfHosted))

        // 自建服务器 A 注册同名同 ID 别名并重载持久化，验证跨源译名不丢失且不覆盖主站别名表
        store.registerTagAliases([try searchEntity(["id": 500, "name": "男の娘", "i18n": ["zh": "伪娘"]])])
        let reloaded = BlocklistStore(defaults: defaults, key: key, activeScopeProvider: { currentScope })
        XCTAssertNil(reloaded.diagnostic)
        let aliasedSelfHosted = try work(["id": 903, "tags": ["tags": [["id": 500, "name": "男の娘"]]]])
        XCTAssertTrue(reloaded.isBlocked(aliasedSelfHosted))

        // 在自建 A 上屏蔽 ID 124 后，主站与自建 B 的同 ID 124 不同名称标签互不串联
        try reloaded.blockTag(Tag(id: 124, name: "舔耳"))
        currentScope = .selfHosted(serverID: serverB)
        let serverBWork = try work(["id": 77, "tags": ["tags": [["id": 124, "name": "口腔音"]]]])
        XCTAssertFalse(reloaded.isBlocked(serverBWork))

        currentScope = .official
        let officialCleanWith124 = try work(["id": 300, "tags": ["tags": [["id": 124, "name": "耳掻き"]]]])
        XCTAssertFalse(reloaded.isBlocked(officialCleanWith124))
        XCTAssertTrue(reloaded.isBlocked(officialWork))
    }

    func testLegacyRulesWithoutScopeKeyDoNotMatchSelfHostedNumericIDs() throws {
        let suite = "BlocklistStoreTests.LegacyScope.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let key = "isolated.blocklist.legacyScope"

        let legacyTag = BlockRule(id: UUID(), kind: .tag, entityID: "42", sourceID: nil,
                                  name: nil, displayName: "伪娘", addedAt: Date())
        let legacyWork = BlockRule(id: UUID(), kind: .work, entityID: "42", sourceID: nil,
                                   name: nil, displayName: "作品 ID 42", addedAt: Date())
        let data = try JSONEncoder().encode(TestEnvelope(version: 1, rules: [legacyTag, legacyWork]))
        defaults.set(data, forKey: key)

        let serverA = UUID()
        var currentScope: BlockRuleScope = .official
        let store = BlocklistStore(defaults: defaults, key: key, activeScopeProvider: { currentScope })
        XCTAssertNil(store.diagnostic)

        // 旧规则在主站按原有 ID 命中
        XCTAssertTrue(store.isBlocked(try work(["id": 42])))
        XCTAssertTrue(store.isBlocked(try work(["id": 100, "tags": ["tags": [["id": 42, "name": "任意"]]]])))

        // 切至自建服务器后旧规则裸数字 ID 42 失效，改按标签名称精确匹配
        currentScope = .selfHosted(serverID: serverA)
        XCTAssertFalse(store.isBlocked(try work(["id": 42, "tags": ["tags": [["id": 42, "name": "舔耳"]]]])))
        XCTAssertTrue(store.isBlocked(try work(["id": 42, "tags": ["tags": [["id": 888, "name": "伪娘"]]]])))
    }

    private func withStore(_ body: (BlocklistStore, UserDefaults, String) throws -> Void) throws {
        let suite = "BlocklistStoreTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let key = "isolated.blocklist"
        try body(BlocklistStore(defaults: defaults, key: key), defaults, key)
    }

    private func work(_ fields: [String: Any] = [:]) throws -> Work {
        var json: [String: Any] = ["id": 999, "title": "Test work"]
        json.merge(fields) { _, new in new }
        return try JSONDecoder().decode(Work.self, from: JSONSerialization.data(withJSONObject: json))
    }

    private func searchEntity(_ fields: [String: Any]) throws -> SearchEntity {
        try JSONDecoder().decode(SearchEntity.self, from: JSONSerialization.data(withJSONObject: fields))
    }

    private struct TestEnvelope: Codable {
        let version: Int
        let rules: [BlockRule]
        var tagAliases: [Int: Set<String>]? = nil
    }
}
