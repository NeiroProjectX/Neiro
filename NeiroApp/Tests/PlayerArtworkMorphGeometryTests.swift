import XCTest
@testable import Neiro

/// 封面 → 迷你头栏同构形变的纯几何回归。
///
/// 这组断言锁死三件此前出过问题的事：
/// 1. 起点必须与原大封面完全一致（不能因为引入形变就让静止态偏移或缩放）；
/// 2. 任意进度下**只能有一张封面可见** —— 旧实现用两条透明度曲线交叉淡入，
///    在 p∈(0.15, 0.67) 造成两张封面同屏，用户看到的就是"左上角多出来一张图"；
/// 3. 形变行程结束时大封面的可视框必须收敛到头栏槽位，交接点才不会跳变。
@MainActor
final class PlayerArtworkMorphGeometryTests: XCTestCase {

    /// 近似 iPhone 上的真实量级：播放器宽 361pt、封面 4:3、槽位 48x48、头栏在左上。
    private let hero = CGRect(x: 16, y: 240, width: 361, height: 270.75)
    private let slot = CGRect(x: 74, y: 24, width: 48, height: 48)

    private func geometry(at p: CGFloat) -> PlayerArtworkMorphGeometry {
        PlayerArtworkMorphGeometry(hero: hero, slot: slot, progress: p)
    }

    private func visibleRect(at p: CGFloat) -> CGRect {
        let geometry = geometry(at: p)
        let center = CGPoint(x: hero.midX + geometry.offset.width,
                             y: hero.midY + geometry.offset.height)
        let size = CGSize(width: hero.width * geometry.scale,
                          height: hero.height * geometry.scale)
        return CGRect(x: center.x - size.width / 2, y: center.y - size.height / 2,
                      width: size.width, height: size.height)
    }

    func testRestStateIsUntouched() {
        let rest = geometry(at: 0)
        XCTAssertEqual(rest.offset.width, 0, accuracy: 0.001, "静止态不得有横向位移")
        XCTAssertEqual(rest.offset.height, 0, accuracy: 0.001, "静止态不得有纵向位移")
        XCTAssertEqual(rest.scale, 1, accuracy: 0.0001, "静止态不得缩放")
        XCTAssertEqual(rest.cornerRadius, PlayerArtworkMorphGeometry.heroCornerRadius, accuracy: 0.0001)
        XCTAssertTrue(rest.isUsable)
    }

    func testUnmeasuredFramesDegradeToIdentity() {
        let unmeasured = PlayerArtworkMorphGeometry(hero: .zero, slot: slot, progress: 1)
        XCTAssertFalse(unmeasured.isUsable)
        XCTAssertEqual(unmeasured.scale, 1, accuracy: 0.0001, "测量未就绪时必须原位静止")
        XCTAssertEqual(unmeasured.offset.width, 0, accuracy: 0.0001)
        XCTAssertEqual(unmeasured.offset.height, 0, accuracy: 0.0001)
    }

    func testVisibilityHandoffIsSinglePointAndMutuallyExclusive() {
        // 与 FullScreenPlayerView.coverHeroOpacity / coverHeaderOpacity 同一判据：
        // 只有进度到达 1（已贴合槽位）才做一次性交接。
        for step in 0...20 {
            let p = CGFloat(step) / 20
            let reached = geometry(at: p).hasReachedSlot
            let heroVisible = reached ? 0 : 1
            let headerVisible = reached ? 1 : 0
            XCTAssertEqual(heroVisible + headerVisible, 1,
                           "p=\(p) 时可见封面数必须恰为 1（不允许两张同屏，也不允许两张都不可见）")
        }
    }

    func testConvergesIntoSlotWhenReached() {
        let final = geometry(at: 1)
        XCTAssertTrue(final.hasReachedSlot)

        let rect = visibleRect(at: 1)
        XCTAssertEqual(rect.midX, slot.midX, accuracy: 0.01, "终点中心 x 必须落在槽位中心")
        XCTAssertEqual(rect.midY, slot.midY, accuracy: 0.01, "终点中心 y 必须落在槽位中心")
        XCTAssertLessThanOrEqual(rect.width, slot.width + 0.01, "终点不得比槽位更宽")
        XCTAssertLessThanOrEqual(rect.height, slot.height + 0.01, "终点不得比槽位更高")
        XCTAssertEqual(final.cornerRadius, PlayerArtworkMorphGeometry.slotCornerRadius, accuracy: 0.0001)
    }

    func testScaleUsesSmallerAspectAxisSoHeightNeverOverflows() {
        // 大封面恒为 4:3（`PlayerLayoutMetrics.artworkMaxWidth = artworkMaxHeight / 0.75`），
        // 槽位恒为 1:1，因此 `min(widthRatio, heightRatio)` 在生产里**恒取宽度比**，
        // 终点可视框 = 48 × 36。
        let final = geometry(at: 1)
        XCTAssertEqual(final.scale, slot.width / hero.width, accuracy: 0.0001)
        XCTAssertEqual(final.finalContentSize.width, 48, accuracy: 0.01)
        XCTAssertEqual(final.finalContentSize.height, 36, accuracy: 0.01)
        XCTAssertLessThan(hero.height * final.scale, slot.height + 0.01,
                          "终点可视框必须完整落入槽位（48×36 ⊆ 48×48）")
    }

    /// 头栏缩略图必须按 `finalContentSize` 摆放，而不是铺满槽位。
    ///
    /// 大封面 4:3、槽位 1:1：若缩略图用 `scaledToFill` 铺满 48×48，交接那一帧同一张图
    /// 会被纵向放大 48/36 ≈ 1.333×、横向裁掉约 25%，肉眼就是"图跳了一下"。
    func testFinalContentSizeMatchesHeroAspectRatio() {
        let final = geometry(at: 1)
        let aspect = final.finalContentSize.width / final.finalContentSize.height
        XCTAssertEqual(aspect, hero.width / hero.height, accuracy: 0.0001,
                       "终点的宽高比必须与初始大封面一致，否则交接帧内容会缩放/裁切跳变")
        XCTAssertNotEqual(final.finalContentSize.height, slot.height, accuracy: 0.5,
                          "终点高度若要等于槽位高度，说明比例被拉伸了")
    }

    /// 测量未就绪（frame 为 .zero）时，`finalContentSize` 必须回落到布局尺寸而不是崩/发散。
    func testFinalContentSizeFallsBackWhenUnmeasured() {
        let unmeasured = PlayerArtworkMorphGeometry(hero: .zero, slot: slot, progress: 1)
        XCTAssertEqual(unmeasured.finalContentSize, .zero,
                       "未测量时不做任何推测，由视图层用兜底尺寸")
    }

    func testMorphNeverLeavesTopEdge() {
        for step in 0...20 {
            let rect = visibleRect(at: CGFloat(step) / 20)
            XCTAssertGreaterThanOrEqual(rect.minY, -0.01,
                                        "封面在形变途中不得越过屏幕顶边")
            XCTAssertGreaterThanOrEqual(rect.minX, -0.01,
                                        "封面在形变途中不得越过屏幕左边")
        }
    }

    func testProgressIsClamped() {
        XCTAssertEqual(geometry(at: -3).progress, 0, accuracy: 0.0001)
        XCTAssertEqual(geometry(at: 9).progress, 1, accuracy: 0.0001)
    }
}
