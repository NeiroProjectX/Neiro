import SwiftUI
import UIKit
import XCTest
@testable import Neiro

@MainActor
final class PlaylistRowTextLayoutTests: XCTestCase {
    func testStandardRowSeparatesTitleAndMetadataAtCoverEdges() async throws {
        let frames = try await capture(width: 260, dynamicTypeSize: .large)
        let row = try XCTUnwrap(frames["row"])
        let title = try XCTUnwrap(frames["title"])
        let metadata = try XCTUnwrap(frames["metadata"])
        XCTAssertEqual(row.height, 70, accuracy: 0.5)
        XCTAssertEqual(title.minY, row.minY + 12, accuracy: 0.5)
        XCTAssertEqual(metadata.maxY, row.maxY, accuracy: 0.5)
        XCTAssertGreaterThanOrEqual(metadata.minY - title.maxY, 10 - 0.5)
    }

    func testNarrowAccessibleRowExpandsAndContainsEveryMetadataChip() async throws {
        let frames = try await capture(width: 120, dynamicTypeSize: .accessibility3)
        let row = try XCTUnwrap(frames["row"])
        let title = try XCTUnwrap(frames["title"])
        let metadata = try XCTUnwrap(frames["metadata"])
        XCTAssertGreaterThan(row.height, 70)
        XCTAssertGreaterThanOrEqual(metadata.minY - title.maxY, 10 - 0.5)
        for identifier in ["count", "owner", "privacy"] {
            let chip = try XCTUnwrap(frames[identifier])
            XCTAssertGreaterThan(chip.height, 0)
            XCTAssertGreaterThanOrEqual(chip.minX, row.minX - 0.5)
            XCTAssertLessThanOrEqual(chip.maxX, row.maxX + 0.5)
            XCTAssertLessThanOrEqual(chip.maxY, row.maxY + 0.5)
        }
        XCTAssertEqual(metadata.maxY, row.maxY, accuracy: 0.5)
    }

    private func capture(width: CGFloat, dynamicTypeSize: DynamicTypeSize) async throws -> [String: CGRect] {
        let ready = expectation(description: "Playlist title and metadata layout")
        var snapshot: [String: CGRect]?
        let probe = PlaylistRowLayoutProbe(width: width) { frames in
            guard snapshot == nil, frames.count == 6,
                  frames.values.allSatisfy({ !$0.isEmpty }) else { return }
            snapshot = frames
            ready.fulfill()
        }
        .environment(\.dynamicTypeSize, dynamicTypeSize)
        let host = UIHostingController(rootView: probe)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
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

private struct PlaylistRowFramesKey: PreferenceKey {
    static var defaultValue: [String: CGRect] { [:] }

    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, latest in latest })
    }
}

private struct PlaylistRowLayoutProbe: View {
    let width: CGFloat
    let onFrames: @MainActor ([String: CGRect]) -> Void
    @ScaledMetric(relativeTo: .subheadline) private var titleSize: CGFloat = 20

    var body: some View {
        PlaylistRowTextLayout {
            Text("言語侵犯")
                .font(.system(size: titleSize, weight: .semibold))
                .lineLimit(1)
                .fixedSize(horizontal: false, vertical: true)
                .background(frameProbe("title"))
        } metadata: {
            FlowLayout(spacing: 6) {
                NeiroMetadataChip(text: "66", systemImage: "rectangle.stack")
                    .background(frameProbe("count"))
                NeiroMetadataChip(text: "我的", systemImage: "person.crop.square")
                    .background(frameProbe("owner"))
                PlaylistPrivacyChip(privacy: 1)
                    .background(frameProbe("privacy"))
            }
            .background(frameProbe("metadata"))
        }
        .frame(width: width)
        .background(frameProbe("row"))
        .coordinateSpace(name: "playlist-row-layout")
        .onPreferenceChange(PlaylistRowFramesKey.self) { frames in
            Task { @MainActor in onFrames(frames) }
        }
    }

    private func frameProbe(_ identifier: String) -> some View {
        GeometryReader { proxy in
            Color.clear.preference(key: PlaylistRowFramesKey.self,
                                   value: [identifier: proxy.frame(in: .named("playlist-row-layout"))])
        }
    }
}
