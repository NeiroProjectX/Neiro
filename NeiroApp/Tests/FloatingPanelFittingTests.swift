import SwiftUI
import UIKit
import XCTest
import Observation
@testable import Neiro

@MainActor @Observable
private final class FloatingPanelFocusModel {
    var visibleHeight: CGFloat = 600
    var draft = "原稿"
    let panel = FloatingPanelCoordinator()
}

@MainActor
final class FloatingPanelFittingTests: XCTestCase {
    func testFocusedDraftSurvivesNaturalMiddleScrollAndWholePanelScroll() async throws {
        let model = FloatingPanelFocusModel()
        let markers = Markers()
        let ready = expectation(description: "Editable panel appeared")
        let root = UIHostingController(rootView: FocusFixture(model: model, markers: markers)
            .onAppear { ready.fulfill() })
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousKeyWindow = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 320, height: 700)
        window.rootViewController = root
        window.makeKeyAndVisible()
        defer {
            window.endEditing(true)
            window.isHidden = true
            window.rootViewController = nil
            previousKeyWindow?.makeKey()
        }
        root.view.frame = window.bounds
        root.view.layoutIfNeeded()
        await fulfillment(of: [ready], timeout: 3)
        let panelView = try XCTUnwrap(markers.panels.first { $0.window === window && $0.bounds.height > 0 })
        let initial = try XCTUnwrap(visibleTextFields(in: root.view, panel: panelView, window: window).first)
        XCTAssertTrue(initial.becomeFirstResponder())
        initial.text = "连续编辑的草稿"
        initial.sendActions(for: .editingChanged)
        try await waitForLayout { model.draft == "连续编辑的草稿" }

        for limit in [CGFloat(270), 80] {
            model.visibleHeight = limit
            root.view.setNeedsLayout()
            root.view.layoutIfNeeded()
            try await waitForLayout {
                abs(panelView.bounds.height - limit) <= 1
                    && !visibleTextFields(in: root.view, panel: panelView, window: window).isEmpty
            }
            let visible = visibleTextFields(in: root.view, panel: panelView, window: window)
            XCTAssertEqual(visible.count, 1, "不以隐藏的旧 TextField 冒充当前输入框")
            let field = try XCTUnwrap(visible.first)
            XCTAssertTrue(field.isFirstResponder, "切换到\(limit)pt可见区不应丢失输入焦点")
            XCTAssertEqual(field.text, model.draft)
            let nextDraft = model.draft + "·\(Int(limit))"
            field.text = nextDraft
            field.sendActions(for: .editingChanged)
            try await waitForLayout { model.draft == nextDraft }
        }
        XCTAssertEqual(model.draft, "连续编辑的草稿·270·80")
    }

    func testShortFormKeepsNaturalHeightWithoutScrollableBlankSpace() async throws {
        let markers = Markers()
        let panel = CompactFormPanel(title: "短表单", footer: AnyView(saveFooter(markers))) {
            Text("只有一行内容").frame(height: 44)
        }
        try await withPanel(panel, visibleHeight: 600, markers: markers) { root, panelView, footer in
            XCTAssertLessThan(panelView.bounds.height, 260)
            XCTAssertTrue(panelView.bounds.contains(footer.convert(footer.bounds, to: panelView)))
            XCTAssertFalse(scrollViews(in: root.view).contains { $0.contentSize.height > $0.bounds.height + 1 })
        }
    }

    func testThreeRowsStillScrollWhenKeyboardAndErrorLeaveLittleSpace() async throws {
        let markers = Markers()
        let panel = ScrollablePickerPanel(title: "添加标签", footer: AnyView(
            VStack(spacing: 8) {
                Text("上次提交失败，请检查网络后重试。").font(.caption)
                saveFooter(markers)
            }
        )) {
            TextField("搜索", text: .constant("")).frame(height: 44)
        } content: {
            VStack(spacing: 0) {
                ForEach(0..<3) { index in Text("候选项 \(index)").frame(maxWidth: .infinity, minHeight: 44) }
            }
        }
        // 头尾之外保留至少一行命中区；极小余量由整卡滚动用例单独覆盖。
        try await withPanel(panel, visibleHeight: 270, markers: markers) { root, panelView, footer in
            XCTAssertLessThanOrEqual(panelView.bounds.height, 271)
            let footerFrame = footer.convert(footer.bounds, to: panelView)
            XCTAssertGreaterThanOrEqual(footerFrame.minY, -1)
            XCTAssertLessThanOrEqual(footerFrame.maxY, panelView.bounds.height + 1)
            XCTAssertTrue(scrollViews(in: root.view).contains { $0.contentSize.height > $0.bounds.height + 1 })
        }
    }

    func testOversizedHeaderAndFooterScrollAsAWholeAtEveryTextSize() async throws {
        for textSize in [DynamicTypeSize.large, .accessibility2, .accessibility5] {
            let markers = Markers()
            let panel = CompactFormPanel(title: "编辑评论与长错误说明", footer: AnyView(
                VStack(spacing: 8) {
                    Text("网络操作失败，输入的评论已经保留，请重试保存。").font(.body)
                    saveFooter(markers)
                }
            )) {
                TextEditor(text: .constant("保留已有评论内容")).frame(height: 96)
            }
            .environment(\.dynamicTypeSize, textSize)
            try await withPanel(panel, visibleHeight: 80, markers: markers) { root, panelView, footer in
                XCTAssertLessThanOrEqual(panelView.bounds.height, 81)
                let outerScroll = try XCTUnwrap(scrollViews(in: root.view).first)
                XCTAssertGreaterThan(outerScroll.contentSize.height, outerScroll.bounds.height)
                let bottom = max(-outerScroll.adjustedContentInset.top,
                                 outerScroll.contentSize.height - outerScroll.bounds.height + outerScroll.adjustedContentInset.bottom)
                outerScroll.setContentOffset(CGPoint(x: 0, y: bottom), animated: false)
                root.view.layoutIfNeeded()
                let footerFrame = footer.convert(footer.bounds, to: panelView)
                XCTAssertLessThanOrEqual(footerFrame.maxY, panelView.bounds.height + 1,
                                        "即使头尾大于窗口，保存也必须能滚到可见位置")
                XCTAssertGreaterThan(footerFrame.maxY, 0)
            }
        }
    }

    func testTenPointRemainderUsesWholePanelScrollButEmptyBodyAddsNoMinimum() async throws {
        for contentHeight in [CGFloat(100), 0] {
            let markers = Markers()
            let panel = FittingPanelSections(width: 288, maximumHeight: 114) {
                Color.clear.frame(height: 60)
            } content: {
                Text("正文需要可读可操作的空间").frame(height: contentHeight)
            } footer: {
                saveFooter(markers)
            }
            try await withPanel(panel, visibleHeight: 114, markers: markers) { root, panelView, _ in
                if contentHeight > 0 {
                    let scroll = try XCTUnwrap(scrollViews(in: root.view).first)
                    XCTAssertEqual(scroll.bounds.height, 114, accuracy: 1,
                                   "不能把非空正文压成10pt的小滚动窗口")
                    XCTAssertGreaterThan(scroll.contentSize.height, scroll.bounds.height)
                } else {
                    XCTAssertEqual(panelView.bounds.height, 104, accuracy: 1)
                    XCTAssertFalse(scrollViews(in: root.view).contains { $0.contentSize.height > $0.bounds.height + 1 })
                }
            }
        }
    }

    private func saveFooter(_ markers: Markers) -> some View {
        Button {} label: { Text("保存").frame(maxWidth: .infinity) }
            .buttonStyle(CompactPrimaryActionStyle())
            .background(FrameProbe { markers.record($0, asFooter: true) })
    }

    private func withPanel<Content: View>(_ content: Content, visibleHeight: CGFloat, markers: Markers,
                                          check: (UIHostingController<AnyView>, UIView, UIView) throws -> Void) async throws {
        let panel = FloatingPanelCoordinator()
        let ready = expectation(description: "Panel laid out")
        let root = UIHostingController(rootView: AnyView(content
            .background(FrameProbe { markers.record($0, asFooter: false) })
            .environment(panel)
            .environment(\.horizontalSizeClass, .compact)
            .environment(\.verticalSizeClass, .regular)
            .environment(\.panelAvailableWidth, 320)
            .environment(\.panelVisibleHeight, visibleHeight)
            .onAppear { ready.fulfill() }))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 320, height: 700)
        window.rootViewController = root
        window.isHidden = false
        defer { window.isHidden = true; window.rootViewController = nil }
        root.view.frame = window.bounds
        root.view.layoutIfNeeded()
        await fulfillment(of: [ready], timeout: 3)
        root.view.layoutIfNeeded()
        let panelView = try XCTUnwrap(markers.panels.first { $0.window === window && $0.bounds.height > 0 })
        let footerView = try XCTUnwrap(markers.footers.first { $0.window === window && $0.bounds.height > 0 })
        try check(root, panelView, footerView)
    }

    private func scrollViews(in view: UIView) -> [UIScrollView] {
        let own = (view as? UIScrollView).map { [$0] } ?? []
        return own + view.subviews.flatMap { scrollViews(in: $0) }
    }

    private func visibleTextFields(in root: UIView, panel: UIView, window: UIWindow) -> [UITextField] {
        let fields = ((root as? UITextField).map { [$0] } ?? [])
            + root.subviews.flatMap { visibleTextFields(in: $0, panel: panel, window: window) }
        return fields.filter { field in
            guard field.window === window, !field.bounds.isEmpty else { return false }
            var ancestor: UIView? = field
            while let view = ancestor {
                if view.isHidden || view.alpha <= 0.01 { return false }
                ancestor = view.superview
            }
            let intersection = field.convert(field.bounds, to: panel).intersection(panel.bounds)
            return !intersection.isNull && intersection.width > 1 && intersection.height > 1
        }
    }

    private func waitForLayout(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        guard condition() else {
            XCTFail("Expected panel layout or bound draft did not update")
            throw FocusLayoutError.timeout
        }
    }

    private enum FocusLayoutError: Error { case timeout }

    private struct FocusFixture: View {
        let model: FloatingPanelFocusModel
        let markers: Markers

        var body: some View {
            CompactFormPanel(title: "保留输入焦点", footer: AnyView(
                VStack(spacing: 8) {
                    Text("保存失败时保留草稿，并允许再次提交。").font(.body)
                    Button("保存") {}.buttonStyle(CompactPrimaryActionStyle())
                }
            )) {
                VStack(spacing: 12) {
                    TextField("草稿", text: Binding(get: { model.draft }, set: { model.draft = $0 }))
                        .textFieldStyle(.roundedBorder)
                        .frame(height: 44)
                    Color.clear.frame(height: 220)
                }
            }
            .background(FrameProbe { markers.record($0, asFooter: false) })
            .environment(model.panel)
            .environment(\.horizontalSizeClass, .compact)
            .environment(\.verticalSizeClass, .regular)
            .environment(\.panelAvailableWidth, 320)
            .environment(\.panelVisibleHeight, model.visibleHeight)
            .ignoresSafeArea(.keyboard)
        }
    }

    private final class Markers {
        var panels: [UIView] = []
        var footers: [UIView] = []

        func record(_ view: UIView, asFooter: Bool) {
            if asFooter {
                if !footers.contains(where: { $0 === view }) { footers.append(view) }
            } else if !panels.contains(where: { $0 === view }) {
                panels.append(view)
            }
        }
    }

    private struct FrameProbe: UIViewRepresentable {
        let capture: (UIView) -> Void
        func makeUIView(context: Context) -> UIView {
            let view = UIView()
            view.isUserInteractionEnabled = false
            capture(view)
            return view
        }
        func updateUIView(_ view: UIView, context: Context) { capture(view) }
    }
}
