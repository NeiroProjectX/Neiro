import SwiftUI
import XCTest
@testable import Neiro

final class NeiroSkeletonClockTests: XCTestCase {
    func testClockProducesIdenticalPhaseAcrossIndependentBlocksAtSameInstant() {
        let samples: [TimeInterval] = [0, 0.31, 1.249, 1.25, 2.85, 789_012_345.67]
        for timestamp in samples {
            let phaseA = NeiroSkeletonClock.sweepPhase(at: timestamp)
            let phaseB = NeiroSkeletonClock.sweepPhase(at: timestamp)
            XCTAssertEqual(phaseA, phaseB)
            XCTAssertGreaterThanOrEqual(phaseA, -1.0)
            XCTAssertLessThan(phaseA, 1.0)

            let pulse = NeiroSkeletonClock.pulseMultiplier(at: timestamp)
            XCTAssertGreaterThanOrEqual(pulse, 0.68 - 1e-9)
            XCTAssertLessThanOrEqual(pulse, 1.0 + 1e-9)
        }
    }

    func testClockPeriodicContinuityAndBoundaryFallback() {
        let base: TimeInterval = 42.37
        let period = NeiroSkeletonClock.sweepDuration
        XCTAssertEqual(
            Double(NeiroSkeletonClock.sweepPhase(at: base)),
            Double(NeiroSkeletonClock.sweepPhase(at: base + period * 3)),
            accuracy: 1e-9
        )
        XCTAssertEqual(NeiroSkeletonClock.pulseMultiplier(at: 0), 1.0, accuracy: 1e-9)
        XCTAssertEqual(
            NeiroSkeletonClock.pulseMultiplier(at: NeiroSkeletonClock.pulseHalfDuration),
            0.68,
            accuracy: 1e-9
        )
        XCTAssertEqual(NeiroSkeletonClock.normalizedProgress(at: .nan, duration: 1.25), 0)
        XCTAssertEqual(NeiroSkeletonClock.normalizedProgress(at: -0.25, duration: 1.25), 0.8, accuracy: 1e-9)
    }

    @MainActor
    func testWorkGridSkeletonListAndHistorySkeletonRenderInBothColorSchemes() throws {
        for scheme in [ColorScheme.light, .dark] {
            let listRenderer = ImageRenderer(
                content: WorkGridSkeleton(itemCount: 6)
                    .frame(width: 358)
                    .environment(\.colorScheme, scheme)
            )
            listRenderer.scale = 1
            let listImage = try XCTUnwrap(listRenderer.uiImage)
            XCTAssertGreaterThan(listImage.size.width, 300)
            XCTAssertGreaterThan(listImage.size.height, 400)

            let historyRenderer = ImageRenderer(
                content: PlaybackHistorySkeleton(count: 6, horizontalPadding: 20)
                    .frame(width: 390)
                    .environment(\.colorScheme, scheme)
            )
            historyRenderer.scale = 1
            let historyImage = try XCTUnwrap(historyRenderer.uiImage)
            XCTAssertGreaterThan(historyImage.size.height, 300)
        }
    }
}
