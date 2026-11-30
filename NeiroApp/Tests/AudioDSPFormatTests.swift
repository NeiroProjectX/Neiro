import AVFoundation
import XCTest
@testable import Neiro

final class AudioDSPFormatTests: XCTestCase {
    private func stereoFormat(rate: Double = 48_000) -> AudioStreamBasicDescription {
        AudioStreamBasicDescription(
            mSampleRate: rate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsNonInterleaved | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 32,
            mReserved: 0
        )
    }

    func testActualCFormatContractAcceptsPlanarFloatAtSupportedRates() {
        for rate in [8_000.0, 44_100, 48_000, 96_000, 192_000] {
            var format = stereoFormat(rate: rate)
            XCTAssertTrue(NeiroDSPIsSupportedFormat(&format))
        }
        var implicitPacked = stereoFormat()
        implicitPacked.mFormatFlags &= ~kAudioFormatFlagIsPacked
        XCTAssertTrue(NeiroDSPIsSupportedFormat(&implicitPacked), "四字节紧密布局不依赖显式 Packed 标志")
    }

    func testCFormatContractRejectsInvalidRatesAndContradictoryLayouts() {
        for rate in [Double.nan, .infinity, 0, 7_999, 192_001] {
            var format = stereoFormat(rate: rate)
            XCTAssertFalse(NeiroDSPIsSupportedFormat(&format))
        }
        let changes: [(inout AudioStreamBasicDescription) -> Void] = [
            { $0.mFormatID = kAudioFormatMPEG4AAC },
            { $0.mChannelsPerFrame = 1 },
            { $0.mChannelsPerFrame = 6 },
            { $0.mBitsPerChannel = 64 },
            { $0.mBytesPerFrame = 8 },
            { $0.mFramesPerPacket = 0 },
            { $0.mFramesPerPacket = .max },
            { $0.mBytesPerPacket = 8 },
            { $0.mFormatFlags &= ~kAudioFormatFlagIsNonInterleaved },
            { $0.mFormatFlags &= ~kAudioFormatFlagIsFloat },
            { $0.mFormatFlags |= kAudioFormatFlagIsBigEndian },
            { $0.mFormatFlags |= kAudioFormatFlagIsAlignedHigh },
            { $0.mFormatFlags |= kAudioFormatFlagIsSignedInteger }
        ]
        for change in changes {
            var format = stereoFormat()
            change(&format)
            XCTAssertFalse(NeiroDSPIsSupportedFormat(&format))
        }
    }
}
