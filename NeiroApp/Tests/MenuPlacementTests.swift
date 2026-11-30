import XCTest
@testable import Neiro

/// 锚定菜单的摆位是纯几何计算，可以脱离 UIKit 呈现层直接断言。
///
/// 这条断言来自一次具体的观感反馈："弹层离触发它的那一行太远"。
/// 根因不是间距太大，而是菜单**整个落在触发行下方**，视觉重心跑到了下一区块上：
/// 按设置页"界面语言"实测像素反推，行底边约 190pt、菜单顶边约 193pt，间隙已经只有 3pt。
/// 系统菜单（含本应用里被认可的那个"⋯"菜单）是**盖住触发元素下边缘**展开的，
/// 所以现在统一改成轻微重叠。这里钉住四件事：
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

    /// 复现观感反馈里的具体场景：设置页"界面语言"那一行靠近顶部，
    /// 菜单是一个 4 项（约 206pt 高）的列表。它必须紧贴该行，
    /// 而不是因为居中兜底把顶边顶到上一张卡片上。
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
