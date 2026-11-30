import XCTest
@testable import Neiro

@MainActor
final class AudioPlaybackSpeedScaleTests: XCTestCase {
    private var scale: AudioPlaybackSpeedScale {
        AudioPlaybackSpeedScale(speeds: AudioPlayerService.availableSpeeds)
    }

    func testEverySliderStopMapsToAnAcceptedPlaybackSpeed() {
        XCTAssertEqual(AudioPlayerService.availableSpeeds, [0.5, 0.75, 1, 1.25, 1.5, 2])
        for (index, speed) in AudioPlayerService.availableSpeeds.enumerated() {
            XCTAssertEqual(scale.speed(at: Double(index)), speed)
            XCTAssertEqual(scale.index(for: speed), index)
        }
    }

    func testLastStepSkipsUnsupportedOnePointSevenFiveSpeed() {
        let position = Double(scale.index(for: 1.5))
        XCTAssertEqual(scale.speed(at: position + 1), 2)
        XCTAssertEqual(scale.speed(at: position + 0.49), 1.5)
        XCTAssertEqual(scale.speed(at: position + 0.51), 2)
    }

    func testDraggingBeyondEndpointsStaysWithinSupportedSpeeds() {
        XCTAssertEqual(scale.speed(at: -100), 0.5)
        XCTAssertEqual(scale.speed(at: 100), 2)
    }
}
