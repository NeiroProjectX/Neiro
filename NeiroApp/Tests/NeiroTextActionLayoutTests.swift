import SwiftUI
import UIKit
import XCTest
@testable import Neiro

@MainActor
final class NeiroTextActionLayoutTests: XCTestCase {
    func testActionsStayOnOneLineInNarrowNativeToolbars() async throws {
        for title in ["重置", "编辑", "取消", "完成", "关闭"] {
            let ready = expectation(description: "Toolbar measured: \(title)")
            var measured: [String: CGSize] = [:]
            var fulfilled = false
            let probe = TextActionToolbarProbe(title: title) { key, size in
                guard size.width > 0, size.height > 0 else { return }
                measured[key] = size
                if measured.count == 4, !fulfilled {
                    fulfilled = true
                    ready.fulfill()
                }
            }
            let root = UIHostingController(rootView: probe)
            let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
            let window = UIWindow(windowScene: scene)
            window.frame = CGRect(x: 0, y: 0, width: 320, height: 640)
            window.rootViewController = root
            window.isHidden = false
            defer { window.isHidden = true; window.rootViewController = nil }
            root.view.frame = window.bounds
            root.view.setNeedsLayout()
            root.view.layoutIfNeeded()
            await fulfillment(of: [ready], timeout: 3)

            for (key, text) in [("leading", title), ("trailing", "关闭")] {
                let label = try XCTUnwrap(measured[key + "Label"])
                let hit = try XCTUnwrap(measured[key + "Hit"])
                let reference = UIHostingController(rootView: Text(text).font(.system(size: 16, weight: .semibold)))
                let singleLine = reference.sizeThatFits(in: CGSize(width: 200, height: 100))
                XCTAssertEqual(label.height, singleLine.height, accuracy: 1, "\(text) must not wrap")
                XCTAssertGreaterThanOrEqual(label.width, singleLine.width - 1)
                XCTAssertGreaterThanOrEqual(hit.width, 44)
                XCTAssertGreaterThanOrEqual(hit.height, 44)
            }
        }
    }
}

private struct TextActionToolbarProbe: View {
    let title: String
    let report: @MainActor (String, CGSize) -> Void

    var body: some View {
        NavigationStack {
            Color.clear
                .navigationTitle("播放队列")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) { action(title, key: "leading") }
                        .neiroToolbarActionBackground()
                    ToolbarItem(placement: .topBarTrailing) { action("关闭", key: "trailing") }
                        .neiroToolbarActionBackground()
                }
        }
    }

    private func action(_ text: String, key: String) -> some View {
        Button {} label: {
            Text(text).background(measure(key + "Label"))
        }
        .buttonStyle(NeiroTextActionStyle())
        .background(measure(key + "Hit"))
    }

    private func measure(_ key: String) -> some View {
        GeometryReader { proxy in
            Color.clear
                .onAppear { report(key, proxy.size) }
                .onChange(of: proxy.size) { _, size in report(key, size) }
        }
    }
}
