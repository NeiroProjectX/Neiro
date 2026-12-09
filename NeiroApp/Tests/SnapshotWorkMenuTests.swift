import XCTest
@testable import Neiro

/// 快照行长按菜单纯决策回归测试。
/// 覆盖 `SnapshotWorkMenu` 的纯函数：RJ 番号校验、动作是否需完整 Work、
/// generation/取消守卫（防迟到错绑）、favourite 动态文案/图标/禁用态。
/// 不覆盖剪贴板或网络加载，只验证菜单决策。
final class SnapshotWorkMenuTests: XCTestCase {

    // MARK: - hasRealRJ（与 WorkContextActionRouter 一致的校验，禁内部 id 冒充）

    func testHasRealRJStandard6Digits() {
        XCTAssertTrue(SnapshotWorkMenu.hasRealRJ("RJ016572"))
    }

    func testHasRealRJStandard8Digits() {
        XCTAssertTrue(SnapshotWorkMenu.hasRealRJ("RJ01657200"))
    }

    func testHasRealRJCaseInsensitive() {
        XCTAssertTrue(SnapshotWorkMenu.hasRealRJ("rj01657200"))
    }

    func testHasRealRJTrimsWhitespace() {
        XCTAssertTrue(SnapshotWorkMenu.hasRealRJ("  RJ01657200  "))
    }

    func testHasRealRJRejectsTooFewDigits() {
        XCTAssertFalse(SnapshotWorkMenu.hasRealRJ("RJ123"))
    }

    func testHasRealRJRejectsTooManyDigits() {
        XCTAssertFalse(SnapshotWorkMenu.hasRealRJ("RJ123456789"))
    }

    func testHasRealRJRejectsNonRJ() {
        XCTAssertFalse(SnapshotWorkMenu.hasRealRJ("abc123"))
    }

    func testHasRealRJRejectsEmpty() {
        XCTAssertFalse(SnapshotWorkMenu.hasRealRJ(""))
    }

    func testHasRealRJRejectsNil() {
        XCTAssertFalse(SnapshotWorkMenu.hasRealRJ(nil))
    }

    func testHasRealRJRejectsWhitespaceOnly() {
        XCTAssertFalse(SnapshotWorkMenu.hasRealRJ("   "))
    }

    // MARK: - requiresFullWork（favourite/mark/addToPlaylist 需 Work；copy 不需）

    func testRequiresFullWorkFavourite() {
        XCTAssertTrue(SnapshotWorkMenu.requiresFullWork(.favourite))
    }

    func testRequiresFullWorkMark() {
        XCTAssertTrue(SnapshotWorkMenu.requiresFullWork(.mark))
    }

    func testRequiresFullWorkAddToPlaylist() {
        XCTAssertTrue(SnapshotWorkMenu.requiresFullWork(.addToPlaylist))
    }

    func testRequiresFullWorkCopyTitleFalse() {
        XCTAssertFalse(SnapshotWorkMenu.requiresFullWork(.copyTitle))
    }

    func testRequiresFullWorkCopyRJFalse() {
        XCTAssertFalse(SnapshotWorkMenu.requiresFullWork(.copyRJ))
    }

    // MARK: - shouldApplyLoadResult（generation/取消守卫，防迟到错绑）

    func testShouldApplyLoadResultMatchingGenerationNotCancelled() {
        XCTAssertTrue(SnapshotWorkMenu.shouldApplyLoadResult(generation: 3, currentGeneration: 3, isCancelled: false))
    }

    func testShouldApplyLoadResultStaleGenerationRejected() {
        XCTAssertFalse(SnapshotWorkMenu.shouldApplyLoadResult(generation: 1, currentGeneration: 3, isCancelled: false))
    }

    func testShouldApplyLoadResultCancelledRejected() {
        XCTAssertFalse(SnapshotWorkMenu.shouldApplyLoadResult(generation: 3, currentGeneration: 3, isCancelled: true))
    }

    func testShouldApplyLoadResultFutureGenerationRejected() {
        XCTAssertFalse(SnapshotWorkMenu.shouldApplyLoadResult(generation: 5, currentGeneration: 3, isCancelled: false))
    }

    /// 切到另一行后旧结果应被丢弃：第一次 gen=1，切行后 gen=2，旧 gen=1 结果到达时 current=2 → 丢弃。
    func testShouldApplyLoadResultSwitchingRowDiscardsStale() {
        var current = 0
        current += 1  // 第一行 favourite，gen=1
        let gen1 = current
        current += 1  // 切到第二行，gen=2
        let _ = current
        // 第一行旧结果到达时 current 已是 2 → 丢弃（防错绑到第二行）
        XCTAssertFalse(SnapshotWorkMenu.shouldApplyLoadResult(generation: gen1, currentGeneration: current, isCancelled: false))
    }

    // MARK: - 收藏文案、图标与禁用态

    func testFavouriteLabelResolvedCollected() {
        let r = SnapshotWorkMenu.favouriteLabelResolved(isFavourite: true, inProgress: false, isVerifyingAccount: false)
        XCTAssertEqual(r.title, "取消收藏")
        XCTAssertEqual(r.image, "heart.fill")
        XCTAssertFalse(r.disabled)
    }

    func testFavouriteLabelResolvedNotCollected() {
        let r = SnapshotWorkMenu.favouriteLabelResolved(isFavourite: false, inProgress: false, isVerifyingAccount: false)
        XCTAssertEqual(r.title, "收藏作品")
        XCTAssertEqual(r.image, "heart")
        XCTAssertFalse(r.disabled)
    }

    /// 未知收藏状态（nil）按未收藏渲染，可点击触发 load-then-toggle。
    func testFavouriteLabelResolvedUnknownTreatedAsNotCollected() {
        let r = SnapshotWorkMenu.favouriteLabelResolved(isFavourite: nil, inProgress: false, isVerifyingAccount: false)
        XCTAssertEqual(r.title, "收藏作品")
        XCTAssertEqual(r.image, "heart")
        XCTAssertFalse(r.disabled)
    }

    func testFavouriteLabelResolvedInProgressDisabled() {
        let r = SnapshotWorkMenu.favouriteLabelResolved(isFavourite: false, inProgress: true, isVerifyingAccount: false)
        XCTAssertTrue(r.disabled)
    }

    func testFavouriteLabelResolvedRestoringDisabled() {
        let r = SnapshotWorkMenu.favouriteLabelResolved(isFavourite: false, inProgress: false, isVerifyingAccount: true)
        XCTAssertTrue(r.disabled)
    }

    func testFavouriteLabelResolvedAuthenticatingDisabled() {
        let r = SnapshotWorkMenu.favouriteLabelResolved(isFavourite: true, inProgress: false, isVerifyingAccount: true)
        XCTAssertTrue(r.disabled)
    }

    /// 未登录/过期必须可点击（不禁用），以弹 LoginPromptFloatingCard。
    func testFavouriteLabelResolvedLoggedOutNotDisabled() {
        let r = SnapshotWorkMenu.favouriteLabelResolved(isFavourite: false, inProgress: false, isVerifyingAccount: false)
        XCTAssertFalse(r.disabled)
    }

    func testFavouriteLabelResolvedExpiredNotDisabled() {
        let r = SnapshotWorkMenu.favouriteLabelResolved(isFavourite: true, inProgress: false, isVerifyingAccount: false)
        XCTAssertFalse(r.disabled)
    }

    // MARK: - 缓存命中优先与离线快照屏蔽判定

    func testEffectiveCachedWorkPrefersLoadedCacheOverPlayerCache() {
        let loaded = Work.seedPlaceholder(id: 1001, title: "Loaded", sourceId: "RJ01001001")
        let playerCached = Work.seedPlaceholder(id: 1001, title: "PlayerCached", sourceId: "RJ01001001")
        let resolved = SnapshotWorkMenu.effectiveCachedWork(
            workID: 1001,
            loadedCache: [1001: loaded],
            playerCached: playerCached
        )
        XCTAssertEqual(resolved?.title, "Loaded")

        let fallback = SnapshotWorkMenu.effectiveCachedWork(
            workID: 1001,
            loadedCache: [:],
            playerCached: playerCached
        )
        XCTAssertEqual(fallback?.title, "PlayerCached")
    }

    @MainActor
    func testBlocklistSnapshotMatchesWorkIDAndSourceID() throws {
        let suite = "SnapshotWorkMenuTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = BlocklistStore(defaults: defaults, key: "test.blocklist")
        let work = Work.seedPlaceholder(id: 4242, title: "Snapshot Blocked", sourceId: "RJ01234567")
        try store.blockWork(work)

        XCTAssertTrue(store.isBlocked(workID: 4242, sourceID: nil, circleName: nil))
        XCTAssertTrue(store.isBlocked(workID: 9999, sourceID: "rj01234567", circleName: nil))
        XCTAssertFalse(store.isBlocked(workID: 9999, sourceID: "RJ09999999", circleName: nil))
    }
}
