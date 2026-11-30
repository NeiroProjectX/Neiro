import SwiftUI
import UIKit
import XCTest
@testable import Neiro

@MainActor
final class NeiroAnchoredMenuLifecycleTests: XCTestCase {
    func testBindingWriteOutsideUpdateIsStillDeferred() async {
        let source = NeiroMenuSourceController()
        var writes = 0
        source.update(requested: false, content: AnyView(EmptyView()), preview: nil,
                      environment: EnvironmentValues(), setPresented: { _ in writes += 1 })

        source.invalidateMenu()
        XCTAssertEqual(writes, 0, "UIKit lifecycle callbacks must not synchronously write SwiftUI state.")
        await drainMainQueue()
        XCTAssertEqual(writes, 1)
    }

    func testDismantlingDropsQueuedWritesToOldBinding() async {
        let source = NeiroMenuSourceController()
        var oldBindingWrites = 0
        source.update(requested: false, content: AnyView(EmptyView()), preview: nil,
                      environment: EnvironmentValues(), setPresented: { _ in oldBindingWrites += 1 })

        source.invalidateMenu()
        typealias EmptyAdapter = NeiroAnchoredMenuPresenter<EmptyView>
        EmptyAdapter.dismantleUIViewController(source, coordinator: Void())
        XCTAssertEqual(oldBindingWrites, 0)
        await drainMainQueue()
        XCTAssertEqual(oldBindingWrites, 0, "An obsolete source cannot write a binding shared by its replacement.")
    }

    func testActionCanImmediatelyReopenSameSourceWithoutAnimations() async throws {
        let animationsEnabled = UIView.areAnimationsEnabled
        UIView.setAnimationsEnabled(false)
        defer { UIView.setAnimationsEnabled(animationsEnabled) }
        try await withHost { host, model in
            let oldMenu = try await self.present(host, model: model)
            let action = self.expectation(description: "Action observes the completed binding dismissal")
            oldMenu.onAction? {
                XCTAssertNil(host.presentedViewController)
                XCTAssertFalse(model.isPresented)
                model.isPresented = true
                action.fulfill()
            }
            await self.fulfillment(of: [action], timeout: 3)
            try await self.waitUntil("Action did not reopen the current source", host: host, model: model) {
                guard let newMenu = host.presentedViewController as? NeiroAnchoredMenuController else { return false }
                return newMenu !== oldMenu && !newMenu.isBeingPresented && newMenu.view.isUserInteractionEnabled
            }
            XCTAssertTrue(model.isPresented)
        }
    }

    func testZeroViewportClearsExistingSurfaceAndDismissesMenu() async throws {
        try await withHost { host, model in
            let menu = try await self.present(host, model: model)
            XCTAssertGreaterThan(menu.menuFrame.height, 44)

            menu.view.bounds.size = .zero
            menu.view.setNeedsLayout()
            menu.view.layoutIfNeeded()

            XCTAssertEqual(menu.menuFrame, .zero)
            try await self.waitForDismissal(host, menu: menu, model: model)
            XCTAssertNil(host.presentedViewController)
            XCTAssertFalse(model.isPresented)
        }
    }

    func testSourceReplacementCancelsPendingActionAndAllowsFreshPresentation() async throws {
        try await withHost { host, model in
            var calls = 0
            let oldSource = try XCTUnwrap(self.source(in: host))
            let oldMenu = try await self.present(host, model: model)
            oldMenu.onAction? { calls += 1 }

            host.rootView = AnyView(AnchoredMenuLifecycleFixture(model: model).id("replacement"))
            host.view.setNeedsLayout()
            host.view.layoutIfNeeded()
            try await self.waitForDismissal(host, menu: oldMenu, model: model)

            XCTAssertEqual(calls, 0)
            XCTAssertNil(oldSource.menuController)
            XCTAssertFalse(try XCTUnwrap(self.source(in: host)) === oldSource)
            let newMenu = try await self.present(host, model: model)
            oldMenu.onAction? { calls += 100 }
            oldMenu.onCancel?()
            XCTAssertTrue(host.presentedViewController === newMenu)
            XCTAssertEqual(calls, 0)

            let finished = self.expectation(description: "Only the new menu delivers its action")
            newMenu.onAction? {
                XCTAssertNil(host.presentedViewController)
                XCTAssertFalse(model.isPresented)
                calls += 1
                finished.fulfill()
            }
            await self.fulfillment(of: [finished], timeout: 3)
            XCTAssertEqual(calls, 1)
        }
    }

    func testDisablingSourceDuringDismissalSuppressesPendingAction() async throws {
        try await withHost { host, model in
            var calls = 0
            let menu = try await self.present(host, model: model)
            menu.onAction? { calls += 1 }
            model.isEnabled = false
            host.view.setNeedsLayout()
            host.view.layoutIfNeeded()
            try await self.waitForDismissal(host, menu: menu, model: model)

            XCTAssertEqual(calls, 0)
            XCTAssertNil(host.presentedViewController)
            XCTAssertFalse(model.isPresented)
            XCTAssertNil(self.source(in: host)?.menuController)
        }
    }

    func testBackgroundCancelsPendingActionAndOldCallbackCannotCloseReopenedMenu() async throws {
        try await withHost { host, model in
            var calls = 0
            let oldMenu = try await self.present(host, model: model)
            oldMenu.onAction? { calls += 1 }
            NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
            try await self.waitForDismissal(host, menu: oldMenu, model: model)
            XCTAssertEqual(calls, 0)
            XCTAssertFalse(model.isPresented)

            let newMenu = try await self.present(host, model: model)
            oldMenu.onAction? { calls += 100 }
            oldMenu.onCancel?()
            XCTAssertTrue(host.presentedViewController === newMenu)
            XCTAssertTrue(model.isPresented)
            XCTAssertEqual(calls, 0)
        }
    }

    private func present(_ host: UIHostingController<AnyView>, model: AnchoredMenuLifecycleModel) async throws -> NeiroAnchoredMenuController {
        try await waitUntil("Source page has no completed frame to capture", host: host, model: model) {
            guard self.source(in: host)?.viewIfLoaded?.window != nil else { return false }
            var complete = false
            _ = UIGraphicsImageRenderer(size: host.view.bounds.size).image { _ in
                complete = host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true)
            }
            return complete
        }
        model.isPresented = true
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
        try await waitUntil("Production anchored menu did not finish presenting", host: host, model: model) {
            guard let menu = host.presentedViewController as? NeiroAnchoredMenuController else { return false }
            return menu.viewIfLoaded?.window != nil && !menu.isBeingPresented
                && menu.view.isUserInteractionEnabled && !menu.menuFrame.isEmpty
        }
        let menu = try XCTUnwrap(host.presentedViewController as? NeiroAnchoredMenuController)
        XCTAssertTrue(menu.view.isUserInteractionEnabled)
        menu.view.layoutIfNeeded()
        return menu
    }

    private func waitForDismissal(_ host: UIHostingController<AnyView>, menu: NeiroAnchoredMenuController,
                                  model: AnchoredMenuLifecycleModel) async throws {
        try await waitUntil("Production anchored menu did not finish dismissing", host: host, model: model) {
            host.presentedViewController == nil && menu.viewIfLoaded?.window == nil && !model.isPresented
        }
    }

    private func drainMainQueue() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    private func waitUntil(_ message: String, host: UIHostingController<AnyView>, model: AnchoredMenuLifecycleModel,
                           file: StaticString = #filePath, line: UInt = #line,
                           condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        guard condition() else {
            let diagnostic = "\(message); binding=\(model.isPresented), enabled=\(model.isEnabled)\n\(controllerDescription(host))"
            add(XCTAttachment(string: diagnostic))
            XCTFail(diagnostic, file: file, line: line)
            throw LifecycleWaitError.timeout
        }
    }

    private func controllerDescription(_ controller: UIViewController, depth: Int = 0) -> String {
        let view = controller.viewIfLoaded
        var lines = ["\(String(repeating: "  ", count: depth))\(type(of: controller)): window=\(view?.window != nil), frame=\(String(describing: view?.frame)), appearing=\(controller.isBeingPresented), dismissing=\(controller.isBeingDismissed), interaction=\(view?.isUserInteractionEnabled == true)"]
        if let source = controller as? NeiroMenuSourceController {
            lines.append("sourceMenu=\(String(describing: source.menuController))")
        }
        if let menu = controller as? NeiroAnchoredMenuController {
            lines.append("menuFrame=\(menu.menuFrame)")
        }
        lines += controller.children.map { controllerDescription($0, depth: depth + 1) }
        if let presented = controller.presentedViewController {
            lines.append(controllerDescription(presented, depth: depth + 1))
        }
        return lines.joined(separator: "\n")
    }

    private func source(in root: UIViewController) -> NeiroMenuSourceController? {
        if let source = root as? NeiroMenuSourceController { return source }
        return root.children.lazy.compactMap { self.source(in: $0) }.first
    }

    private func withHost(_ body: (UIHostingController<AnyView>, AnchoredMenuLifecycleModel) async throws -> Void) async throws {
        for style in [NeiroMenuPresentationStyle.anchored, .text, .work] {
            try await withSingleHost(presentationStyle: style, body: body)
        }
    }

    private func withSingleHost(presentationStyle: NeiroMenuPresentationStyle,
                                body: (UIHostingController<AnyView>, AnchoredMenuLifecycleModel) async throws -> Void) async throws {
        let model = AnchoredMenuLifecycleModel(presentationStyle: presentationStyle)
        let host = UIHostingController(rootView: AnyView(AnchoredMenuLifecycleFixture(model: model)))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousKeyWindow = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.frame = window.bounds
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
        do {
            try await body(host, model)
        } catch {
            try await cleanUp(host, model: model, window: window, previousKeyWindow: previousKeyWindow)
            throw error
        }
        try await cleanUp(host, model: model, window: window, previousKeyWindow: previousKeyWindow)
    }

    private func cleanUp(_ host: UIHostingController<AnyView>, model: AnchoredMenuLifecycleModel,
                         window: UIWindow, previousKeyWindow: UIWindow?) async throws {
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previousKeyWindow?.makeKey()
        }
        source(in: host)?.invalidateMenu()
        try await waitUntil("Menu remained presented during test cleanup", host: host, model: model) {
            host.presentedViewController == nil && !model.isPresented
        }
    }

    private enum LifecycleWaitError: Error { case timeout }
}

@MainActor
private final class AnchoredMenuLifecycleModel: ObservableObject {
    let presentationStyle: NeiroMenuPresentationStyle
    @Published var isPresented = false
    @Published var isEnabled = true

    init(presentationStyle: NeiroMenuPresentationStyle) { self.presentationStyle = presentationStyle }
}

@MainActor
private struct AnchoredMenuLifecycleFixture: View {
    @ObservedObject var model: AnchoredMenuLifecycleModel

    var body: some View {
        VStack {
            Button("菜单") { model.isPresented = true }
                .frame(width: 44, height: 44)
                .neiroCompactPopover(isPresented: $model.isPresented,
                    preview: model.presentationStyle == .anchored ? nil : AnyView(NeiroMenuNamePreview("完整文件名预览")),
                    presentationStyle: model.presentationStyle,
                    appearance: model.presentationStyle == .text ? .compactActions : .standard) {
                    NeiroMenuButton("复制标题", systemImage: "doc.on.doc") { }
                    NeiroMenuButton("复制链接", systemImage: "link") { }
                }
                .disabled(!model.isEnabled)
            Spacer()
        }
        .padding(.top, 20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
