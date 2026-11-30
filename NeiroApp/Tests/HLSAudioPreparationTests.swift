import AVFoundation
import Foundation
import XCTest
@testable import Neiro

@MainActor
final class HLSAudioPreparationTests: XCTestCase {
    private let sourceURL = URL(string: "https://hls.example.test/playlist.m3u8")!

    func testPreparesOrderedAudioReportsProgressAndReleasesItsOwnCache() async throws {
        let setup = try makeSetup()
        let frames = Array(repeating: HLSAudioTestFixture.adts(Data(repeating: 0x51, count: 80)), count: 20)
        configure(setup.fixture, first: frames, second: frames)
        let progress = HLSProgressRecorder()
        var prepared: HLSAudioPreparation.PreparedAudio? = try await HLSAudioPreparation.prepare(
            url: sourceURL, context: .external, sourceIdentity: "asmr18fans|post:42/track:1",
            onProgress: { progress.append($0) }, session: setup.session, cacheRoot: setup.root)
        let url = try XCTUnwrap(prepared?.url)
        let expected = (frames + frames).reduce(into: Data()) { $0 += $1 }
        XCTAssertEqual(try Data(contentsOf: url), expected)
        XCTAssertEqual(prepared?.sourceIdentity, "asmr18fans|post:42/track:1")
        XCTAssertEqual(try XCTUnwrap(prepared?.duration), Double(40 * 1024) / 48_000, accuracy: 0.000_001)
        XCTAssertEqual(progress.values.map(\.completedSegments), [0, 1, 2])
        XCTAssertEqual(progress.values.map(\.totalSegments), [2, 2, 2])
        XCTAssertEqual(progress.values.last?.fraction, 1)
        XCTAssertTrue(zip(progress.values, progress.values.dropFirst()).allSatisfy { $0.0.downloadedBytes < $0.1.downloadedBytes })
        XCTAssertEqual(setup.fixture.requests.map { $0.url?.path }, ["/playlist.m3u8", "/segment-0.ts", "/segment-1.ts"])
        XCTAssertTrue(setup.fixture.requests.allSatisfy { $0.value(forHTTPHeaderField: "Cookie") == nil })
        prepared = nil
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.deletingLastPathComponent().path))
    }

    func testRejectsUnsupportedOrUnboundedPlaylistsBeforeDownloadingAudio() throws {
        let valid = "#EXTM3U\n#EXTINF:1,\na.ts\n#EXT-X-ENDLIST\n"
        let invalid = [
            valid.replacingOccurrences(of: "#EXT-X-ENDLIST\n", with: ""),
            valid.replacingOccurrences(of: "#EXTINF:1,", with: "#EXT-X-KEY:METHOD=AES-128,URI=\"key\"\n#EXTINF:1,"),
            valid.replacingOccurrences(of: "#EXTINF:1,", with: "#EXT-X-MAP:URI=\"init.mp4\"\n#EXTINF:1,"),
            valid.replacingOccurrences(of: "#EXTINF:1,", with: "#EXT-X-DISCONTINUITY\n#EXTINF:1,"),
            valid.replacingOccurrences(of: "#EXTINF:1,", with: "#EXT-X-BYTERANGE:100@0\n#EXTINF:1,"),
            valid.replacingOccurrences(of: "a.ts", with: "http://hls.example.test/a.ts"),
            valid.replacingOccurrences(of: "#EXTINF:1,", with: "#EXTINF:"),
            valid.replacingOccurrences(of: "#EXTINF:1,", with: "#EXTINF:nan,"),
            valid.replacingOccurrences(of: "#EXTINF:1,", with: "#EXTINF:999999,")
        ]
        for text in invalid {
            XCTAssertThrowsError(try HLSAudioPreparation.parsePlaylist(Data(text.utf8), baseURL: sourceURL))
        }
    }

    func testFailureAndByteLimitRemovePartiallyWrittenAudio() async throws {
        let setup = try makeSetup()
        let frames = Array(repeating: HLSAudioTestFixture.adts(Data(repeating: 0x51, count: 80)), count: 20)
        configure(setup.fixture, first: frames, second: frames)
        setup.fixture.set("/segment-1.ts", body: HLSAudioTestFixture.transport(frames, streamType: 0x1B))
        do {
            _ = try await HLSAudioPreparation.prepare(url: sourceURL, context: .external, sourceIdentity: "unsupported",
                                                     session: setup.session, cacheRoot: setup.root)
            XCTFail("不支持的视频分片不能产出成功缓存")
        } catch { XCTAssertEqual(error as? MPEGTransportAudioExtractor.Failure, .unsupportedProgram) }
        try assertNoPreparedFiles(in: setup.root)

        configure(setup.fixture, first: frames, second: frames)
        var limits = HLSAudioPreparation.Limits()
        limits.totalBytes = Int64(HLSAudioTestFixture.transport(frames).count + 1)
        do {
            _ = try await HLSAudioPreparation.prepare(url: sourceURL, context: .external, sourceIdentity: "bounded",
                                                     session: setup.session, cacheRoot: setup.root, limits: limits)
            XCTFail("总字节限制必须在继续下载前生效")
        } catch { XCTAssertEqual(error as? HLSAudioPreparation.Failure, .resourceLimit) }
        try assertNoPreparedFiles(in: setup.root)
    }

    func testCancellationAfterFirstSegmentRemovesPartialAndDoesNotFetchNext() async throws {
        let setup = try makeSetup()
        let frames = Array(repeating: HLSAudioTestFixture.adts(Data(repeating: 0x51, count: 80)), count: 20)
        configure(setup.fixture, first: frames, second: frames)
        let cancellation = HLSPreparationCancellation()
        let url = sourceURL
        let task = Task {
            try await HLSAudioPreparation.prepare(url: url, context: .external, sourceIdentity: "cancelled",
                onProgress: { if $0.completedSegments == 1 { cancellation.cancel() } },
                session: setup.session, cacheRoot: setup.root)
        }
        cancellation.install(task)
        do { _ = try await task.value; XCTFail("已取消的缓存不能成功") }
        catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertEqual(setup.fixture.requests.map { $0.url?.path }, ["/playlist.m3u8", "/segment-0.ts"])
        try assertNoPreparedFiles(in: setup.root)
    }

    func testGeneratedTSAudioBecomesComposableSeeksAndRunsTheRealEffectsTap() async throws {
        let setup = try makeSetup()
        let frames = try await HLSAudioTestFixture.encodedTone(directory: setup.root)
        let midpoint = frames.count / 2
        configure(setup.fixture, first: Array(frames[..<midpoint]), second: Array(frames[midpoint...]))
        let prepared = try await HLSAudioPreparation.prepare(url: sourceURL, context: .external,
            sourceIdentity: "asmr18fans|generated-tone", session: setup.session, cacheRoot: setup.root)
        let asset = AVURLAsset(url: prepared.url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let composable = try await asset.load(.isComposable)
        XCTAssertTrue(composable, "缓存产物必须真实支持 AVAudioMix，不能只声明能力")
        guard composable else { throw URLError(.cannotDecodeContentData) }
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        XCTAssertEqual(tracks.count, 1)
        let item = AVPlayerItem(asset: asset)
        let player = AVQueuePlayer(items: [item])
        let graph = AudioEffectGraph(settingsStore: AudioEffectsSettingsStore())
        graph.setEnabled(true)
        _ = graph.setGainDB(-12)
        try graph.attach(to: item, track: XCTUnwrap(tracks.first), captureCapacity: Self.captureCapacity)
        defer {
            player.pause()
            graph.retireAttachment(for: item)
            player.removeAllItems()
            withExtendedLifetime(prepared) {}
        }
        XCTAssertNotNil(item.audioMix?.inputParameters.first?.audioTapProcessor)
        try AVAudioSession.sharedInstance().setCategory(.playback)
        try AVAudioSession.sharedInstance().setActive(true)
        player.play()
        let first = try await samples(graph: graph, item: item, player: player)
        _ = graph.setGainDB(-24)
        let second = try await samples(graph: graph, item: item, player: player)
        XCTAssertGreaterThan(rms(first), 0.001)
        XCTAssertEqual(20 * log10(rms(second) / rms(first)), -12, accuracy: 0.35)
        XCTAssertEqual(graph.availability, .active)
        XCTAssertGreaterThan(graph.diagnostics.processedFrames, 0)
        XCTAssertEqual(graph.diagnostics.sourceError, 0)
        XCTAssertEqual(graph.diagnostics.invalidFrames, 0)

        player.pause()
        let seeked = await withCheckedContinuation { continuation in
            player.seek(to: CMTime(seconds: 6, preferredTimescale: 48_000), toleranceBefore: .zero,
                        toleranceAfter: .zero) { continuation.resume(returning: $0) }
        }
        XCTAssertTrue(seeked)
        XCTAssertEqual(player.currentTime().seconds, 6, accuracy: 0.05)
        XCTAssertTrue(player.currentItem === item)
    }

    private func configure(_ fixture: HLSAudioHTTPFixture, first: [Data], second: [Data]) {
        fixture.set("/playlist.m3u8", body: HLSAudioTestFixture.playlist(frameCounts: [first.count, second.count]))
        fixture.set("/segment-0.ts", body: HLSAudioTestFixture.transport(first))
        fixture.set("/segment-1.ts", body: HLSAudioTestFixture.transport(second, pts: 126_000 + Int64(first.count) * 1920))
    }

    private func makeSetup() throws -> (fixture: HLSAudioHTTPFixture, session: URLSession, root: URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("neiro-hls-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let fixture = HLSAudioHTTPFixture()
        let session = HLSAudioFixtureURLProtocol.session(for: fixture)
        addTeardownBlock {
            session.invalidateAndCancel()
            HLSAudioFixtureURLProtocol.remove(fixture)
            try FileManager.default.removeItem(at: root)
        }
        return (fixture, session, root)
    }

    private func assertNoPreparedFiles(in root: URL) throws {
        let paths = try FileManager.default.subpathsOfDirectory(atPath: root.path)
        XCTAssertFalse(paths.contains { $0.hasSuffix(".partial") || $0.hasSuffix(".aac") })
    }

    private static let captureCapacity: UInt32 = 960_000

    private func samples(graph: AudioEffectGraph, item: AVPlayerItem, player: AVQueuePlayer) async throws -> [Float] {
        let revision = graph.makeParameters().revision
        let deadline = ContinuousClock.now.advanced(by: .seconds(12))
        var window: Range<Int>?
        while ContinuousClock.now < deadline {
            if let error = item.error ?? player.error { throw error }
            graph.refreshDiagnostics(for: item)
            if case .failed(let reason) = graph.availability { XCTFail(reason); throw URLError(.cannotDecodeContentData) }
            let diagnostics = graph.diagnostics
            if window == nil, diagnostics.appliedRevision == revision, diagnostics.processedFrames > 0,
               let rate = graph.sampleRate {
                let start = Int(diagnostics.processedFrames) + Int(rate * 0.15)
                window = start..<(start + Int(rate * 0.2))
            }
            if let window, diagnostics.processedFrames >= UInt64(window.upperBound) {
                let output = graph.capturedOutput(for: item, capacity: Self.captureCapacity)
                guard output.left.count >= window.upperBound else { throw URLError(.dataLengthExceedsMaximum) }
                return Array(output.left[window])
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("本地 AAC 未输出所需的音效 PCM：\(graph.diagnostics)")
        throw URLError(.timedOut)
    }

    private func rms(_ values: [Float]) -> Double {
        sqrt(values.reduce(0) { $0 + Double($1) * Double($1) } / Double(values.count))
    }
}

private final class HLSProgressRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [HLSAudioPreparation.Progress] = []
    func append(_ progress: HLSAudioPreparation.Progress) { lock.lock(); defer { lock.unlock() }; storage.append(progress) }
    var values: [HLSAudioPreparation.Progress] { lock.lock(); defer { lock.unlock() }; return storage }
}

private final class HLSPreparationCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var task: Task<HLSAudioPreparation.PreparedAudio, Error>?
    private var requested = false
    func install(_ task: Task<HLSAudioPreparation.PreparedAudio, Error>) {
        lock.lock(); defer { lock.unlock() }
        self.task = task
        if requested { task.cancel() }
    }
    func cancel() { lock.lock(); defer { lock.unlock() }; requested = true; task?.cancel() }
}
