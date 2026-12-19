import XCTest
@testable import Neiro

/// 外部音源身份契约：番号规范化、三层挂载身份、会话内整数 ID 与错误文案。
/// 身份串同时供缓存、播放队列与 provider 反查使用，格式漂移会跨层静默失配。
@MainActor
final class ExternalSourceIdentityTests: XCTestCase {

    private let workKey = "asmr1/RJ01728828"

    private func mount(providerID: String = ExternalSourceID.alistProvider,
                       instanceID: String = ExternalSourceID.alistMoonInstance,
                       rawWorkKey: String? = nil,
                       catalogRJ: String? = "RJ01728828",
                       displayTitle: String? = nil,
                       sourceBadge: String? = nil) -> SourceMountIdentity {
        SourceMountIdentity(
            providerID: providerID,
            instanceID: instanceID,
            rawWorkKey: rawWorkKey ?? workKey,
            catalogRJ: catalogRJ,
            sourcePageURL: URL(string: "https://asmrmoon.com/work")!,
            coverURL: URL(string: "https://cover.invalid/RJ01728828.jpg")!,
            displayTitle: displayTitle,
            sourceBadge: sourceBadge)
    }

    private func descriptor(providerID: String = ExternalSourceID.alistProvider,
                            instanceID: String = ExternalSourceID.alistMoonInstance) -> ExternalSourceDescriptor {
        ExternalSourceDescriptor(
            providerID: providerID,
            instanceID: instanceID,
            displayName: "测试来源",
            badgeName: "测试",
            baseURL: URL(string: "https://asmrmoon.com")!,
            capabilities: .readOnlyExternal)
    }

    // MARK: - RJ 番号规范化

    func testRJPatternAcceptsSixToEightDigitsCaseInsensitively() {
        XCTAssertTrue(ExternalRJPattern.matches("RJ01728828"), "全大写 8 位番号有效")
        XCTAssertTrue(ExternalRJPattern.matches("rj01728828"), "全小写番号有效")
        XCTAssertEqual(ExternalRJPattern.normalized("rj01728828"), "RJ01728828", "normalized 统一为大写")
        XCTAssertEqual(ExternalRJPattern.normalized("  rj01728828\n"), "RJ01728828", "首尾空白先裁剪")
        XCTAssertEqual(ExternalRJPattern.normalized("RJ0123456"), "RJ0123456", "7 位数字仍在接受区间")
        XCTAssertEqual(ExternalRJPattern.normalized("RJ123456"), "RJ123456", "6 位数字下界")
    }

    func testRJPatternRejectsMalformedNumbers() {
        for raw in ["RJ123", "RJ1234567890", "AB12345678", "", "RJ", "RJ0172882X", "01728828"] {
            XCTAssertNil(ExternalRJPattern.normalized(raw), "\(raw) 不是合法番号")
            XCTAssertFalse(ExternalRJPattern.matches(raw), "\(raw) 不应匹配")
        }
    }

    func testRJPatternSlugIsLowercase() {
        XCTAssertEqual(ExternalRJPattern.slug(from: "RJ01728828"), "rj01728828", "slug 为小写 rj + 数字")
        XCTAssertEqual(ExternalRJPattern.slug(from: "rj01728828"), "rj01728828", "小写输入 slug 不变")
        XCTAssertNil(ExternalRJPattern.slug(from: "RJ123"), "非法番号没有 slug")
    }

    func testRJPatternFirstMatchExtractsFromLongerText() {
        XCTAssertEqual(ExternalRJPattern.firstMatch(in: "asmr1/RJ01728828【简体中文】"),
                       "RJ01728828", "从目录名中提取首个番号")
        XCTAssertEqual(ExternalRJPattern.firstMatch(in: "rj01728828 音声"),
                       "RJ01728828", "小写番号提取后规范为大写")
        XCTAssertNil(ExternalRJPattern.firstMatch(in: "asmr1/中文音声"), "无番号返回 nil")
        XCTAssertNil(ExternalRJPattern.firstMatch(in: "RJ123"), "位宽不足不提取")
    }

    // MARK: - 三层挂载身份

    func testMountIdentityKeyComposesProviderInstanceAndRawKey() {
        let identity = mount()
        XCTAssertEqual(identity.identityKey, "alist|asmrmoon.com|work|asmr1/RJ01728828",
                       "身份串为 providerID|instanceID|work|rawWorkKey")
        XCTAssertEqual(identity.identityKey, "\(ExternalSourceID.alistMoon)|work|\(identity.rawWorkKey)",
                       "前两段由 providerID|instanceID 组成")
    }

    func testMountIdentitySeparatesInstanceAndProvider() {
        let base = mount()
        let otherInstance = mount(instanceID: ExternalSourceID.alistGayInstance)
        let otherProvider = mount(providerID: ExternalSourceID.hentaiAsmrProvider)
        XCTAssertNotEqual(base.identityKey, otherInstance.identityKey, "仅 instanceID 不同 → 身份不同")
        XCTAssertNotEqual(base, otherInstance, "仅 instanceID 不同 → 挂载不相等")
        XCTAssertNotEqual(base.identityKey, otherProvider.identityKey, "仅 providerID 不同 → 身份不同")
        XCTAssertNotEqual(base, otherProvider, "仅 providerID 不同 → 挂载不相等")
        XCTAssertEqual(base, mount(), "字段全同 → 挂载相等")
    }

    func testPresentedTitlePrefersDisplayTitleThenLastPathComponent() {
        let cleaned = mount(rawWorkKey: "asmr1/RJ01728828", displayTitle: "晚晚 老婆系列")
        XCTAssertEqual(cleaned.presentedTitle, "晚晚 老婆系列", "displayTitle 优先")

        let rawFallback = mount(rawWorkKey: "asmr1/晚晚 老婆系列", displayTitle: nil)
        XCTAssertEqual(rawFallback.presentedTitle, "晚晚 老婆系列", "缺失 displayTitle 时取末段")

        let blankDisplay = mount(rawWorkKey: "asmr1/晚晚 老婆系列", displayTitle: "")
        XCTAssertEqual(blankDisplay.presentedTitle, "晚晚 老婆系列", "空 displayTitle 不覆盖末段")

        let noSeparator = mount(rawWorkKey: "asmr1", displayTitle: nil)
        XCTAssertEqual(noSeparator.presentedTitle, "asmr1", "无分隔符时整串即末段")

        let encoded = mount(rawWorkKey: "asmr1/%E6%99%9A%E6%99%9A", displayTitle: nil)
        XCTAssertEqual(encoded.presentedTitle, "%E6%99%9A%E6%99%9A", "原始名称中的百分号不是URI编码")

        for identity in [cleaned, rawFallback, blankDisplay, noSeparator, encoded] {
            XCTAssertFalse(identity.presentedTitle.isEmpty, "\(identity.rawWorkKey) 展示名不为空")
        }
    }

    func testWorkAndTrackRefIdentityKeysComposeAndStayDistinct() {
        let workRef = SourceWorkRef(descriptor: descriptor(), rawWorkKey: "asmr1/RJ01728828")
        XCTAssertEqual(workRef.identityKey, mount().identityKey, "作品身份串与挂载身份串一致")

        let otherWorkRef = SourceWorkRef(
            descriptor: descriptor(instanceID: ExternalSourceID.alistGayInstance),
            rawWorkKey: "asmr1/RJ01728828")
        XCTAssertNotEqual(workRef.identityKey, otherWorkRef.identityKey, "实例不同 → 作品身份不同")

        let trackRef = SourceTrackRef(work: workRef, rawTrackKey: "asmr1/RJ01728828/track:0")
        XCTAssertEqual(trackRef.identityKey,
                       "\(mount().identityKey)|track|asmr1/RJ01728828/track:0",
                       "轨道身份串与播放队列 id 同构")
        XCTAssertNotEqual(trackRef.identityKey,
                          SourceTrackRef(work: workRef, rawTrackKey: "asmr1/RJ01728828/track:1").identityKey,
                          "仅轨道键不同 → 轨道身份不同")
        XCTAssertNotEqual(trackRef.identityKey,
                          SourceTrackRef(work: otherWorkRef, rawTrackKey: "asmr1/RJ01728828/track:0").identityKey,
                          "作品身份不同 → 轨道身份不同")
    }

    // MARK: - 会话内 ID 分配

    func testIDAllocatorKeepsOneIDPerIdentity() throws {
        let allocator = ExternalWorkIDAllocator()
        let keyA = "alist|asmrmoon.com|work|asmr1/RJ01728828"
        let keyB = "alist|asmrmoon.com|work|asmr1/RJ01728829"

        let firstA = try XCTUnwrap(allocator.localID(for: keyA), "首次请求应分配 ID")
        XCTAssertEqual(allocator.localID(for: keyA), firstA, "同一身份重复请求返回同一 ID")
        XCTAssertEqual(allocator.assignedCount, 1, "重复请求不增加计数")

        let firstB = try XCTUnwrap(allocator.localID(for: keyB), "新身份应分配 ID")
        XCTAssertNotEqual(firstA, firstB, "不同身份分配不同 ID")
        XCTAssertEqual(allocator.assignedCount, 2, "assignedCount 只计不同身份")
        XCTAssertEqual(allocator.localID(for: keyB), firstB, "第二个身份同样稳定")
        XCTAssertEqual(allocator.assignedCount, 2, "再次命中不改变计数")
    }

    func testIDAllocatorStartsAboveAsmrOneIDRange() throws {
        let allocator = ExternalWorkIDAllocator()
        let first = try XCTUnwrap(allocator.localID(for: "alist|asmrmoon.com|work|a"))
        XCTAssertEqual(first, ExternalWorkIDAllocator.firstID, "首个 ID 等于号段起点")
        XCTAssertGreaterThanOrEqual(first, 1_000_000_000, "起点避开 asmr.one 的 6 位整数 ID 空间")
        XCTAssertEqual(allocator.localID(for: "alist|asmrmoon.com|work|b"),
                       ExternalWorkIDAllocator.firstID + 1, "后续 ID 按分配顺序递增")
    }

    // MARK: - 错误与展示名

    func testExternalSourceErrorEqualityAndDescriptions() {
        let cases: [ExternalSourceError] = [
            .providerUnavailable, .blockedByProtection, .workNotFound, .mediaNotFound,
            .signedURLExpired, .invalidResponse, .unsupportedMedia, .identityAllocationFailed,
            .remoteApplicationError(code: 500, message: "上游失败"),
            .remoteApplicationError(code: 500, message: "")
        ]
        for error in cases {
            XCTAssertFalse(error.errorDescription?.isEmpty ?? true, "\(error) 必须有可展示文案")
        }
        XCTAssertEqual(ExternalSourceError.workNotFound, .workNotFound, "同 case 相等")
        XCTAssertNotEqual(ExternalSourceError.workNotFound, .mediaNotFound, "不同 case 不等")
        XCTAssertEqual(ExternalSourceError.remoteApplicationError(code: 500, message: "x"),
                       .remoteApplicationError(code: 500, message: "x"), "code 与 message 相同则相等")
        XCTAssertNotEqual(ExternalSourceError.remoteApplicationError(code: 500, message: "x"),
                          .remoteApplicationError(code: 501, message: "x"), "code 不同不等")
        XCTAssertNotEqual(ExternalSourceError.remoteApplicationError(code: 500, message: "x"),
                          .remoteApplicationError(code: 500, message: "y"), "message 不同不等")
    }

    func testSourceIDDisplayAndBadgeNames() {
        XCTAssertEqual(ExternalSourceID.displayName(for: ExternalSourceID.alistMoon), "ASMRMOON.COM", "Moon 实例展示名")
        XCTAssertEqual(ExternalSourceID.displayName(for: ExternalSourceID.alistGay), "ASMRGAY.COM", "Gay 实例展示名")
        XCTAssertEqual(ExternalSourceID.displayName(for: ExternalSourceID.alistRainyAsmr), "RAINYASMR.COM", "RainyASMR 实例展示名")
        XCTAssertEqual(ExternalSourceID.displayName(for: ExternalSourceID.hentaiAsmr), "HENTAIASMR.MOE", "HentaiASMR 展示名")
        XCTAssertEqual(ExternalSourceID.displayName(for: ExternalSourceID.japaneseAsmr), "JAPANESEASMR.COM", "JapaneseASMR 展示名")
        XCTAssertEqual(ExternalSourceID.displayName(for: ExternalSourceID.asmrHentai), "ASMRHENTAI.NET", "ASMRHentai 展示名")
        XCTAssertEqual(ExternalSourceID.displayName(for: ExternalSourceID.asmr18Fans), "ASMR18.FANS", "ASMR18Fans 展示名")
        XCTAssertEqual(ExternalSourceID.badgeName(for: ExternalSourceID.alistMoon), "Moon", "角标短名")
        XCTAssertEqual(ExternalSourceID.badgeName(for: ExternalSourceID.alistGay), "Gay", "角标短名")
        XCTAssertEqual(ExternalSourceID.badgeName(for: ExternalSourceID.alistRainyAsmr), "RainyASMR", "角标短名")
        XCTAssertEqual(ExternalSourceID.badgeName(for: ExternalSourceID.hentaiAsmr), "HentaiASMR", "角标短名")
        XCTAssertEqual(ExternalSourceID.badgeName(for: ExternalSourceID.alistProvider), ExternalSourceID.alistProvider,
                       "只传 providerID 时未命中品牌名，回退为原值")
        XCTAssertEqual(ExternalSourceID.displayName(for: ExternalSourceID.jasmr), "JASMR.NET", "JASMR 展示名")
        XCTAssertEqual(ExternalSourceID.badgeName(for: ExternalSourceID.jasmr), "JASMR", "JASMR 角标短名")
        XCTAssertEqual(ExternalSourceID.pingSiteID(for: ExternalSourceID.jasmr), "jasmr")
        XCTAssertEqual(ExternalSourceID.pingSiteID(for: ExternalSourceID.alistMoon), "asmrmoon")
        XCTAssertEqual(ExternalSourceID.pingSiteID(for: ExternalSourceID.alistRainyAsmr), "rainyasmr")
        XCTAssertEqual(ExternalSourceID.defaultProviderID, ExternalSourceID.jasmr)
        XCTAssertEqual(ExternalSourceID.allProviderIDs, [ExternalSourceID.jasmr, ExternalSourceID.asmrHentai,
                                                        ExternalSourceID.asmr18Fans, ExternalSourceID.hentaiAsmr,
                                                        ExternalSourceID.japaneseAsmr,
                                                        ExternalSourceID.alistMoon,
                                                        ExternalSourceID.alistGay,
                                                        ExternalSourceID.alistRainyAsmr])
    }

    func testOpeningBrowserActivatesDefaultProviderWithoutOverridingChoicesWithinThePage() throws {
        let suite = "ExternalSourceIdentityTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let oldSettings = ExternalSourcesSettings(defaults: defaults)
        oldSettings.setSelectedProviderID(ExternalSourceID.alistMoon)
        oldSettings.setEnabled(false)

        let current = ExternalSourcesSettings(defaults: defaults)
        current.activateForBrowsing()
        XCTAssertTrue(current.isEnabled)
        XCTAssertEqual(current.selectedProviderID, ExternalSourceID.defaultProviderID)
        current.setSelectedProviderID(ExternalSourceID.alistGay)
        XCTAssertEqual(current.selectedProviderID, ExternalSourceID.alistGay)
        let reopened = ExternalSourcesSettings(defaults: defaults)
        XCTAssertEqual(reopened.selectedProviderID, ExternalSourceID.alistGay)
        reopened.activateForBrowsing()
        XCTAssertTrue(reopened.isEnabled)
        XCTAssertEqual(reopened.selectedProviderID, ExternalSourceID.defaultProviderID)
    }

    func testCanonicallyEquivalentRemoteNamesKeepDistinctReferencesAndLocalIDs() throws {
        let names = ["Caf\u{00E9}", "Cafe\u{0301}"]
        XCTAssertEqual(names[0], names[1], "夹具须在 Swift String 语义下等价")
        XCTAssertNotEqual(Data(names[0].utf8), Data(names[1].utf8))
        let mounts = names.map { mount(rawWorkKey: $0) }
        let works = names.map { SourceWorkRef(descriptor: descriptor(), rawWorkKey: $0) }
        let tracks = names.map { SourceTrackRef(work: works[0], rawTrackKey: $0 + ".mp3") }
        let nodeMounts = names.map { SourceTrackMount(rawTrackKey: $0 + ".mp3") }
        XCTAssertEqual(Set(mounts).count, 2)
        XCTAssertEqual(Set(works).count, 2)
        XCTAssertEqual(Set(tracks).count, 2)
        XCTAssertEqual(Set(nodeMounts).count, 2)
        XCTAssertEqual(Set(mounts.map(\.identityKey)).count, 2)
        let allocator = ExternalWorkIDAllocator()
        XCTAssertNotEqual(allocator.localID(for: mounts[0].identityKey), allocator.localID(for: mounts[1].identityKey))
        for original in tracks {
            let restored = try JSONDecoder().decode(SourceTrackRef.self, from: JSONEncoder().encode(original))
            XCTAssertEqual(Data(restored.rawTrackKey.utf8), Data(original.rawTrackKey.utf8))
            XCTAssertEqual(restored, original)
        }
    }

    func testLiteralIdentityDelimitersAndPercentEscapesCannotMergeDifferentTracks() {
        let first = SourceTrackRef(work: SourceWorkRef(descriptor: descriptor(), rawWorkKey: "a|track|b"),
                                   rawTrackKey: "c")
        let second = SourceTrackRef(work: SourceWorkRef(descriptor: descriptor(), rawWorkKey: "a"),
                                    rawTrackKey: "b|track|c")
        XCTAssertNotEqual(first.identityKey, second.identityKey)
        XCTAssertNotEqual(mount(rawWorkKey: "%7C").identityKey, mount(rawWorkKey: "|").identityKey)
        XCTAssertNotEqual(mount(rawWorkKey: "%C3%A9").identityKey, mount(rawWorkKey: "\u{00E9}").identityKey)
    }

    func testExternalNodesAndPlaybackTracksPreserveDistinctUnicodeFileKeys() throws {
        let paths = ["folder/Caf\u{00E9}.mp3", "folder/Cafe\u{0301}.mp3"]
        let identity = mount(rawWorkKey: "folder")
        let work = try Work(id: ExternalWorkIDAllocator.firstID, title: "Folder", sourceMount: identity)
        let nodes = try paths.map {
            try TrackNode(type: .audio, title: $0, hash: $0,
                          sourceTrackMount: SourceTrackMount(rawTrackKey: $0))
        }
        let tracks = try nodes.map { node in
            let ref = SourceTrackRef(work: SourceWorkRef(descriptor: descriptor(), rawWorkKey: "folder"),
                                     rawTrackKey: try XCTUnwrap(node.hash))
            return try XCTUnwrap(AudioTrack.external(from: node, work: work, mount: identity,
                                                     capabilities: .readOnlyExternal, workTitle: work.title,
                                                     sourceTrackRef: ref))
        }
        XCTAssertEqual(Set(nodes.map(\.id)).count, 2)
        XCTAssertEqual(Set(tracks.map(\.id)).count, 2)
        XCTAssertEqual(Set(nodes).count, 2)
        for (index, track) in tracks.enumerated() {
            XCTAssertEqual(Data(try XCTUnwrap(track.hash).utf8), Data(paths[index].utf8))
            XCTAssertEqual(track.id, track.sourceTrackRef?.identityKey)
        }
        let official = try TrackNode(type: .audio, title: paths[0], hash: paths[0])
        XCTAssertEqual(official.id, paths[0], "官方节点的既有身份规则保持不变")
    }

    func testExternalDirectoryRefreshKeepsExactUnicodeFolderAndRejectsLookalikeReplacement() throws {
        let keys = ["Caf\u{00E9}", "Cafe\u{0301}"]
        let folders = try keys.map {
            try TrackNode(type: .folder, title: $0, hash: "dir:\($0)", children: [],
                          sourceTrackMount: SourceTrackMount(rawTrackKey: $0))
        }
        XCTAssertEqual(TrackNode.rebasedDirectoryPath([0], from: folders, in: [folders[1], folders[0]]), [1])
        XCTAssertEqual(TrackNode.rebasedDirectoryPath([0], from: folders, in: [folders[1]]), [],
                       "旧目录删除后不能跳入仅Unicode外观相同的另一个目录")
    }

    func testExternalSourcesDefaultsPlacementAndProviderReordering() throws {
        let suite = "ExternalSourceIdentityTests.placement.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = ExternalSourcesSettings(defaults: defaults)
        XCTAssertTrue(settings.isEnabled, "外源网站默认处于启用状态")
        XCTAssertEqual(settings.entryPlacement, .settings, "默认挂载于设置半屏")
        XCTAssertFalse(settings.isHomeEntryAvailable)
        XCTAssertFalse(settings.isHomeExternalActive)
        XCTAssertEqual(settings.orderedProviderIDs, ExternalSourceID.allProviderIDs)

        settings.setEntryPlacement(.home)
        XCTAssertTrue(settings.isHomeEntryAvailable)
        settings.selectHomeProvider(ExternalSourceID.alistMoon)
        XCTAssertTrue(settings.isHomeExternalActive)
        XCTAssertEqual(settings.activeHomeProviderID, ExternalSourceID.alistMoon)

        // 切回设置模式或关闭总开关时应清除主页激活外源
        settings.setEntryPlacement(.settings)
        XCTAssertFalse(settings.isHomeExternalActive)
        XCTAssertNil(settings.activeHomeProviderID)

        settings.setEntryPlacement(.home)
        settings.selectHomeProvider(ExternalSourceID.alistGay)
        settings.clearHomeSelection()
        XCTAssertNil(settings.activeHomeProviderID)

        let secondID = settings.orderedProviderIDs[1]
        settings.moveProviders(fromOffsets: IndexSet(integer: 0), toOffset: 2)
        XCTAssertEqual(settings.orderedProviderIDs[0], secondID)

        let reloaded = ExternalSourcesSettings(defaults: defaults)
        XCTAssertEqual(reloaded.orderedProviderIDs, settings.orderedProviderIDs)
        XCTAssertEqual(reloaded.entryPlacement, .home)

        // 验证切换至 Exosite 统一入口时能优先保留最近站点或首站
        reloaded.clearHomeSelection()
        reloaded.setSelectedProviderID(ExternalSourceID.japaneseAsmr)
        reloaded.selectPreferredHomeProvider()
        XCTAssertEqual(reloaded.activeHomeProviderID, ExternalSourceID.japaneseAsmr)
    }

    func testSingleSiteCardHidesRedundantSourceBadgeWhileMultiSourceKeepsIt() throws {
        let m = mount(
            rawWorkKey: "asmr1/2608",
            catalogRJ: nil,
            displayTitle: "2608",
            sourceBadge: ExternalSourceID.badgeName(for: ExternalSourceID.alistMoon)
        )
        let work = try Work(id: ExternalWorkIDAllocator.firstID, title: "Folder 2608", sourceMount: m)
        XCTAssertEqual(work.displayId, "Moon · 2608")
        XCTAssertEqual(work.cardDisplayId(hidesSourceBadge: false), "Moon · 2608")
        XCTAssertEqual(work.cardDisplayId(hidesSourceBadge: true), "2608")

        let rjMount = mount(rawWorkKey: "asmr1/RJ01728828", catalogRJ: "RJ01728828")
        let rjWork = try Work(
            id: ExternalWorkIDAllocator.firstID + 1,
            title: "Work",
            sourceId: "RJ01728828",
            sourceMount: rjMount
        )
        XCTAssertEqual(rjWork.cardDisplayId(hidesSourceBadge: true), "RJ01728828")
    }

    func testPerProviderLastViewedWorkRemainsIsolatedAcrossProviderSwitches() throws {
        let suite = "ExternalSourceIdentityTests.resume.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = ExternalSourcesSettings(defaults: defaults)
        let registry = ExternalSourceRegistry(settings: settings)
        let vm = ExternalSourcesViewModel(
            registry: registry,
            settings: settings,
            initialProviderID: ExternalSourceID.jasmr
        )

        let jasmrMount = mount(
            providerID: ExternalSourceID.jasmrProvider,
            instanceID: ExternalSourceID.jasmrInstance,
            rawWorkKey: "post:101",
            catalogRJ: "RJ01000001"
        )
        let jasmrWork = try Work(id: ExternalWorkIDAllocator.firstID, title: "JASMR Work", sourceMount: jasmrMount)
        vm.recordOpenedWork(jasmrWork)
        XCTAssertEqual(vm.lastViewedWork?.title, "JASMR Work")

        vm.beginProviderSwitch(ExternalSourceID.alistMoon)
        XCTAssertNil(vm.lastViewedWork, "切换到其他外源站点时不得泄露前一站点的继续查看作品")

        let moonWork = try Work(
            id: ExternalWorkIDAllocator.firstID + 1,
            title: "Moon Work",
            sourceMount: mount(rawWorkKey: "moon/1", catalogRJ: nil, displayTitle: "MoonItem")
        )
        vm.recordOpenedWork(moonWork)
        XCTAssertEqual(vm.lastViewedWork?.title, "Moon Work")

        vm.beginProviderSwitch(ExternalSourceID.jasmr)
        XCTAssertEqual(vm.lastViewedWork?.title, "JASMR Work", "切回原站点后应恢复该站点各自记录的作品")
    }
}
