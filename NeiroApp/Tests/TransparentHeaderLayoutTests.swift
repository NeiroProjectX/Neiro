import SwiftUI
import UIKit
import XCTest
@testable import Neiro

@MainActor
final class TransparentHeaderLayoutTests: XCTestCase {
    private let styles: [TransparentHeaderStyle] = [.primary, .secondary, .detail, .playlistDetail, .compact, .backOnly]

    func testSheetMovesHeaderAndContentTogetherWithoutChangingTheirSizes() async throws {
        for style in styles {
            let screen = try await capture(style: style, context: .screen)
            let sheet = try await capture(style: style, context: .sheet)
            let message = "Header style: \(style)"

            XCTAssertEqual(sheet.trailing.minY - screen.trailing.minY, 20, accuracy: 0.5, message)
            XCTAssertEqual(sheet.content.minY - screen.content.minY, 20, accuracy: 0.5, message)
            XCTAssertEqual(sheet.trailing.size, screen.trailing.size, message)
            XCTAssertEqual(sheet.content.size, screen.content.size, message)
            XCTAssertEqual(sheet.trailing.minX, screen.trailing.minX, accuracy: 0.5, message)
            XCTAssertEqual(sheet.content.minX, screen.content.minX, accuracy: 0.5, message)
            XCTAssertEqual(sheet.content.minY - sheet.trailing.maxY,
                           screen.content.minY - screen.trailing.maxY,
                           accuracy: 0.5, message)
            XCTAssertGreaterThanOrEqual(sheet.content.minY, sheet.trailing.maxY, message)
        }
    }

    func testRenderedActionCenterSharesTheHeaderRowAxis() async throws {
        for style in styles {
            for context in [TransparentHeaderContext.screen, .sheet] {
                let snapshot = try await capture(style: style, context: context)
                let rowTop = snapshot.content.minY - style.slotHeight
                XCTAssertEqual(snapshot.trailing.midY, rowTop + style.contentHeight / 2,
                               accuracy: 0.5, "Header style: \(style), context: \(context)")
            }
        }
    }

    func testCompactHeaderEndsWhereTheCoverContentBegins() async throws {
        for context in [TransparentHeaderContext.screen, .sheet] {
            let snapshot = try await capture(style: .compact, context: context)
            XCTAssertEqual(snapshot.trailing.height, 44, accuracy: 0.5)
            XCTAssertEqual(snapshot.content.minY, snapshot.trailing.maxY, accuracy: 0.5)
        }
    }

    func testScreenChildOverridesInheritedSheetSpacing() async throws {
        for style in styles {
            let screen = try await capture(style: style, context: .screen)
            let overridden = try await capture(style: style, context: .sheet, childContext: .screen)

            XCTAssertEqual(overridden.content, screen.content, "Content style: \(style)")
            XCTAssertEqual(overridden.trailing, screen.trailing, "Header style: \(style)")
        }
    }

    func testProductionTitleAndBackButtonShareCenterAtSupportedSizes() async throws {
        for style in styles where style != .backOnly {
            for width in [CGFloat(320), CGFloat(390)] {
                for size in [DynamicTypeSize.large, .xxxLarge, .accessibility5] {
                    let frames = try await captureRow(style: style, width: width, size: size)
                    let title = try XCTUnwrap(frames["title"])
                    let back = try XCTUnwrap(frames["back"])
                    let action = try XCTUnwrap(frames["action"])
                    let row = try XCTUnwrap(frames["row"])
                    let message = "\(style), width \(width), size \(size)"
                    XCTAssertEqual(title.midX, row.midX, accuracy: 0.5, message)
                    XCTAssertEqual(title.midY, back.midY, accuracy: 0.5, message)
                    XCTAssertEqual(title.midY, action.midY, accuracy: 0.5, message)
                    XCTAssertGreaterThanOrEqual(title.minY, row.minY - 0.5, message)
                    XCTAssertLessThanOrEqual(title.maxY, row.maxY + 0.5, message)
                    XCTAssertGreaterThanOrEqual(title.minX, back.maxX, message)
                    XCTAssertLessThanOrEqual(title.maxX, action.minX, message)
                }
            }
        }
    }

    func testTitleRemainsCenteredWithoutNavigationActions() async throws {
        for style in styles where style != .backOnly {
            let frames = try await captureRow(style: style, width: 320, size: .large, showControls: false)
            let title = try XCTUnwrap(frames["title"])
            let row = try XCTUnwrap(frames["row"])
            XCTAssertEqual(title.midX, row.midX, accuracy: 0.5)
            XCTAssertEqual(title.midY, row.midY, accuracy: 0.5)
        }
    }

    func testBackOnlyHeaderKeepsControlsAtTheEdges() async throws {
        for width in [CGFloat(320), CGFloat(390)] {
            let frames = try await captureRow(style: .backOnly, width: width, size: .large)
            let back = try XCTUnwrap(frames["back"])
            let action = try XCTUnwrap(frames["action"])
            let row = try XCTUnwrap(frames["row"])
            XCTAssertEqual(row.width, width - 8, accuracy: 0.5)
            XCTAssertEqual(back.minX, row.minX + 12, accuracy: 0.5)
            XCTAssertEqual(action.maxX, row.maxX - 12, accuracy: 0.5)
            XCTAssertEqual(back.midY, row.midY, accuracy: 0.5)
            XCTAssertEqual(action.midY, row.midY, accuracy: 0.5)
        }
    }

    private func captureRow(style: TransparentHeaderStyle,
                            width: CGFloat,
                            size: DynamicTypeSize,
                            showControls: Bool = true) async throws -> [String: CGRect] {
        let ready = expectation(description: "Production header content frames")
        var snapshot: [String: CGRect]?
        let probe = HeaderRowProbe(style: style, width: width, size: size, showControls: showControls) { frames in
            guard snapshot == nil, frames.count == (showControls ? 3 : 1) + (style == .backOnly ? 0 : 1),
                  frames.values.allSatisfy({ !$0.isEmpty }) else { return }
            snapshot = frames
            ready.fulfill()
        }
        let host = UIHostingController(rootView: probe)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: width, height: 300)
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

    private func capture(style: TransparentHeaderStyle,
                         context: TransparentHeaderContext,
                         childContext: TransparentHeaderContext? = nil) async throws -> HeaderLayoutSnapshot {
        let ready = expectation(description: "Header and content laid out for \(style)")
        var snapshot: HeaderLayoutSnapshot?
        let probe = HeaderLayoutProbe(style: style, context: context, childContext: childContext) { frames in
            guard snapshot == nil,
                  let content = frames["content"], !content.isEmpty,
                  let trailing = frames["trailing"], !trailing.isEmpty else { return }
            snapshot = HeaderLayoutSnapshot(content: content, trailing: trailing)
            ready.fulfill()
        }
        let host = UIHostingController(rootView: probe)
        let bounds = CGRect(x: 0, y: 0, width: 390, height: 600)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first,
                                  "A hosted layout test requires the application's window scene")
        let window = UIWindow(windowScene: scene)
        window.frame = bounds
        window.rootViewController = host
        // Display a separate window without replacing the running app's key window.
        window.isHidden = false
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        host.view.frame = bounds
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()

        await fulfillment(of: [ready], timeout: 3)
        return try XCTUnwrap(snapshot, "The real header did not produce both layout probes")
    }
}

private struct HeaderLayoutSnapshot {
    let content: CGRect
    let trailing: CGRect
}

private struct HeaderLayoutFramesKey: PreferenceKey {
    static var defaultValue: [String: CGRect] { [:] }

    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, latest in latest })
    }
}

private struct HeaderLayoutProbe: View {
    let style: TransparentHeaderStyle
    let context: TransparentHeaderContext
    let childContext: TransparentHeaderContext?
    let onFrames: @MainActor ([String: CGRect]) -> Void

    var body: some View {
        contextualPage
            .environment(\.transparentHeaderContext, context)
            .environment(\.dynamicTypeSize, .large)
            .frame(width: 390, height: 600, alignment: .topLeading)
            .coordinateSpace(name: "header-layout-test")
            .ignoresSafeArea()
            .onPreferenceChange(HeaderLayoutFramesKey.self) { frames in
                Task { @MainActor in onFrames(frames) }
            }
    }

    @ViewBuilder
    private var contextualPage: some View {
        if let childContext {
            page.environment(\.transparentHeaderContext, childContext)
        } else {
            page
        }
    }

    private var page: some View {
        VStack(spacing: 0) {
            // Use the same slot contract as production pages; measure the rendered result.
            Color.clear.frame(height: style.slotHeight)
            Color.clear
                .frame(height: 32)
                .background(frameProbe("content"))
            Spacer(minLength: 0)
        }
        .transparentHeader(style, "布局测试", onBack: {}) {
            Color.clear.background(frameProbe("trailing"))
        }
    }

    private func frameProbe(_ identifier: String) -> some View {
        GeometryReader { proxy in
            Color.clear.preference(key: HeaderLayoutFramesKey.self,
                                   value: [identifier: proxy.frame(in: .named("header-layout-test"))])
        }
    }
}

private struct HeaderRowProbe: View {
    let style: TransparentHeaderStyle
    let width: CGFloat
    let size: DynamicTypeSize
    let showControls: Bool
    let onFrames: @MainActor ([String: CGRect]) -> Void

    var body: some View {
        CenteredHeaderRow(sideWidth: 56, height: style.contentHeight) {
            if showControls {
                TransparentBackButton(onBack: {})
                    .background(measure("back"))
                    .padding(.leading, 12)
            }
        } title: {
            if style != .backOnly {
                TransparentHeaderTitle(style: style,
                                       title: style == .compact ? "RJ345795" : "我的收藏与收听统计布局测试")
                    .background(measure("title"))
            }
        } trailing: {
            if showControls {
                Image(systemName: "ellipsis")
                    .frame(width: 44, height: 44)
                    .background(measure("action"))
                    .padding(.trailing, 12)
            }
        }
        .background(measure("row"))
        .padding(.horizontal, 4)
        .environment(\.dynamicTypeSize, size)
        .frame(width: width, height: 300, alignment: .top)
        .coordinateSpace(name: "header-row-test")
        .ignoresSafeArea()
        .onPreferenceChange(HeaderLayoutFramesKey.self) { frames in
            Task { @MainActor in onFrames(frames) }
        }
    }

    private func measure(_ identifier: String) -> some View {
        GeometryReader { proxy in
            Color.clear.preference(key: HeaderLayoutFramesKey.self,
                                   value: [identifier: proxy.frame(in: .named("header-row-test"))])
        }
    }
}
