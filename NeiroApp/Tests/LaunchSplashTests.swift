import SwiftUI
import XCTest
@testable import Neiro

final class LaunchSplashTests: XCTestCase {
    func testChoreographyStartsWithSparkAndMistPeakAndEndsDissolved() {
        let start = LaunchSplashChoreography.frame(at: 0)
        XCTAssertEqual(start.maskRadiusRatio, 0, accuracy: 0.001)
        XCTAssertEqual(start.wordmarkOpacity, 0, accuracy: 0.001)
        XCTAssertEqual(start.overlayOpacity, 1, accuracy: 0.001)
        XCTAssertFalse(start.isFinished)

        let midAction = LaunchSplashChoreography.frame(at: 0.76)
        XCTAssertGreaterThan(midAction.maskRadiusRatio, 0.8)
        XCTAssertGreaterThan(midAction.wavePrimaryAmplitude, 1.5)
        XCTAssertGreaterThan(midAction.wavePrimaryOpacity, 0.7)
        XCTAssertGreaterThan(midAction.outerArcOpacity, 0.7)
        XCTAssertEqual(midAction.stardust.count, 8)
        XCTAssertTrue(midAction.stardust.allSatisfy { $0.opacity > 0 })

        let peak = LaunchSplashChoreography.frame(at: LaunchSplashChoreography.peakDuration)
        XCTAssertEqual(peak.emblemScale, 1.0, accuracy: 0.001)
        XCTAssertEqual(peak.wordmarkOpacity, 1.0, accuracy: 0.001)
        XCTAssertEqual(peak.wordmarkBlur, 0.0, accuracy: 0.001)
        XCTAssertEqual(peak.dividerProgress, 1.0, accuracy: 0.001)
        XCTAssertEqual(peak.copyrightOpacity, 1.0, accuracy: 0.001)
        XCTAssertEqual(peak.sublineOpacity, 0.76, accuracy: 0.01)
        XCTAssertEqual(peak.overlayOpacity, 1.0, accuracy: 0.001)
        XCTAssertFalse(peak.isFinished)

        let midExit = LaunchSplashChoreography.frame(at: LaunchSplashChoreography.peakDuration + 0.30)
        XCTAssertGreaterThan(midExit.overlayOpacity, 0.05)
        XCTAssertLessThan(midExit.overlayOpacity, 0.95)
        XCTAssertGreaterThan(midExit.overlayBlur, 0.5)
        XCTAssertLessThan(midExit.wordmarkOpacity, 0.95)

        let end = LaunchSplashChoreography.frame(at: LaunchSplashChoreography.totalDuration)
        XCTAssertEqual(end.overlayOpacity, 0, accuracy: 0.001)
        XCTAssertEqual(end.wordmarkOpacity, 0, accuracy: 0.001)
        XCTAssertEqual(end.dividerOpacity, 0, accuracy: 0.001)
        XCTAssertTrue(end.isFinished)
    }

    func testGoldenRatioLayoutKeepsSafeBoundsAcrossScreenSizes() {
        for height in [375.0, 568.0, 667.0, 852.0, 1194.0] {
            let offset = LaunchSplashLayoutMetrics.heroOffsetY(containerHeight: height)
            let centerY = height * 0.5 + offset
            // 视觉中心位于上半区（不跌过垂直中线，且顶部留出充足空间）。
            XCTAssertLessThanOrEqual(centerY, height * 0.5)
            XCTAssertGreaterThanOrEqual(centerY, 128.0)
        }
    }
}
