import XCTest
@testable import Neiro

/// 锚定菜单的摆位是纯几何计算，可以脱离 UIKit 呈现层直接断言。
///
/// 菜单展开时贴合触发元素边缘（允许轻微重叠），避免视觉重心偏移至相邻区块；验证四项约束：
///   1. 下方放得下 → 顶边压在来源底边附近（允许小幅重叠，不得明显分离）；
///   2. 下方放不下、上方放得下 → 压在来源顶边附近；
///   3. 两侧都放不下 → 仍环绕来源，不得被钳制到屏幕边缘；
///   4. 水平方向居中于来源且不越界。
final class MenuPlacementTests: XCTestCase {
    private let screen = CGRect(x: 0, y: 0, width: 390, height: 844)
    /// 可用区与生产一致：安全区 + 12pt 内缩。
    private var available: CGRect { screen.insetBy(dx: 12, dy: 12) }
    /// 允许的"相邻"范围：负值表示允许盖住来源，正值表示允许留缝。
    /// 取 8pt —— 比行内边距（12pt）小，因此不会压到正文，也不会看起来分离。
    private let adjacency: CGFloat = 8

    private func placement(anchorY: CGFloat, anchorHeight: CGFloat = 60) -> NeiroAnchoredMenuPlacement {
        NeiroAnchoredMenuPlacement(
            anchor: CGRect(x: 20, y: anchorY, width: 350, height: anchorHeight),
            bounds: available)
    }

    /// 下方放得下：菜单顶边必须贴住（可轻微盖住）来源底边。
    func testMenuSitsAdjacentBelowTheSourceWhenItFits() {
        let placement = placement(anchorY: 100)
        let frame = placement.anchoredFrame(for: CGSize(width: 240, height: 200))
        let delta = frame.minY - placement.anchor.maxY
        XCTAssertLessThanOrEqual(abs(delta), adjacency,
                                 "菜单顶边应贴着来源底边（可轻微盖住），实际偏差 \(delta)")
    }

    /// 下方放不下、上方放得下：必须翻到上方并贴住来源顶边。
    func testMenuFlipsAboveAndStaysAdjacentWhenBelowDoesNotFit() {
        let placement = placement(anchorY: 760, anchorHeight: 60)
        let frame = placement.anchoredFrame(for: CGSize(width: 240, height: 200))
        let delta = placement.anchor.minY - frame.maxY
        XCTAssertLessThanOrEqual(abs(delta), adjacency,
                                 "上翻后应贴着来源顶边，实际偏差 \(delta)")
        XCTAssertLessThanOrEqual(frame.maxY, placement.anchor.minY + adjacency,
                                 "应排在来源上方")
    }

    /// 两侧都放不下：菜单必须仍然环绕来源，**不得**被钳制到屏幕边缘或漂到远端。
    func testMenuStaysAroundTheSourceWhenNeitherSideFits() {
        let placement = placement(anchorY: 400, anchorHeight: 60)
        let frame = placement.anchoredFrame(for: CGSize(width: 240, height: 600))
        XCTAssertTrue(frame.contains(CGPoint(x: frame.midX, y: placement.anchor.midY)),
                      "无法贴边时应居中在来源上，菜单必须仍然包住来源中点")
        XCTAssertLessThanOrEqual(frame.height, placement.bounds.height + 8,
                                 "菜单高度不得超过可用区太多")
        XCTAssertGreaterThanOrEqual(frame.minY, placement.bounds.minY - 8)
        XCTAssertLessThanOrEqual(frame.maxY, placement.bounds.maxY + 8)
    }

    /// 高度超过可用区时必须先压到可用高度，否则居中兜底会被钳制推到顶边。
    func testOversizedMenuIsClampedToTheAvailableHeight() {
        let placement = placement(anchorY: 400, anchorHeight: 60)
        let frame = placement.anchoredFrame(for: CGSize(width: 240, height: 5_000))
        XCTAssertLessThanOrEqual(frame.height, placement.bounds.height)
        XCTAssertTrue(frame.contains(CGPoint(x: frame.midX, y: placement.anchor.midY)),
                      "超高菜单压到可用高度后仍应环绕来源")
    }

    /// 验证靠近顶部的设置行（如"界面语言"）在下方空间充足时将 4 项菜单紧贴展开于下方，而非误上移。
    func testLanguageRowMenuAppearsDirectlyUnderTheRow() {
        // 该行的实际几何：导航与"界面"小标题之后，约 y=120…181。
        let row = CGRect(x: 16, y: 120, width: 358, height: 69)
        let placement = NeiroAnchoredMenuPlacement(anchor: row, bounds: available)
        let frame = placement.anchoredFrame(for: CGSize(width: 240, height: 206))
        let delta = frame.minY - row.maxY
        XCTAssertLessThanOrEqual(abs(delta), adjacency,
                                 "菜单应贴在\"界面语言\"那一行下方，实际偏差 \(delta)")
        XCTAssertLessThanOrEqual(frame.maxY, available.maxY + 0.5,
                                 "菜单仍需落在可用区内")
    }

    /// 水平方向仍然居中于来源，且不越出可用区。
    func testMenuStaysHorizontallyCentredAndInsideBounds() {
        for anchorX in [20.0, 200.0, 360.0] {
            let anchor = CGRect(x: anchorX, y: 300, width: 40, height: 44)
            let placement = NeiroAnchoredMenuPlacement(anchor: anchor, bounds: available)
            let frame = placement.anchoredFrame(for: CGSize(width: 240, height: 120))
            XCTAssertGreaterThanOrEqual(frame.minX, available.minX - 0.5)
            XCTAssertLessThanOrEqual(frame.maxX, available.maxX + 0.5)
            XCTAssertEqual(frame.midX, min(max(anchor.midX, available.minX + frame.width / 2),
                                           available.maxX - frame.width / 2), accuracy: 0.5)
        }
    }
}
