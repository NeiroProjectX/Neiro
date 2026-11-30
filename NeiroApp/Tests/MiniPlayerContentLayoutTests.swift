import SwiftUI
import UIKit
import XCTest
@testable import Neiro

@MainActor
final class MiniPlayerContentLayoutTests: XCTestCase {
    func testModalPlayerHostFillsViewportWhenPageContentIsShort() async throws {
        let ready = expectation(description: "Modal host received the full viewport")
        var hostFrame: CGRect?
        let probe = Color.clear
            .frame(height: 180)
            .modalMiniPlayer()
            .background {
                GeometryReader { proxy in
                    Color.clear.preference(key: MiniPlayerTailFramesKey.self,
                                           value: ["host": proxy.frame(in: .global)])
                }
            }
            .frame(width: 390, height: 600)
            .ignoresSafeArea()
            .environment(FloatingPanelCoordinator())
            .environment(PlayerPresentationCoordinator())
            .environment(WindowMiniPlayerOverlay())
            .onPreferenceChange(MiniPlayerTailFramesKey.self) { frames in
                Task { @MainActor in
                    guard hostFrame == nil, let frame = frames["host"], !frame.isEmpty else { return }
                    hostFrame = frame
                    ready.fulfill()
                }
            }
        let host = UIHostingController(rootView: probe)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 600)
        window.rootViewController = host
        window.isHidden = false
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        host.view.frame = window.bounds
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
        await fulfillment(of: [ready], timeout: 3)
        let frame = try XCTUnwrap(hostFrame)
        XCTAssertEqual(frame.width, 390, accuracy: 0.5)
        XCTAssertEqual(frame.height, 600, accuracy: 0.5)
    }

    func testScrolledTailClearsOverlayExactlyOnce() async throws {
        for height in [MiniPlayer.occupiedHeight, CGFloat(104)] {
            let snapshot = try await capture(inheritedInset: height)
            XCTAssertEqual(snapshot.viewport.maxY - height - snapshot.lastRow.maxY,
                           16, accuracy: 0.5)
        }
    }

    func testNoPlayerAndIndependentSheetKeepOnlyNaturalTailSpacing() async throws {
        let stopped = try await capture(inheritedInset: 0)
        let independentSheet = try await capture(inheritedInset: MiniPlayer.occupiedHeight,
                                                overrideInset: 0)
        XCTAssertEqual(stopped.viewport.maxY - stopped.lastRow.maxY, 24, accuracy: 0.5)
        XCTAssertEqual(independentSheet.viewport.maxY - independentSheet.lastRow.maxY,
                       24, accuracy: 0.5)
    }

    private func capture(inheritedInset: CGFloat,
                         overrideInset: CGFloat? = nil) async throws -> MiniPlayerTailSnapshot {
        let ready = expectation(description: "Scrolled tail has reached the viewport")
        var snapshot: MiniPlayerTailSnapshot?
        let probe = MiniPlayerTailProbe(overrideInset: overrideInset) { frames in
            guard snapshot == nil,
                  let viewport = frames["viewport"], !viewport.isEmpty,
                  let lastRow = frames["lastRow"], !lastRow.isEmpty,
                  lastRow.maxY <= viewport.maxY,
                  lastRow.maxY > viewport.minY else { return }
            snapshot = MiniPlayerTailSnapshot(viewport: viewport, lastRow: lastRow)
            ready.fulfill()
        }
        .environment(\.miniPlayerContentInset, inheritedInset)
        let host = UIHostingController(rootView: probe)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 600)
        window.rootViewController = host
        window.isHidden = false
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        host.view.frame = window.bounds
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
        await fulfillment(of: [ready], timeout: 3)
        return try XCTUnwrap(snapshot)
    }
}

private struct MiniPlayerTailSnapshot {
    let viewport: CGRect
    let lastRow: CGRect
}

private struct MiniPlayerTailFramesKey: PreferenceKey {
    static var defaultValue: [String: CGRect] { [:] }
    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, latest in latest })
    }
}

private struct MiniPlayerTailProbe: View {
    let overrideInset: CGFloat?
    let onFrames: @MainActor ([String: CGRect]) -> Void

    var body: some View {
        contextualPage
            .frame(width: 390, height: 600)
            .coordinateSpace(name: "mini-player-tail-test")
            .ignoresSafeArea()
            .onPreferenceChange(MiniPlayerTailFramesKey.self) { frames in
                Task { @MainActor in onFrames(frames) }
            }
    }

    @ViewBuilder
    private var contextualPage: some View {
        if let overrideInset {
            page.environment(\.miniPlayerContentInset, overrideInset)
        } else {
            page
        }
    }

    private var page: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(spacing: 0) {
                    Color.clear.frame(height: 1000)
                    Color.clear.frame(height: 32).background(frameProbe("lastRow"))
                }
                .miniPlayerContentPadding()
                .id("tail")
            }
            .background(frameProbe("viewport"))
            .onAppear { proxy.scrollTo("tail", anchor: .bottom) }
        }
    }

    private func frameProbe(_ key: String) -> some View {
        GeometryReader { proxy in
            Color.clear.preference(key: MiniPlayerTailFramesKey.self,
                                   value: [key: proxy.frame(in: .named("mini-player-tail-test"))])
        }
    }
}
