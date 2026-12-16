import SwiftUI
import UIKit
import XCTest
@testable import Neiro

@MainActor
final class AppearancePresentationTests: XCTestCase {
    func testAppearanceTransactionChangesDoNotDisableNormalInteractionAnimations() async throws {
        let model = AppearanceTransactionModel()
        let observation = AppearanceTransactionObservation()
        let mounted = XCTestExpectation(description: "Initial appearance probe update")
        observation.onUpdate = { _, _, _ in
            observation.onUpdate = nil
            mounted.fulfill()
        }
        let host = AppearanceTestHostingController(rootView: AppearanceTransactionRoot(model: model, observation: observation))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousKeyWindow = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.rootViewController = host
        defer {
            retireWindow(host, window: window)
            previousKeyWindow?.makeKey()
        }
        guard await mountWindow(host, window: window, diagnostics: {
            "transaction probe: key=\(window.isKeyWindow), hidden=\(window.isHidden), mounted=\(host.viewIfLoaded?.window === window), appeared=\(host.isAppeared)"
        }) else { return }
        await fulfillment(of: [mounted], timeout: 3)
        for scheme in [ColorScheme.dark, .light] {
            let changed = expectation(description: "Appearance changes without inherited colour interpolation")
            observation.onUpdate = { value, resolved, transaction in
                guard resolved == scheme, value == 0 else { return }
                observation.onUpdate = nil
                XCTAssertNil(transaction.animation)
                XCTAssertTrue(transaction.disablesAnimations)
                changed.fulfill()
            }
            withAnimation(.linear(duration: 1)) { model.scheme = scheme }
            await fulfillment(of: [changed], timeout: 3)
        }
        let animated = expectation(description: "Unrelated interaction retains its original animation")
        observation.onUpdate = { value, _, transaction in
            guard value == 1 else { return }
            observation.onUpdate = nil
            XCTAssertNotNil(transaction.animation)
            XCTAssertFalse(transaction.disablesAnimations)
            animated.fulfill()
        }
        withAnimation(.linear(duration: 1)) { model.value = 1 }
        await fulfillment(of: [animated], timeout: 3)
    }

    func testOpenSheetReturnsFromLightToInheritedDarkWithoutRecreatingNavigation() async throws {
        for iteration in 1...3 {
            try await verifyOpenSheet(inheritedStyle: .dark, explicitMode: .light, iteration: iteration)
        }
    }

    func testOpenSheetReturnsFromDarkToInheritedLightWithoutRecreatingNavigation() async throws {
        for iteration in 1...3 {
            try await verifyOpenSheet(inheritedStyle: .light, explicitMode: .dark, iteration: iteration)
        }
    }

    private func verifyOpenSheet(inheritedStyle: UIUserInterfaceStyle,
                                 explicitMode: AppColorMode, iteration: Int) async throws {
        let suite = "AppearancePresentationTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let settings = AppearanceSettings(defaults: defaults)
        settings.setMode(explicitMode)
        let observation = SchemeObservation()
        let presentation = AppearanceSheetState()
        let presenter = AppearanceTestHostingController(rootView:
            AppearanceSheetProbe(settings: settings, observation: observation, presentation: presentation))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }, "Appearance checks need an active window scene")
        let previousKeyWindow = scene.windows.first { $0.isKeyWindow }
        let originalStyle = scene.traitOverrides.contains(UITraitUserInterfaceStyle.self)
            ? scene.traitOverrides.userInterfaceStyle : nil
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.rootViewController = presenter
        defer {
            retireWindow(presenter, window: window)
            if let originalStyle {
                scene.traitOverrides.userInterfaceStyle = originalStyle
            } else {
                scene.traitOverrides.remove(UITraitUserInterfaceStyle.self)
            }
            defaults.removePersistentDomain(forName: suite)
            previousKeyWindow?.makeKey()
        }
        // 场景继承、窗口挂载、弹窗呈现和导航分别推进。
        scene.traitOverrides.userInterfaceStyle = inheritedStyle
        let diagnostics: @MainActor () -> String = {
            "iteration=\(iteration), explicit=\(explicitMode), inherited=\(inheritedStyle.rawValue)\n"
                + self.appearanceDiagnostics(presenter, window: window, observation: observation,
                                             presentation: presentation)
        }
        do {
            try await verifyMountedSheet(presenter, window: window, settings: settings,
                                         observation: observation, presentation: presentation,
                                         inheritedStyle: inheritedStyle, explicitMode: explicitMode,
                                         diagnostics: diagnostics)
        } catch {
            await dismissSheet(presenter, presentation: presentation)
            throw error
        }
        await dismissSheet(presenter, presentation: presentation)
    }

    private func verifyMountedSheet(_ presenter: AppearanceTestHostingController<AppearanceSheetProbe>,
                                    window: UIWindow, settings: AppearanceSettings,
                                    observation: SchemeObservation, presentation: AppearanceSheetState,
                                    inheritedStyle: UIUserInterfaceStyle, explicitMode: AppColorMode,
                                    diagnostics: @MainActor () -> String) async throws {
        let scene = try XCTUnwrap(window.windowScene)
        guard await mountWindow(presenter, window: window, diagnostics: diagnostics) else { return }

        let explicitScheme: ColorScheme = explicitMode == .dark ? .dark : .light
        guard await expectScheme(explicitScheme, phase: "initial explicit appearance",
                                 observation: observation, diagnostics: diagnostics, change: {
            let appeared = XCTestExpectation(description: "sheet content completes viewDidAppear")
            observation.onSheetAppearance = {
                observation.onSheetAppearance = nil
                appeared.fulfill()
            }
            presentation.isPresented = true
            let ready = await waitForAppearance(appeared, phase: "sheet presentation", diagnostics: diagnostics)
            observation.onSheetAppearance = nil
            guard ready else { return false }
            presentation.navigateToChild = true
            return true
        }) else { return }
        let sheet = try XCTUnwrap(presenter.presentedViewController)
        let navigationIdentity = try XCTUnwrap(observation.identity)
        XCTAssertEqual(observation.path, [1])
        XCTAssertEqual(sheet.traitCollection.userInterfaceStyle, explicitMode == .dark ? .dark : .light)

        let inheritedScheme: ColorScheme = inheritedStyle == .dark ? .dark : .light
        guard await expectScheme(inheritedScheme, phase: "return to system appearance",
                                 observation: observation, diagnostics: diagnostics, change: {
            settings.setMode(.system)
            return true
        }) else { return }
        XCTAssertEqual(window.overrideUserInterfaceStyle, .unspecified)
        XCTAssertEqual(sheet.overrideUserInterfaceStyle, .unspecified)
        XCTAssertEqual(sheet.traitCollection.userInterfaceStyle, inheritedStyle)
        XCTAssertTrue(presenter.presentedViewController === sheet)
        XCTAssertEqual(observation.identity, navigationIdentity)
        XCTAssertEqual(observation.path, [1])

        let nextStyle: UIUserInterfaceStyle = inheritedStyle == .dark ? .light : .dark
        guard await expectScheme(explicitScheme, phase: "subsequent system appearance change",
                                 observation: observation, diagnostics: diagnostics, change: {
            scene.traitOverrides.userInterfaceStyle = nextStyle
            return true
        }) else { return }
        XCTAssertEqual(window.overrideUserInterfaceStyle, .unspecified)
        XCTAssertEqual(sheet.traitCollection.userInterfaceStyle, nextStyle)
        XCTAssertTrue(presenter.presentedViewController === sheet)
        XCTAssertEqual(observation.identity, navigationIdentity)
        XCTAssertEqual(observation.path, [1])
    }

    private func expectScheme(_ expected: ColorScheme, phase: String, observation: SchemeObservation,
                              diagnostics: @MainActor () -> String,
                              change: @MainActor () async -> Bool) async -> Bool {
        let changed = XCTestExpectation(description: "\(phase): open sheet resolves \(expected)")
        observation.onNext = { [weak observation] scheme in
            guard scheme == expected else { return }
            observation?.onNext = nil
            changed.fulfill()
        }
        defer { observation.onNext = nil }
        guard await change() else { return false }
        if observation.scheme == expected {
            observation.onNext?(expected)
        }
        return await waitForAppearance(changed, phase: phase, diagnostics: diagnostics)
    }

    private func waitForAppearance(_ expectation: XCTestExpectation, phase: String,
                                   diagnostics: @MainActor () -> String) async -> Bool {
        let result = await XCTWaiter.fulfillment(of: [expectation], timeout: 5)
        guard result == .completed else {
            let details = "\(phase): \(result)\n\(diagnostics())"
            print("Appearance test state at timeout:\n\(details)")
            XCTContext.runActivity(named: "\(phase) diagnostics") { activity in
                let attachment = XCTAttachment(string: details)
                attachment.lifetime = .keepAlways
                activity.add(attachment)
            }
            XCTFail("Appearance stage did not complete within 5 seconds:\n\(details)")
            return false
        }
        return true
    }

    private func mountWindow<Content: View>(_ presenter: AppearanceTestHostingController<Content>,
                                           window: UIWindow, diagnostics: @MainActor () -> String) async -> Bool {
        let mounted = XCTestExpectation(description: "window root completes viewDidAppear in its window")
        presenter.onDidAppear = { [weak presenter, weak window] in
            guard let presenter, let window, presenter.view.window === window, !window.isHidden else { return }
            presenter.onDidAppear = nil
            mounted.fulfill()
        }
        defer { presenter.onDidAppear = nil }
        window.makeKeyAndVisible()
        presenter.view.frame = window.bounds
        presenter.view.setNeedsLayout()
        presenter.view.layoutIfNeeded()
        if presenter.isAppeared { presenter.onDidAppear?() }
        return await waitForAppearance(mounted, phase: "window mount", diagnostics: diagnostics)
    }

    private func dismissSheet(_ presenter: UIViewController, presentation: AppearanceSheetState) async {
        if presenter.presentedViewController != nil {
            await withCheckedContinuation { continuation in
                presenter.dismiss(animated: false) { continuation.resume() }
            }
        }
        presentation.isPresented = false
        // 让 SwiftUI 完成 isPresented 复位与宿主清理，再销毁测试 UIWindow。
        try? await Task.sleep(for: .milliseconds(20))
    }

    private func retireWindow<Content: View>(_ host: AppearanceTestHostingController<Content>,
                                           window: UIWindow) {
        XCTAssertNil(host.presentedViewController, "移除测试窗口前必须完成弹窗 dismiss")
        // 隐藏 UIWindow 不保证送达 didDisappear；显式配对已出现宿主的离场。
        if host.isAppeared {
            host.beginAppearanceTransition(false, animated: false)
            host.endAppearanceTransition()
            XCTAssertFalse(host.isAppeared, "显式离场必须完成 viewDidDisappear")
        }
        window.isHidden = true
        window.rootViewController = nil
    }

    private func appearanceDiagnostics(_ presenter: UIViewController, window: UIWindow,
                                       observation: SchemeObservation, presentation: AppearanceSheetState) -> String {
        var lines = [
            "observedScheme=\(String(describing: observation.scheme)), identity=\(String(describing: observation.identity))",
            "observedPath=\(String(describing: observation.path)), requestedChild=\(presentation.navigateToChild), requestedSheet=\(presentation.isPresented)",
            "window key=\(window.isKeyWindow), hidden=\(window.isHidden), frame=\(window.frame)",
            "window override=\(window.overrideUserInterfaceStyle.rawValue), trait=\(window.traitCollection.userInterfaceStyle.rawValue)",
            "scene activation=\(String(describing: window.windowScene?.activationState)), trait=\(String(describing: window.windowScene?.traitCollection.userInterfaceStyle.rawValue))"
        ]
        var current: UIViewController? = presenter
        var seen = Set<ObjectIdentifier>()
        while let controller = current, seen.insert(ObjectIdentifier(controller)).inserted {
            lines.append("\(type(of: controller)): override=\(controller.overrideUserInterfaceStyle.rawValue), trait=\(controller.traitCollection.userInterfaceStyle.rawValue), mounted=\(controller.viewIfLoaded?.window === window), presenting=\(controller.isBeingPresented), dismissing=\(controller.isBeingDismissed), children=\(controller.children.count)")
            current = controller.presentedViewController
        }
        return lines.joined(separator: "\n")
    }
}

@MainActor
private final class AppearanceTestHostingController<Content: View>: UIHostingController<Content> {
    private(set) var isAppeared = false
    var onDidAppear: (() -> Void)?

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        isAppeared = true
        onDidAppear?()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        isAppeared = false
    }
}

@MainActor @Observable
private final class AppearanceTransactionModel {
    var scheme = ColorScheme.light
    var value = 0
}

@MainActor
private final class AppearanceTransactionObservation {
    var onUpdate: ((Int, ColorScheme, Transaction) -> Void)?
}

private struct AppearanceTransactionRoot: View {
    let model: AppearanceTransactionModel
    let observation: AppearanceTransactionObservation
    var body: some View {
        AppearanceTransactionProbe(value: model.value, observation: observation)
            .modifier(AppearanceChangeTransactionModifier())
            .environment(\.colorScheme, model.scheme)
    }
}

private struct AppearanceTransactionProbe: UIViewRepresentable {
    @Environment(\.colorScheme) private var colorScheme
    let value: Int
    let observation: AppearanceTransactionObservation
    func makeUIView(context: Context) -> UIView { UIView() }
    func updateUIView(_ view: UIView, context: Context) {
        observation.onUpdate?(value, colorScheme, context.transaction)
    }
}

@MainActor @Observable
private final class AppearanceSheetState {
    var isPresented = false
    var navigateToChild = false
}

private struct AppearanceSheetProbe: View {
    let settings: AppearanceSettings
    let observation: SchemeObservation
    @Bindable var presentation: AppearanceSheetState

    var body: some View {
        Color.clear
            .sheet(isPresented: $presentation.isPresented) {
                NavigatedSchemeProbe(observation: observation, presentation: presentation)
            }
            .modifier(AppAppearanceModifier(appearance: settings))
    }
}

@MainActor
private final class SchemeObservation {
    var scheme: ColorScheme?
    var identity: UUID?
    var path: [Int]?
    var onNext: ((ColorScheme) -> Void)?
    var onSheetAppearance: (() -> Void)?

    func record(_ scheme: ColorScheme, identity: UUID, path: [Int]) {
        self.scheme = scheme
        self.identity = identity
        self.path = path
        onNext?(scheme)
    }
}

private struct NavigatedSchemeProbe: View {
    @State private var identity = UUID()
    @State private var path: [Int] = []
    let observation: SchemeObservation
    let presentation: AppearanceSheetState

    var body: some View {
        NavigationStack(path: $path) {
            Text("Settings")
                .navigationDestination(for: Int.self) { _ in
                    VisibleSchemeProbe(identity: identity, path: $path, observation: observation)
                }
        }
        .onChange(of: presentation.navigateToChild) { _, shouldNavigate in
            if shouldNavigate { path = [1] }
        }
        .background {
            SheetAppearanceProbe(observation: observation)
                .frame(width: 0, height: 0)
                .allowsHitTesting(false)
        }
    }
}

private struct SheetAppearanceProbe: UIViewControllerRepresentable {
    let observation: SchemeObservation

    func makeUIViewController(context: Context) -> SheetAppearanceController {
        let controller = SheetAppearanceController()
        controller.onDidAppear = { observation.onSheetAppearance?() }
        return controller
    }

    func updateUIViewController(_ controller: SheetAppearanceController, context: Context) {}

    final class SheetAppearanceController: UIViewController {
        var onDidAppear: (() -> Void)?

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            guard view.window != nil else { return }
            onDidAppear?()
        }
    }
}

private struct VisibleSchemeProbe: View {
    @Environment(\.colorScheme) private var colorScheme
    let identity: UUID
    // 目标页延后构建，保留绑定以读取当前路径，而非注册 destination 时的值。
    @Binding var path: [Int]
    let observation: SchemeObservation

    var body: some View {
        Text("Color mode")
            .onChange(of: colorScheme, initial: true) { _, value in
                observation.record(value, identity: identity, path: path)
            }
            .onChange(of: path) { _, value in
                observation.record(colorScheme, identity: identity, path: value)
            }
    }
}
