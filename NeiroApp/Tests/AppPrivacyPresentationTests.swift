import SwiftUI
import UIKit
import XCTest
import Observation
@testable import Neiro

@MainActor
final class AppPrivacyPresentationTests: XCTestCase {
    func testWindowShieldStaysAboveExistingSheetAndLaterFullScreenCover() async throws {
        let center = NotificationCenter()
        let controller = AppPrivacyWindowController(notificationCenter: center)
        let root = UIHostingController(rootView: Color.clear.background {
            AppPrivacyWindowReader(isEnabled: true, controller: controller).frame(width: 0, height: 0)
        })
        let window = try makeWindow(root: root)
        defer {
            if root.presentedViewController != nil { root.dismiss(animated: false) }
            controller.unbind()
            window.isHidden = true
            window.rootViewController = nil
        }
        try await waitUntil { controller.window === window }
        let scene = try XCTUnwrap(window.windowScene)
        let sheet = UIViewController()
        sheet.modalPresentationStyle = .pageSheet
        await withCheckedContinuation { continuation in root.present(sheet, animated: false) { continuation.resume() } }
        center.post(name: UIScene.willDeactivateNotification, object: scene)
        let shield = try XCTUnwrap(controller.overlay)
        assertTopLayer(shield, in: window)

        let cover = UIViewController()
        cover.modalPresentationStyle = .fullScreen
        await withCheckedContinuation { continuation in sheet.present(cover, animated: false) { continuation.resume() } }
        XCTAssertTrue(cover.view.window === window)
        XCTAssertTrue(controller.overlay === shield)
        assertTopLayer(shield, in: window)
        XCTAssertFalse(shield.isUserInteractionEnabled)
        XCTAssertFalse(shield.isAccessibilityElement)
        XCTAssertTrue(shield.accessibilityElementsHidden)
        // 新实现优先用纯高斯模糊窗口快照，采样/模糊/校验任一步失败才回退系统材质；
        // 两者必有其一——"什么内容都没有"就是隐私层失败开放，这里正是要挡住它。
        XCTAssertTrue(shield.effect != nil || controller.shieldBlurImageView != nil,
                      "遮罩必须要么是材质兜底，要么已换成模糊快照")
        let scrim = try XCTUnwrap(controller.shieldScrimView)
        XCTAssertTrue(scrim.isDescendant(of: shield))
        XCTAssertEqual(try XCTUnwrap(scrim.backgroundColor).cgColor.alpha,
                       AppPrivacyWindowController.scrimAlpha, accuracy: 0.001)

        center.post(name: UIScene.didActivateNotification, object: scene)
        // 回前台改为淡出过渡：遮罩在动画结束后才从层级移除。
        try await waitUntil { shield.superview == nil }
        XCTAssertNil(controller.overlay)
        XCTAssertNil(shield.superview)
        XCTAssertTrue(root.presentedViewController === sheet)
        XCTAssertTrue(sheet.presentedViewController === cover)
        await withCheckedContinuation { continuation in
            root.dismiss(animated: false) { continuation.resume() }
        }
    }

    func testShieldReplacesMaterialWithRadiusEightBlurAfterCoveringTheWindow() throws {
        let center = NotificationCenter()
        let controller = AppPrivacyWindowController(notificationCenter: center)
        let root = UIViewController()
        let window = try makeWindow(root: root)
        defer { controller.unbind(); window.isHidden = true; window.rootViewController = nil }
        let scene = try XCTUnwrap(window.windowScene)
        // 硬边界快照让模糊结果可判定；生产路径走真实窗口采样（snapshotProvider 为 nil）。
        let snapshot = hardEdgeSnapshot(size: window.bounds.size)
        var coveredWhenSnapshotWasRequested = false
        controller.snapshotProvider = { [weak controller] in
            let shield = controller?.overlay
            coveredWhenSnapshotWasRequested = shield?.superview === window
                && shield?.frame == window.bounds
                && shield?.alpha == 1
            return snapshot
        }

        controller.setEnabled(true)
        controller.bind(to: window)
        center.post(name: UIScene.willDeactivateNotification, object: scene)

        let shield = try XCTUnwrap(controller.overlay)
        assertTopLayer(shield, in: window)
        // 采样发生在窗口已被完全覆盖之后：这是"绝不出现真实内容帧"的直接证据。
        XCTAssertTrue(coveredWhenSnapshotWasRequested, "采样与模糊必须发生在窗口被材质遮罩覆盖之后")
        XCTAssertNil(shield.effect, "纯高斯模糊必须替换掉会叠加灰色调色层的系统材质")
        let blurredView = try XCTUnwrap(controller.shieldBlurImageView)
        XCTAssertTrue(blurredView.isDescendant(of: shield))
        XCTAssertEqual(blurredView.frame, shield.bounds)
        XCTAssertFalse(blurredView.isUserInteractionEnabled)
        XCTAssertFalse(blurredView.isAccessibilityElement)
        XCTAssertTrue(blurredView.accessibilityElementsHidden)
        let shown = try XCTUnwrap(blurredView.image)
        XCTAssertEqual(shown.size, window.bounds.size)
        let scrim = try XCTUnwrap(controller.shieldScrimView)
        let subviews = shield.contentView.subviews
        let imageIndex = try XCTUnwrap(subviews.firstIndex(where: { $0 === blurredView }))
        let scrimIndex = try XCTUnwrap(subviews.firstIndex(where: { $0 === scrim }))
        XCTAssertGreaterThan(scrimIndex, imageIndex, "压暗层必须盖在模糊图之上")
        // 遮罩里的图必须就是长按菜单同款的半径 8 纯高斯模糊结果（逐像素比对采样点）。
        let expected = try WorkMenuPageBackdrop.blur(image: snapshot)
        let middleX = Int(window.bounds.midX)
        let middleY = Int(window.bounds.midY)
        let probes = [(0, 0), (middleX, middleY),
                      (Int(window.bounds.width) - 1, Int(window.bounds.height) - 1)]
        for probe in probes {
            XCTAssertEqual(try pixel(of: shown, x: probe.0, y: probe.1),
                           try pixel(of: expected, x: probe.0, y: probe.1),
                           "遮罩必须复用长按菜单背景的纯高斯模糊（半径 8，不叠灰色调色层）")
        }
        // 原图硬边界被抹成邻色混合，证明展示的是模糊结果而不是原图。
        let mixed = try pixel(of: shown, x: middleX, y: middleY)
        XCTAssertGreaterThan(mixed[0], 20)
        XCTAssertGreaterThan(mixed[2], 20)
    }

    func testFailedWindowSnapshotKeepsSystemMaterialShield() throws {
        let center = NotificationCenter()
        let controller = AppPrivacyWindowController(notificationCenter: center)
        controller.snapshotProvider = { nil }  // 模拟采样失败
        let root = UIViewController()
        let window = try makeWindow(root: root)
        defer { controller.unbind(); window.isHidden = true; window.rootViewController = nil }
        let scene = try XCTUnwrap(window.windowScene)
        controller.setEnabled(true)
        controller.bind(to: window)
        center.post(name: UIScene.willDeactivateNotification, object: scene)

        let shield = try XCTUnwrap(controller.overlay)
        assertTopLayer(shield, in: window)
        // 采样失败必须退化成系统材质遮罩，绝不允许退化成一无所有（失败开放）。
        // UIBlurEffect 没有公开的 style/effectType 读取器（只有 init(style:)），
        // 所以只能断言"它确实是一个材质遮罩"，无法断言具体样式。
        XCTAssertTrue(shield.effect is UIBlurEffect)
        XCTAssertNil(controller.shieldBlurImageView)
        XCTAssertFalse(shield.isUserInteractionEnabled)
        XCTAssertTrue(shield.accessibilityElementsHidden)
        let scrim = try XCTUnwrap(controller.shieldScrimView)
        XCTAssertTrue(scrim.isDescendant(of: shield))
        XCTAssertEqual(try XCTUnwrap(scrim.backgroundColor).cgColor.alpha,
                       AppPrivacyWindowController.scrimAlpha, accuracy: 0.001)
    }

    func testBlankSnapshotIsRejectedSoShieldNeverFailsOpen() throws {
        let center = NotificationCenter()
        let controller = AppPrivacyWindowController(notificationCenter: center)
        let root = UIViewController()
        let window = try makeWindow(root: root)
        defer { controller.unbind(); window.isHidden = true; window.rootViewController = nil }
        let scene = try XCTUnwrap(window.windowScene)
        // 全透明的"空快照"：如果直接拿来当遮罩，就等于什么都没挡。
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false
        let blank = UIGraphicsImageRenderer(size: window.bounds.size, format: format).image { _ in }
        controller.snapshotProvider = { blank }

        controller.setEnabled(true)
        controller.bind(to: window)
        center.post(name: UIScene.willDeactivateNotification, object: scene)

        let shield = try XCTUnwrap(controller.overlay)
        assertTopLayer(shield, in: window)
        XCTAssertNotNil(shield.effect, "空白采样等于没有遮挡，必须退回系统材质兜底")
        XCTAssertNil(controller.shieldBlurImageView)
    }

    func testOnlyBoundSceneEventsChangeShieldAndRepeatedEventsDoNotDuplicateIt() async throws {
        let center = NotificationCenter()
        let controller = AppPrivacyWindowController(notificationCenter: center)
        let root = UIViewController()
        let window = try makeWindow(root: root)
        defer { controller.unbind(); window.isHidden = true; window.rootViewController = nil }
        let scene = try XCTUnwrap(window.windowScene)
        controller.setEnabled(true)
        controller.bind(to: window)
        center.post(name: UIScene.didActivateNotification, object: scene)
        center.post(name: UIScene.willDeactivateNotification, object: NSObject())
        try await waitUntil { controller.overlay == nil }
        center.post(name: UIScene.willDeactivateNotification, object: scene)
        let shield = try XCTUnwrap(controller.overlay)
        center.post(name: UIScene.willDeactivateNotification, object: scene)
        XCTAssertTrue(controller.overlay === shield)
        center.post(name: UIScene.didActivateNotification, object: NSObject())
        XCTAssertTrue(controller.overlay === shield)
        controller.setEnabled(false)
        XCTAssertNil(controller.overlay)
        controller.setEnabled(true)
        XCTAssertNotNil(controller.overlay, "同一场景仍 inactive，重新开启立即保护")
        center.post(name: UIScene.didActivateNotification, object: scene)
        try await waitUntil { controller.overlay == nil }
    }

    func testPreferenceUpdateAndSwiftUIReaderRemovalClearInactiveShield() async throws {
        let center = NotificationCenter()
        let controller = AppPrivacyWindowController(notificationCenter: center)
        let model = AppPrivacyTestModel()
        let root = UIHostingController(rootView: AppPrivacyTestRoot(model: model, controller: controller))
        let window = try makeWindow(root: root)
        defer { controller.unbind(); window.isHidden = true; window.rootViewController = nil }
        try await waitUntil { controller.window === window }
        let scene = try XCTUnwrap(window.windowScene)
        center.post(name: UIScene.willDeactivateNotification, object: scene)
        XCTAssertNotNil(controller.overlay)
        model.isEnabled = false
        try await waitUntil { controller.overlay == nil }
        model.isEnabled = true
        try await waitUntil { controller.overlay != nil }
        model.installsReader = false
        try await waitUntil { controller.overlay == nil }
        center.post(name: UIScene.willDeactivateNotification, object: scene)
        XCTAssertNil(controller.overlay)
    }

    func testNotificationsFromAnotherWindowSceneDoNotChangeThisWindow() async throws {
        let root = UIViewController()
        let window = try makeWindow(root: root)
        defer { window.isHidden = true; window.rootViewController = nil }
        let scene = try XCTUnwrap(window.windowScene)
        guard let otherScene = UIApplication.shared.connectedScenes.first(where: { $0 !== scene }) else {
            throw XCTSkip("A second connected scene is required for the real cross-scene notification test")
        }
        let center = NotificationCenter()
        let controller = AppPrivacyWindowController(notificationCenter: center)
        defer { controller.unbind() }
        controller.setEnabled(true)
        controller.bind(to: window)
        center.post(name: UIScene.didActivateNotification, object: scene)
        center.post(name: UIScene.willDeactivateNotification, object: otherScene)
        try await waitUntil { controller.overlay == nil }
        center.post(name: UIScene.willDeactivateNotification, object: scene)
        let shield = try XCTUnwrap(controller.overlay)
        center.post(name: UIScene.didActivateNotification, object: otherScene)
        XCTAssertTrue(controller.overlay === shield)
    }

    func testWindowReplacementResizesShieldAndUnbindsOldWindow() throws {
        let center = NotificationCenter()
        let controller = AppPrivacyWindowController(notificationCenter: center)
        let firstRoot = UIViewController()
        let secondRoot = UIViewController()
        let first = try makeWindow(root: firstRoot)
        let second = try makeWindow(root: secondRoot)
        defer {
            controller.unbind()
            first.isHidden = true; first.rootViewController = nil
            second.isHidden = true; second.rootViewController = nil
        }
        let reader = AppPrivacyWindowView(controller: controller)
        controller.setEnabled(true)
        firstRoot.view.addSubview(reader)
        center.post(name: UIScene.willDeactivateNotification, object: first.windowScene)
        let oldShield = try XCTUnwrap(controller.overlay)
        secondRoot.view.addSubview(reader)
        XCTAssertNil(oldShield.superview)
        center.post(name: UIScene.willDeactivateNotification, object: second.windowScene)
        let current = try XCTUnwrap(controller.overlay)
        XCTAssertTrue(current.superview === second)
        second.frame = CGRect(x: 0, y: 0, width: 844, height: 390)
        second.layoutIfNeeded()
        XCTAssertEqual(current.frame, second.bounds)
        reader.stop()
        XCTAssertNil(controller.overlay)
        center.post(name: UIScene.willDeactivateNotification, object: second.windowScene)
        XCTAssertNil(controller.overlay)
    }

    func testTemporaryRootRemovalKeepsWindowProtectionButRemovingReaderCleansUp() throws {
        let center = NotificationCenter()
        let controller = AppPrivacyWindowController(notificationCenter: center)
        let root = UIViewController()
        let window = try makeWindow(root: root)
        defer { controller.unbind(); window.isHidden = true; window.rootViewController = nil }
        let reader = AppPrivacyWindowView(controller: controller)
        controller.setEnabled(true)
        root.view.addSubview(reader)
        center.post(name: UIScene.willDeactivateNotification, object: window.windowScene)
        let shield = try XCTUnwrap(controller.overlay)
        root.view.removeFromSuperview()
        XCTAssertNil(reader.window)
        XCTAssertTrue(controller.overlay === shield)
        XCTAssertTrue(shield.superview === window)
        reader.removeFromSuperview()
        XCTAssertNil(controller.overlay)
        center.post(name: UIScene.willDeactivateNotification, object: window.windowScene)
        XCTAssertNil(controller.overlay)
    }

    /// 左红右蓝的硬边界快照：模糊后边界会互相渗色，便于判定采样图是否真的被模糊过。
    private func hardEdgeSnapshot(size: CGSize) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: size, format: format).image { renderer in
            UIColor.red.setFill()
            renderer.fill(CGRect(x: 0, y: 0, width: size.width / 2, height: size.height))
            UIColor.blue.setFill()
            renderer.fill(CGRect(x: size.width / 2, y: 0, width: size.width / 2, height: size.height))
        }
    }

    private func pixel(of image: UIImage, x: Int, y: Int) throws -> [UInt8] {
        let cgImage = try XCTUnwrap(image.cgImage)
        var bytes = [UInt8](repeating: 0, count: cgImage.width * cgImage.height * 4)
        try bytes.withUnsafeMutableBytes { buffer in
            let context = try XCTUnwrap(CGContext(data: buffer.baseAddress,
                width: cgImage.width, height: cgImage.height, bitsPerComponent: 8,
                bytesPerRow: cgImage.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue))
            context.draw(cgImage, in: CGRect(x: 0, y: 0, width: cgImage.width, height: cgImage.height))
        }
        let offset = (y * cgImage.width + x) * 4
        return Array(bytes[offset..<(offset + 4)])
    }

    private func assertTopLayer(_ shield: UIView, in window: UIWindow, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(shield.superview === window, file: file, line: line)
        XCTAssertEqual(shield.frame, window.bounds, file: file, line: line)
        for sibling in window.subviews where sibling !== shield {
            XCTAssertGreaterThan(shield.layer.zPosition, sibling.layer.zPosition, file: file, line: line)
        }
    }

    private func makeWindow(root: UIViewController) throws -> UIWindow {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.rootViewController = root
        window.isHidden = false
        root.view.frame = window.bounds
        root.view.setNeedsLayout()
        root.view.layoutIfNeeded()
        return window
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(condition())
    }
}

@MainActor @Observable
private final class AppPrivacyTestModel {
    var isEnabled = true
    var installsReader = true
}

private struct AppPrivacyTestRoot: View {
    let model: AppPrivacyTestModel
    let controller: AppPrivacyWindowController
    var body: some View {
        Color.clear.background {
            if model.installsReader {
                AppPrivacyWindowReader(isEnabled: model.isEnabled, controller: controller).frame(width: 0, height: 0)
            }
        }
    }
}
