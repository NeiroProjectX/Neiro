import Foundation
import XCTest
@testable import Neiro

final class MPEGTransportAudioExtractorTests: XCTestCase {
    func testExtractsCompleteFramesAcrossTransportAndPESBoundaries() throws {
        let frames = (0..<35).map { HLSAudioTestFixture.adts(Data(repeating: UInt8($0), count: 601)) }
        let output = try MPEGTransportAudioExtractor.extract(HLSAudioTestFixture.transport(frames))
        XCTAssertEqual(output.audio, frames.reduce(into: Data()) { $0 += $1 })
        XCTAssertEqual(output.format.sampleRate, 48_000)
        XCTAssertEqual(output.format.channels, 2)
        XCTAssertEqual(output.sampleCount, frames.count * 1024)
        XCTAssertEqual(output.firstPresentationTimestamp, 126_000)
    }

    func testRejectsVideoCorruptionMissingPacketsAndIncompleteAAC() throws {
        let frame = HLSAudioTestFixture.adts(Data(repeating: 0x55, count: 601))
        let transport = HLSAudioTestFixture.transport(Array(repeating: frame, count: 4))
        XCTAssertThrowsError(try MPEGTransportAudioExtractor.extract(
            HLSAudioTestFixture.transport([frame], streamType: 0x1B))) {
            XCTAssertEqual($0 as? MPEGTransportAudioExtractor.Failure, .unsupportedProgram)
        }
        var brokenCRC = transport
        brokenCRC[187] ^= 1
        var brokenContinuity = transport
        brokenContinuity[188 * 3 + 3] ^= 3
        for broken in [brokenCRC, brokenContinuity, Data(transport.dropLast())] {
            XCTAssertThrowsError(try MPEGTransportAudioExtractor.extract(broken))
        }
        XCTAssertThrowsError(try MPEGTransportAudioExtractor.extract(
            HLSAudioTestFixture.transport([Data(frame.dropLast())]))) {
            XCTAssertEqual($0 as? MPEGTransportAudioExtractor.Failure, .incompleteAudio)
        }
    }

    func testRejectsAudioFormatChangesInsteadOfConcatenatingDifferentStreams() {
        let payload = Data(repeating: 0x31, count: 60)
        let frames = [HLSAudioTestFixture.adts(payload), HLSAudioTestFixture.adts(payload, channels: 1)]
        XCTAssertThrowsError(try MPEGTransportAudioExtractor.extract(HLSAudioTestFixture.transport(frames))) {
            XCTAssertEqual($0 as? MPEGTransportAudioExtractor.Failure, .unsupportedAudio)
        }
    }
}
