import SwiftUI
import UIKit
import XCTest
@testable import Neiro

@MainActor
final class NeiroRefreshableTests: XCTestCase {
    private weak var diagnosticRoot: UIView?

    func testNativeRefreshControlRemainsRefreshingUntilAsyncActionFinishes() async throws {
        for kind in RefreshFixtureKind.allCases {
            let gate = RefreshActionGate()
            let root = UIHostingController(rootView: QuietRefreshFixture(kind: kind) { await gate.perform() })
            let window = try makeWindow(root: root)
            defer { gate.finish(); window.isHidden = true; window.rootViewController = nil }
            try await waitUntil {
                scrollViews(in: root.view).contains { $0.refreshControl?.tintColor?.cgColor.alpha == 0 }
            }
            let scroll = try XCTUnwrap(scrollViews(in: root.view).first { $0.refreshControl != nil })
            let control = try XCTUnwrap(scroll.refreshControl)
            XCTAssertEqual(control.tintColor?.cgColor.alpha, 0)
            let started = expectation(description: "Native refresh action started: \(kind)")
            gate.started = started
            control.beginRefreshing()
            control.sendActions(for: .valueChanged)
            await fulfillment(of: [started], timeout: 3)
            XCTAssertEqual(gate.callCount, 1)
            XCTAssertTrue(control.isRefreshing, "样式不能提前结束系统刷新状态")
            XCTAssertFalse(gate.completed)
            gate.finish()
            try await waitUntil { gate.completed && !control.isRefreshing }
            XCTAssertEqual(control.tintColor?.cgColor.alpha, 0)
        }
    }

    func testDelayedNativeMountAndReplacementRebindWithoutManualSynchronization() async throws {
        let state = NativeRefreshMountState()
        let root = UIHostingController(rootView: DynamicQuietRefreshFixture(state: state))
        let window = try makeWindow(root: root)
        defer { window.isHidden = true; window.rootViewController = nil }
        try await waitUntil {
            refreshAnchors(in: root.view).contains { $0.window != nil && !$0.bounds.isEmpty }
        }
        await drainMainQueue()
        XCTAssertTrue(scrollViews(in: root.view).isEmpty)

        state.scrollID = 1
        try await waitUntil {
            scrollViews(in: root.view).contains { $0.refreshControl?.tintColor?.cgColor.alpha == 0 }
        }
        let firstScroll = try XCTUnwrap(scrollViews(in: root.view).first { $0.refreshControl != nil })
        let firstControl = try XCTUnwrap(firstScroll.refreshControl)

        state.scrollID = 2
        try await waitUntil {
            scrollViews(in: root.view).contains {
                $0 !== firstScroll && $0.refreshControl?.tintColor?.cgColor.alpha == 0
            }
        }
        let replacementScroll = try XCTUnwrap(scrollViews(in: root.view).first {
            $0 !== firstScroll && $0.refreshControl != nil
        })
        let replacementControl = try XCTUnwrap(replacementScroll.refreshControl)
        XCTAssertFalse(firstControl === replacementControl)
        try await waitUntil { firstControl.tintColor?.cgColor.alpha != 0 }

        state.scrollID = nil
        try await waitUntil {
            scrollViews(in: root.view).isEmpty && replacementControl.tintColor?.cgColor.alpha != 0
        }
    }

    func testNativeHostingKeepsSiblingRefreshStyleWhenQuietContentDisappears() async throws {
        let root = UIHostingController(rootView: SiblingNativeRefreshFixture(showsQuietContent: true))
        let window = try makeWindow(root: root)
        defer { window.isHidden = true; window.rootViewController = nil }
        try await waitUntil {
            let controls = scrollViews(in: root.view).compactMap(\.refreshControl)
            return controls.count == 2 && controls.contains { $0.tintColor?.cgColor.alpha == 0 }
        }
        let scrolls = scrollViews(in: root.view).filter { $0.refreshControl != nil }.sorted {
            $0.convert($0.bounds, to: root.view).minX < $1.convert($1.bounds, to: root.view).minX
        }
        let quietControl = try XCTUnwrap(scrolls.first?.refreshControl)
        let siblingControl = try XCTUnwrap(scrolls.last?.refreshControl)
        let siblingTint = siblingControl.tintColor
        XCTAssertEqual(quietControl.tintColor?.cgColor.alpha, 0)
        XCTAssertNotEqual(siblingTint?.cgColor.alpha, 0)

        root.rootView = SiblingNativeRefreshFixture(showsQuietContent: false)
        try await waitUntil {
            scrollViews(in: root.view).compactMap(\.refreshControl).count == 1
                && quietControl.tintColor?.cgColor.alpha != 0
        }
        let remaining = try XCTUnwrap(scrollViews(in: root.view).compactMap(\.refreshControl).first)
        XCTAssertEqual(siblingControl.tintColor, siblingTint)
        XCTAssertEqual(remaining.tintColor, siblingTint)
    }

    func testHostRemovalRestoresTintAndQueuedWorkCannotRebindDetachedControl() async throws {
        let root = UIHostingController(rootView: QuietRefreshFixture(kind: .plain) {})
        let window = try makeWindow(root: root)
        defer { window.isHidden = true; window.rootViewController = nil }
        try await waitUntil {
            scrollViews(in: root.view).contains { $0.refreshControl?.tintColor?.cgColor.alpha == 0 }
        }
        let control = try XCTUnwrap(scrollViews(in: root.view).compactMap(\.refreshControl).first)

        window.rootViewController = nil
        await drainMainQueue()
        XCTAssertNil(root.view.window)
        XCTAssertNotEqual(control.tintColor?.cgColor.alpha, 0)

        window.rootViewController = root
        try await waitUntil {
            scrollViews(in: root.view).contains { $0.refreshControl?.tintColor?.cgColor.alpha == 0 }
        }
        let reattachedControl = try XCTUnwrap(scrollViews(in: root.view).compactMap(\.refreshControl).first)
        window.rootViewController = nil
        await drainMainQueue()
        XCTAssertNotEqual(reattachedControl.tintColor?.cgColor.alpha, 0)
    }

    func testScopedReaderLeavesSiblingControlUntouchedAndRestoresWhenRemoved() throws {
        let root = UIViewController()
        let window = try makeWindow(root: root)
        defer { window.isHidden = true; window.rootViewController = nil }
        let first = makeScroll(frame: CGRect(x: 0, y: 0, width: 180, height: 500), color: .red)
        let sibling = makeScroll(frame: CGRect(x: 200, y: 0, width: 180, height: 500), color: .green)
        root.view.addSubview(first)
        root.view.addSubview(sibling)
        let marker = QuietRefreshControlAnchor(frame: first.frame)
        root.view.addSubview(marker)
        marker.synchronize()
        let control = try XCTUnwrap(first.refreshControl)
        XCTAssertEqual(control.tintColor, .clear)
        XCTAssertEqual(sibling.refreshControl?.tintColor, .green)
        control.beginRefreshing()
        marker.removeFromSuperview()
        XCTAssertEqual(control.tintColor, .red)
        XCTAssertTrue(control.isRefreshing, "解绑只恢复颜色，刷新生命周期仍归UIKit")
        XCTAssertEqual(sibling.refreshControl?.tintColor, .green)
    }

    func testReaderMatchesScrollViewExtendingBeyondTheSafeAreaBackground() throws {
        let root = UIViewController()
        root.additionalSafeAreaInsets = UIEdgeInsets(top: 24, left: 0, bottom: 16, right: 0)
        let window = try makeWindow(root: root)
        defer { window.isHidden = true; window.rootViewController = nil }
        let scroll = makeScroll(frame: root.view.bounds, color: .red)
        root.view.addSubview(scroll)
        root.view.layoutIfNeeded()
        let marker = QuietRefreshControlAnchor(frame: root.view.safeAreaLayoutGuide.layoutFrame)
        root.view.addSubview(marker)
        marker.layoutIfNeeded()
        XCTAssertGreaterThan(scroll.bounds.height, marker.bounds.height)
        XCTAssertGreaterThan(scroll.safeAreaInsets.top + scroll.safeAreaInsets.bottom, 0)
        XCTAssertEqual(scroll.refreshControl?.tintColor, .clear)
        marker.removeFromSuperview()
        XCTAssertEqual(scroll.refreshControl?.tintColor, .red)
    }

    func testRefreshControlReplacementRestoresOldControlAndStylesNewOne() throws {
        let root = UIViewController()
        let window = try makeWindow(root: root)
        defer { window.isHidden = true; window.rootViewController = nil }
        let scroll = makeScroll(frame: CGRect(x: 0, y: 0, width: 390, height: 500), color: .red)
        root.view.addSubview(scroll)
        let marker = QuietRefreshControlAnchor(frame: scroll.frame)
        root.view.addSubview(marker)
        marker.synchronize()
        let first = try XCTUnwrap(scroll.refreshControl)
        let replacement = UIRefreshControl()
        replacement.tintColor = .blue
        scroll.refreshControl = replacement
        marker.synchronize()
        XCTAssertEqual(first.tintColor, .red)
        XCTAssertEqual(replacement.tintColor, .clear)
        marker.stop()
        XCTAssertEqual(replacement.tintColor, .blue)
    }

    func testBindingRestoresLatestExternalColorWithoutOverwritingLaterOwner() {
        let scroll = makeScroll(frame: CGRect(x: 0, y: 0, width: 390, height: 500), color: .red)
        let binding = QuietRefreshControlBinding()
        binding.apply(to: scroll)
        scroll.refreshControl?.tintColor = .green
        binding.apply(to: scroll)
        XCTAssertEqual(scroll.refreshControl?.tintColor, .clear)
        binding.restore()
        XCTAssertEqual(scroll.refreshControl?.tintColor, .green)
        XCTAssertNil(binding.scrollView)
        binding.apply(to: scroll)
        scroll.refreshControl?.tintColor = .purple
        binding.restore()
        XCTAssertEqual(scroll.refreshControl?.tintColor, .purple)
    }

    func testBoundedTopOverscrollRecoversToRestingTopInsteadOfStickingAtClampFloor() async throws {
        let root = UIHostingController(rootView: BoundedOverscrollFixture())
        let window = try makeWindow(root: root)
        defer { window.isHidden = true; window.rootViewController = nil }
        try await waitUntil {
            guard let scroll = self.scrollViews(in: root.view).first else { return false }
            return !scroll.showsVerticalScrollIndicator
        }
        let scroll = try XCTUnwrap(scrollViews(in: root.view).first)
        let minY = -scroll.adjustedContentInset.top
        scroll.setContentOffset(CGPoint(x: 0, y: minY - 90), animated: false)
        try await waitUntil {
            abs(scroll.contentOffset.y - minY) <= 1.0
        }
        XCTAssertEqual(scroll.contentOffset.y, minY, accuracy: 1.0)
    }

    func testNativeTopOverscrollEnablesAlwaysBounceVerticalForShortContent() async throws {
        let root = UIHostingController(rootView: NativeOverscrollShortContentFixture())
        let window = try makeWindow(root: root)
        defer { window.isHidden = true; window.rootViewController = nil }
        try await waitUntil {
            guard let scroll = self.scrollViews(in: root.view).first else { return false }
            return scroll.bounces && scroll.alwaysBounceVertical
        }
        let scroll = try XCTUnwrap(scrollViews(in: root.view).first)
        XCTAssertTrue(scroll.bounces)
        XCTAssertTrue(scroll.alwaysBounceVertical)
    }

    func testSheetScrollStabilizerLocksTopBounceEvenWhenContentExceedsSheetHeight() async throws {
        let presenter = UIViewController()
        let window = try makeWindow(root: presenter)
        defer { window.isHidden = true; window.rootViewController = nil }
        let sheet = UIHostingController(rootView: SheetScrollStabilizerFixture())
        sheet.modalPresentationStyle = .pageSheet
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            presenter.present(sheet, animated: false) { continuation.resume() }
        }
        try await waitUntil {
            guard let scroll = self.scrollViews(in: sheet.view).first else { return false }
            return scroll.contentSize.height > scroll.bounds.height && !scroll.bounces
        }
        let scroll = try XCTUnwrap(scrollViews(in: sheet.view).first)
        XCTAssertGreaterThan(scroll.contentSize.height, scroll.bounds.height)
        XCTAssertFalse(scroll.bounces, "内容超出半屏高度时顶部仍须锁定回弹，避免抢占下拉收起手势")

        let minY = -scroll.adjustedContentInset.top
        scroll.setContentOffset(CGPoint(x: 0, y: minY + 80), animated: false)
        try await waitUntil { scroll.bounces }
        XCTAssertTrue(scroll.bounces, "滚离顶部后须保留底部弹性")

        scroll.setContentOffset(CGPoint(x: 0, y: minY), animated: false)
        try await waitUntil { !scroll.bounces }
        XCTAssertFalse(scroll.bounces)
    }

    func testSheetScrollStabilizerHandlesNonScrollingSheetWithoutAttaching() async throws {
        let presenter = UIViewController()
        let window = try makeWindow(root: presenter)
        defer { window.isHidden = true; window.rootViewController = nil }
        let sheet = UIHostingController(rootView: NonScrollingSheetStabilizerFixture())
        sheet.modalPresentationStyle = .pageSheet
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            presenter.present(sheet, animated: false) { continuation.resume() }
        }
        try await Task.sleep(for: .milliseconds(320))
        XCTAssertTrue(scrollViews(in: sheet.view).isEmpty)
    }

    private func makeScroll(frame: CGRect, color: UIColor) -> UIScrollView {
        let scroll = UIScrollView(frame: frame)
        scroll.refreshControl = UIRefreshControl()
        scroll.refreshControl?.tintColor = color
        return scroll
    }

    private func makeWindow(root: UIViewController) throws -> UIWindow {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive })
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 700)
        window.rootViewController = root
        window.isHidden = false
        root.view.frame = window.bounds
        root.view.layoutIfNeeded()
        diagnosticRoot = root.view
        return window
    }

    private func scrollViews(in view: UIView) -> [UIScrollView] {
        ((view as? UIScrollView).map { [$0] } ?? []) + view.subviews.flatMap { scrollViews(in: $0) }
    }

    private func refreshAnchors(in view: UIView) -> [QuietRefreshControlAnchor] {
        ((view as? QuietRefreshControlAnchor).map { [$0] } ?? []) + view.subviews.flatMap { refreshAnchors(in: $0) }
    }

    private func viewportAnchors(in view: UIView) -> [NeiroScrollViewportAnchor] {
        ((view as? NeiroScrollViewportAnchor).map { [$0] } ?? []) + view.subviews.flatMap { viewportAnchors(in: $0) }
    }

    private func drainMainQueue() async {
        for _ in 0..<2 {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                DispatchQueue.main.async { continuation.resume() }
            }
        }
    }

    private func waitUntil(file: StaticString = #filePath, line: UInt = #line, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        guard condition() else {
            let diagnostics = refreshDiagnostics()
            let attachment = XCTAttachment(string: diagnostics)
            attachment.name = "Native refresh hierarchy at line \(line)"
            attachment.lifetime = .keepAlways
            add(attachment)
            XCTFail("Native refresh control did not reach the expected state.\n\(diagnostics)", file: file, line: line)
            throw RefreshTestError.timeout
        }
    }

    private func refreshDiagnostics() -> String {
        guard let root = diagnosticRoot else { return "Missing fixture root" }
        let window = root.window
        var lines = ["root=\(type(of: root)) window=\(window != nil) bounds=\(root.bounds) safe=\(root.safeAreaInsets)"]
        for anchor in refreshAnchors(in: root) {
            lines.append("anchor window=\(anchor.window != nil) rect=\(anchor.convert(anchor.bounds, to: window))")
        }
        for anchor in viewportAnchors(in: root) {
            lines.append("viewportAnchor window=\(anchor.window != nil) rect=\(anchor.convert(anchor.bounds, to: window)) attached=\(anchor.scrollView != nil)")
        }
        for scroll in scrollViews(in: root) {
            let rect = scroll.convert(scroll.bounds, to: window)
            let safe = scroll.convert(scroll.bounds.inset(by: scroll.safeAreaInsets), to: window)
            lines.append("scroll=\(type(of: scroll)) rect=\(rect) safeRect=\(safe) bounces=\(scroll.bounces) alwaysBounce=\(scroll.alwaysBounceVertical) indicator=\(scroll.showsVerticalScrollIndicator) offsetY=\(scroll.contentOffset.y) minY=\(-scroll.adjustedContentInset.top) control=\(scroll.refreshControl != nil) tint=\(String(describing: scroll.refreshControl?.tintColor))")
        }
        return lines.joined(separator: "\n")
    }

    private enum RefreshTestError: Error { case timeout }
}

private enum RefreshFixtureKind: CaseIterable { case plain, paged, padded }

@MainActor
private final class NativeRefreshMountState: ObservableObject {
    @Published var scrollID: Int?
}

private struct DynamicQuietRefreshFixture: View {
    @ObservedObject var state: NativeRefreshMountState

    var body: some View {
        VStack(spacing: 0) {
            if let scrollID = state.scrollID {
                ScrollView { Text("内容").frame(maxWidth: .infinity, minHeight: 1200) }
                    .id(scrollID)
            } else {
                Color.clear.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .neiroRefreshable {}
    }
}

private struct SiblingNativeRefreshFixture: View {
    let showsQuietContent: Bool

    var body: some View {
        HStack(spacing: 0) {
            Group {
                if showsQuietContent {
                    ScrollView { Text("静默刷新").frame(maxWidth: .infinity, minHeight: 1200) }
                        .neiroRefreshable {}
                } else {
                    Color.clear
                }
            }
            .frame(maxWidth: .infinity)
            ScrollView { Text("系统刷新").frame(maxWidth: .infinity, minHeight: 1200) }
                .refreshable {}
                .frame(maxWidth: .infinity)
        }
    }
}

private struct BoundedOverscrollFixture: View {
    var body: some View {
        ScrollView {
            Text("内容").frame(maxWidth: .infinity, minHeight: 1200)
        }
        .neiroSoftTopOverscroll(maxDistance: 52)
    }
}

private struct NativeOverscrollShortContentFixture: View {
    var body: some View {
        ScrollView {
            Text("短内容").frame(maxWidth: .infinity, minHeight: 120)
        }
        .neiroTopOverscroll(.native)
    }
}

private struct SheetScrollStabilizerFixture: View {
    var body: some View {
        ScrollView {
            Text("半屏长内容").frame(maxWidth: .infinity, minHeight: 1400)
        }
        .neiroSheetSurface()
    }
}

private struct NonScrollingSheetStabilizerFixture: View {
    var body: some View {
        VStack(spacing: 12) {
            Text("固定半屏弹窗")
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .neiroSheetSurface()
    }
}

private struct QuietRefreshFixture: View {
    let kind: RefreshFixtureKind
    let action: @Sendable () async -> Void

    var body: some View {
        Group {
            switch kind {
            case .plain:
                ScrollView { Text("内容").frame(maxWidth: .infinity, minHeight: 1200) }
            case .paged:
                PagedScrollView(page: 1) { Text("内容").frame(maxWidth: .infinity, minHeight: 1200) }
            case .padded:
                ScrollView { Text("内容").frame(maxWidth: .infinity, minHeight: 1200) }.padding(.top, 20)
            }
        }
        .neiroRefreshable(action: action)
    }
}

@MainActor
private final class RefreshActionGate {
    var started: XCTestExpectation?
    private var continuation: CheckedContinuation<Void, Never>?
    private(set) var callCount = 0
    private(set) var completed = false
    private var finishRequested = false

    func perform() async {
        callCount += 1
        guard !finishRequested else { completed = true; return }
        await withCheckedContinuation { continuation in
            self.continuation = continuation
            started?.fulfill()
        }
        completed = true
    }

    func finish() {
        finishRequested = true
        continuation?.resume()
        continuation = nil
    }
}
