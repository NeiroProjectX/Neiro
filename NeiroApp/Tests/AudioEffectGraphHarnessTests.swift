import AVFoundation
import XCTest
@testable import Neiro

/// Real decoded PCM capture, not just an audioMix or playback-clock assertion.
/// This is still not a substitute for device hearing tests and Instruments measurements.
@MainActor
final class AudioEffectGraphHarnessTests: XCTestCase {
    private func loadStereoTrack() async throws -> (AVPlayerItem, AVAssetTrack) {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "test_stereo", withExtension: "wav"))
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        let track = try XCTUnwrap(tracks.first)
        return (AVPlayerItem(asset: asset), track)
    }

    func testCapturedPCMUsesSelectedSourceBeforeOutputBalance() async throws {
        let (item, track) = try await loadStereoTrack()
        let graph = AudioEffectGraph()
        graph.setEnabled(true)
        graph.setChannelMode(.leftOnly)
        graph.setGainDB(12)
        graph.confirmPendingGain()
        // 峰值保护现在是**可选的前瞻限制器**（天花板 -0.3 dBFS），不再是原来那个
        // 只要 |x|>0.9 就无条件动作的即时软限幅。要断言"正增益触发削峰保护"，
        // 必须先把它打开——否则这条断言测的是"默认关闭"，不再代表任何防护。
        graph.setLimiterEnabled(true)
        try graph.attach(to: item, track: track, captureCapacity: 48_000)
        // Updating an attached tap must be possible without rebuilding it.
        graph.setBalance(1)
        let player = AVPlayer(playerItem: item)
        let playback = (graph: graph, item: item, player: player)
        defer { dispose(playback) }
        try await startPlayback(playback)
        try await waitForFrames(24_000, from: playback)
        XCTAssertNil(player.error)
        XCTAssertNotEqual(item.status, .failed)
        XCTAssertEqual(graph.availability, .active, "Tap 必须实际处理可支持的 PCM")
        XCTAssertGreaterThan(graph.diagnostics.processCount, 0)
        XCTAssertGreaterThan(graph.diagnostics.appliedRevision, 1, "挂载后的参数必须传入回调")
        let captured = graph.capturedOutput(for: item, capacity: 48_000)
        XCTAssertGreaterThan(captured.left.count, 2_000, "必须捕获实际 Tap 输出")
        // Ignore the initial 10 ms transition plus decoder edge frames.
        let left = Array(captured.left.dropFirst(1_000))
        let right = Array(captured.right.dropFirst(1_000))
        XCTAssertFalse(right.isEmpty)
        XCTAssertLessThan(left.map { abs($0) }.max() ?? 1, 0.00001)
        XCTAssertGreaterThan(right.map { abs($0) }.max() ?? 0, 0.01,
                             "leftOnly + 全右不能令两耳一起静音")
        XCTAssertTrue(right.allSatisfy { $0.isFinite && abs($0) <= 1 })
        // 限制器动作时输出必须落在天花板（-0.3 dBFS）以内。
        XCTAssertLessThanOrEqual(right.map { abs($0) }.max() ?? 0, 0.9661,
                                 "限制器输出不得越过 -0.3 dBFS 天花板")
        withExtendedLifetime(player) {}
    }

    func testCapturedNormalAndLeftSourceFramesRemainStereoAndFinite() async throws {
        let (item, track) = try await loadStereoTrack()
        let graph = AudioEffectGraph()
        graph.setEnabled(true)
        graph.setChannelMode(.leftOnly)
        graph.setGainDB(-6)
        try graph.attach(to: item, track: track, captureCapacity: 12_000)
        let player = AVPlayer(playerItem: item)
        let playback = (graph: graph, item: item, player: player)
        defer { dispose(playback) }
        try await startPlayback(playback)
        try await waitForFrames(12_000, from: playback)
        let captured = graph.capturedOutput(for: item, capacity: 12_000)
        XCTAssertGreaterThan(captured.left.count, 0)
        assertIdenticalChannels(captured, "左源双耳应输出相同 PCM")
        XCTAssertGreaterThan(captured.left.map { abs($0) }.max() ?? 0, 0.001)
        XCTAssertTrue(captured.left.allSatisfy(\.isFinite))
        XCTAssertEqual(graph.diagnostics.invalidFrames, 0)
        withExtendedLifetime(player) {}
    }

    func testPlayingTapAppliesEQGainBalanceAndReturnsToUnchangedBypass() async throws {
        let playback = try await makeTonePlayback()
        defer { dispose(playback) }
        let originalTap = try XCTUnwrap(playback.item.audioMix?.inputParameters.first?.audioTapProcessor)
        let baseline = try await segment(from: playback)
        let originalRMS = rms(baseline.left)
        XCTAssertEqual(originalRMS, 0.05 / sqrt(2), accuracy: 0.0005)

        // 1 kHz 探针落在十段表的哪一段，就把 6 dB 加在哪一段。
        // 六段时代的"下标 2"曾经正好是 1 kHz；现在频点是
        // [31, 60, 125, 250, 500, 1k, 2k, 4k, 8k, 16k]，按频率查表而不是写死下标，
        // 以后再调频点表也不会让这条断言静默失效。
        let probeFrequency = 1_000.0
        let band = try XCTUnwrap(AudioEQBand.frequencies.firstIndex(of: probeFrequency),
                                 "十段表里必须有 1 kHz 这一条，否则探针与提升段对不上")
        playback.graph.setEQBand(index: band, gainDB: 6)
        playback.graph.setEQEnabled(true)
        let equalized = try await segment(from: playback)
        let equalizedRMS = rms(equalized.left)
        XCTAssertEqual(20 * log10(equalizedRMS / originalRMS), 6, accuracy: 0.08,
                       "EQ 提升段回报：原始 \(originalRMS) → 提升 \(equalizedRMS)，"
                       + "频点 \(AudioEQBand.frequencies[band]) Hz，index \(band)")

        playback.graph.setGainDB(-6)
        let attenuated = try await segment(from: playback)
        let attenuatedRMS = rms(attenuated.left)
        XCTAssertEqual(attenuatedRMS, originalRMS, accuracy: 0.0005,
                       "增益 -6 dB 回报：原始 \(originalRMS)，提升后 \(equalizedRMS)，"
                       + "加 -6 dB 后 \(attenuatedRMS)；"
                       + "比值 \(attenuatedRMS / originalRMS)，"
                       + "dB \(20 * log10(attenuatedRMS / originalRMS))"
                       + "；graph gainDB=\(playback.graph.settings.gainDB)")
        playback.graph.setBalance(1)
        let balanced = try await segment(from: playback)
        XCTAssertLessThan(rms(balanced.left), 0.000001)
        XCTAssertEqual(rms(balanced.right), originalRMS, accuracy: 0.0005)

        playback.graph.setEnabled(false)
        let bypass = try await segment(from: playback)
        XCTAssertEqual(rms(bypass.left), originalRMS, accuracy: 0.0005)
        assertIdenticalChannels(bypass, "旁路恢复原始相同声道")
        XCTAssertTrue(playback.graph.settings.eqEnabled)
        XCTAssertEqual(playback.graph.settings.balance, 1)
        XCTAssertTrue(playback.item.audioMix?.inputParameters.first?.audioTapProcessor === originalTap)
    }

    func testPlayingTapAppliesMonoWidthSceneAndOrbit() async throws {
        let playback = try await makeTonePlayback(leftAmplitude: 0.08, rightAmplitude: 0.04)
        defer { dispose(playback) }
        let baseline = try await segment(from: playback)
        XCTAssertEqual(rms(baseline.left) / rms(baseline.right), 2, accuracy: 0.01)

        playback.graph.setStereoWidth(0)
        let narrowed = try await segment(from: playback)
        assertIdenticalChannels(narrowed, "宽度为零应输出相同声道")
        XCTAssertEqual(rms(narrowed.left), 0.06 / sqrt(2), accuracy: 0.0005)
        playback.graph.setStereoWidth(1)
        playback.graph.setChannelMode(.mono)
        let mono = try await segment(from: playback)
        assertIdenticalChannels(mono, "单声道矩阵应输出相同声道")
        XCTAssertEqual(rms(mono.left), rms(narrowed.left), accuracy: 0.0005)

        playback.graph.setChannelMode(.normal)
        playback.graph.setSceneMode(.telephone)
        playback.graph.setSceneMix(1)
        let telephone = try await segment(from: playback)
        assertIdenticalChannels(telephone, "电话场景强度为一应输出相同声道")
        XCTAssertGreaterThan(rms(telephone.left), 0.001)
        playback.graph.setSceneMix(0)
        let dryScene = try await segment(from: playback)
        XCTAssertEqual(rms(dryScene.left), rms(baseline.left), accuracy: 0.0005)
        XCTAssertEqual(rms(dryScene.right), rms(baseline.right), accuracy: 0.0005)

        playback.graph.setOrbitSpeed(90)
        playback.graph.setOrbitDepth(0.8)
        playback.graph.setOrbitEnabled(true)
        let orbit = try await segment(from: playback, duration: 4.2)
        let window = max(1, Int(try XCTUnwrap(playback.graph.sampleRate) * 0.05))
        let ratios = stride(from: 0, through: orbit.left.count - window, by: window).map { index in
            rms(Array(orbit.left[index ..< index + window])) / rms(Array(orbit.right[index ..< index + window]))
        }
        XCTAssertLessThan(try XCTUnwrap(ratios.min()), 1)
        XCTAssertGreaterThan(try XCTUnwrap(ratios.max()), 4)
        XCTAssertLessThanOrEqual(orbit.left.map { abs($0) }.max() ?? 1, 0.081)
        XCTAssertLessThanOrEqual(orbit.right.map { abs($0) }.max() ?? 1, 0.041)
    }

    func testPlayingTapAppliesRangeAndNormalizationWithoutChangingStereoRatio() async throws {
        let playback = try await makeTonePlayback(leftAmplitude: 0.2, rightAmplitude: 0.1)
        defer { dispose(playback) }
        let baseline = try await segment(from: playback)
        XCTAssertEqual(stereoRMS(baseline), sqrt(0.0125), accuracy: 0.001)

        playback.graph.setVolumeThresholdLowerDB(-40)
        playback.graph.setVolumeThresholdUpperDB(-24)
        playback.graph.setVolumeThresholdEnabled(true)
        let limited = try await segment(from: playback, settling: 0.8)
        XCTAssertEqual(20 * log10(stereoRMS(limited)), -24, accuracy: 0.3)
        XCTAssertEqual(rms(limited.left) / rms(limited.right), 2, accuracy: 0.01)

        playback.graph.setVolumeThresholdTargetDB(-30)
        playback.graph.setVolumeThresholdMode(.normalize)
        let normalized = try await segment(from: playback, settling: 3)
        XCTAssertEqual(20 * log10(stereoRMS(normalized)), -30, accuracy: 0.3)
        XCTAssertEqual(rms(normalized.left) / rms(normalized.right), 2, accuracy: 0.01)
        playback.graph.setVolumeThresholdEnabled(false)
        let restored = try await segment(from: playback)
        XCTAssertEqual(stereoRMS(restored), stereoRMS(baseline), accuracy: 0.001)
    }

    private typealias TonePlayback = (graph: AudioEffectGraph, item: AVPlayerItem, player: AVPlayer)
    private typealias StereoSamples = (left: [Float], right: [Float])

    @MainActor
    private final class PrerollCompletion {
        var succeeded: Bool?
    }

    /// 首次模拟器音频初始化不占 PCM 采样窗口；暂停阶段只等 preroll 回调，不等 Tap 产帧。
    private func startPlayback(_ playback: TonePlayback,
                               file: StaticString = #filePath, line: UInt = #line) async throws {
        playback.player.pause()
        let deadline = ContinuousClock.now.advanced(by: .seconds(30))
        try await waitFor({
            playback.player.status == .readyToPlay && playback.item.status == .readyToPlay
        }, from: playback, until: deadline, phase: "等待播放项就绪", file: file, line: line)

        let completion = PrerollCompletion()
        playback.player.preroll(atRate: 1) { succeeded in
            Task { @MainActor in completion.succeeded = succeeded }
        }
        defer {
            if completion.succeeded == nil { playback.player.cancelPendingPrerolls() }
        }
        try await waitFor({ completion.succeeded != nil }, from: playback, until: deadline,
                          phase: "等待 preroll 完成", file: file, line: line)
        guard completion.succeeded == true else {
            try failCapture("AVPlayer preroll 失败或被中断", from: playback,
                            failure: .processing, file: file, line: line)
        }
        playback.player.play()
    }

    private func waitForFrames(_ frames: UInt64, from playback: TonePlayback,
                               file: StaticString = #filePath, line: UInt = #line) async throws {
        let revision = playback.graph.makeParameters().revision
        try await waitFor({
            playback.graph.diagnostics.processedFrames >= frames
                && playback.graph.diagnostics.appliedRevision == revision
        }, from: playback, until: ContinuousClock.now.advanced(by: .seconds(12)),
        phase: "等待修订 \(revision) 的 \(frames) 帧 PCM", file: file, line: line)
    }

    /// 截止时间约束失败等待；成功仅由实际状态或帧数决定。
    private func waitFor(_ condition: () -> Bool, from playback: TonePlayback,
                         until deadline: ContinuousClock.Instant, phase: String,
                         file: StaticString, line: UInt) async throws {
        while true {
            try Task.checkCancellation()
            try checkPlayback(playback, phase: phase, file: file, line: line)
            if condition() { return }
            guard ContinuousClock.now < deadline else {
                try failCapture("\(phase)超时", from: playback,
                                failure: .timeout, file: file, line: line)
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    private func checkPlayback(_ playback: TonePlayback, phase: String,
                               file: StaticString, line: UInt) throws {
        playback.graph.refreshDiagnostics(for: playback.item)
        guard playback.player.error == nil, playback.item.error == nil,
              playback.player.status != .failed, playback.item.status != .failed else {
            try failCapture("\(phase)：播放器失败", from: playback,
                            failure: .processing, file: file, line: line)
        }
        switch playback.graph.availability {
        case .failed(let reason), .unsupported(let reason):
            try failCapture("\(phase)：\(reason)", from: playback,
                            failure: .processing, file: file, line: line)
        default:
            break
        }
    }

    private func failCapture(_ message: String, from playback: TonePlayback,
                             failure: CaptureFailure, file: StaticString, line: UInt) throws -> Never {
        let summary = """
        \(message)
        playerStatus=\(playback.player.status.rawValue) itemStatus=\(playback.item.status.rawValue) rate=\(playback.player.rate)
        timeControlStatus=\(playback.player.timeControlStatus.rawValue) waiting=\(playback.player.reasonForWaitingToPlay?.rawValue ?? "none")
        time=\(playback.player.currentTime().seconds) duration=\(playback.item.duration.seconds)
        playerError=\(String(describing: playback.player.error)) itemError=\(String(describing: playback.item.error))
        availability=\(playback.graph.availability) sampleRate=\(String(describing: playback.graph.sampleRate))
        diagnostics=\(playback.graph.diagnostics) settings=\(playback.graph.settings)
        """
        print(summary)
        let attachment = XCTAttachment(string: summary)
        attachment.name = "tap-pcm-failure-line-\(line)"
        attachment.lifetime = .keepAlways
        add(attachment)
        XCTFail(summary, file: file, line: line)
        throw failure
    }

    private func makeTonePlayback(leftAmplitude: Float = 0.05, rightAmplitude: Float = 0.05) async throws -> TonePlayback {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("neiro-effects-\(UUID().uuidString).caf")
        addTeardownBlock { try FileManager.default.removeItem(at: url) }
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 48_000))
        buffer.frameLength = buffer.frameCapacity
        let channels = try XCTUnwrap(buffer.floatChannelData)
        for frame in 0..<Int(buffer.frameLength) {
            let value = Float(sin(2 * Double.pi * 1_000 * Double(frame) / 48_000))
            channels[0][frame] = leftAmplitude * value
            channels[1][frame] = rightAmplitude * value
        }
        do {
            let file = try AVAudioFile(forWriting: url, settings: format.settings)
            for _ in 0..<24 { try file.write(from: buffer) }
        }
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        let item = AVPlayerItem(asset: asset)
        let graph = AudioEffectGraph()
        graph.setEnabled(true)
        try graph.attach(to: item, track: XCTUnwrap(tracks.first), captureCapacity: 1_920_000)
        let player = AVPlayer(playerItem: item)
        let playback = (graph: graph, item: item, player: player)
        do {
            try await startPlayback(playback)
            return playback
        } catch {
            dispose(playback)
            throw error
        }
    }

    /// 参数修订生效后以处理帧数定位采样窗口；轮询时间只限制测试等待，不用于判定音效生效。
    private func segment(from playback: TonePlayback, settling: Double = 0.1, duration: Double = 0.25,
                         file: StaticString = #filePath, line: UInt = #line) async throws -> StereoSamples {
        let revision = playback.graph.makeParameters().revision
        let deadline = ContinuousClock.now.advanced(by: .seconds(12))
        var window: Range<Int>?
        while ContinuousClock.now < deadline {
            try checkPlayback(playback, phase: "等待修订 \(revision) 的采样", file: file, line: line)
            let diagnostics = playback.graph.diagnostics
            if window == nil, diagnostics.appliedRevision == revision,
               diagnostics.processedFrames > 0, let rate = playback.graph.sampleRate {
                let start = Int(diagnostics.processedFrames) + Int(rate * settling)
                window = start ..< start + Int(rate * duration)
            }
            if let window, diagnostics.processedFrames >= UInt64(window.upperBound) {
                let output = playback.graph.capturedOutput(for: playback.item, capacity: 1_920_000)
                guard output.left.count >= window.upperBound, output.right.count >= window.upperBound else {
                    try failCapture("Tap 捕获容量不足，不能核验本次参数的实际输出", from: playback,
                                    failure: .capacity, file: file, line: line)
                }
                let result = (left: Array(output.left[window]), right: Array(output.right[window]))
                XCTAssertTrue(result.left.allSatisfy(\.isFinite) && result.right.allSatisfy(\.isFinite), file: file, line: line)
                let summary = """
                Tap PCM line=\(line) revision=\(revision) applied=\(diagnostics.appliedRevision) rate=\(playback.graph.sampleRate ?? 0) frames=\(window)
                RMS left=\(rms(result.left)) right=\(rms(result.right)); peak left=\(peak(result.left)) right=\(peak(result.right))
                limitedFrames=\(diagnostics.limitedFrames) invalidFrames=\(diagnostics.invalidFrames) sourceError=\(diagnostics.sourceError)
                settings=\(playback.graph.settings)
                """
                print(summary)
                let attachment = XCTAttachment(string: summary)
                attachment.name = "tap-pcm-revision-\(revision)-line-\(line)"
                attachment.lifetime = .keepAlways
                add(attachment)
                return result
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        try failCapture("Tap 未完成修订 \(revision) 的采样", from: playback,
                        failure: .timeout, file: file, line: line)
    }

    private func dispose(_ playback: TonePlayback) {
        playback.player.cancelPendingPrerolls()
        playback.player.pause()
        playback.player.replaceCurrentItem(with: nil)
        playback.graph.retireAllAttachments()
    }

    private func rms(_ samples: [Float]) -> Double {
        sqrt(samples.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(samples.count))
    }

    private func peak(_ samples: [Float]) -> Float {
        samples.map { abs($0) }.max() ?? 0
    }

    private func assertIdenticalChannels(_ samples: StereoSamples, _ message: String,
                                         file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(samples.left.count, samples.right.count, message, file: file, line: line)
        let maxDifference = zip(samples.left, samples.right).map { pair in
            abs(Double(pair.0) - Double(pair.1))
        }.max() ?? 0
        XCTAssertEqual(maxDifference, 0, "\(message)，最大声道差=\(maxDifference)", file: file, line: line)
    }

    private func stereoRMS(_ samples: StereoSamples) -> Double {
        let left = rms(samples.left), right = rms(samples.right)
        return sqrt((left * left + right * right) / 2)
    }

    private enum CaptureFailure: Error { case processing, capacity, timeout }
}
