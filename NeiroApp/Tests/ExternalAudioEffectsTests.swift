import AVFoundation
import Foundation
import XCTest
@testable import Neiro

/// 使用本地 PCM 夹具走外源生产路由；不冒充站点网络、压缩格式或设备听测。
@MainActor
final class ExternalAudioEffectsTests: XCTestCase {
    func testJapaneseHLSUsesTheSamePreparationAfterResolutionAndKeepsItsOwnReferer() async throws {
        let fixture = try makeToneFixture()
        let descriptor = JapaneseAsmrSourceProvider().descriptor
        let key = "post:123/audio:main"
        let reference = SourceTrackRef(work: SourceWorkRef(descriptor: descriptor, rawWorkKey: "post:123"), rawTrackKey: key)
        let mount = SourceMountIdentity(providerID: descriptor.providerID, instanceID: descriptor.instanceID,
                                        rawWorkKey: "post:123", catalogRJ: nil, sourcePageURL: nil, coverURL: nil)
        let work = try Work(id: 0, title: "Japanese fixture", sourceMount: mount)
        let node = try TrackNode(type: .audio, title: "本編", hash: key, sourceTrackMount: SourceTrackMount(rawTrackKey: key))
        let track = try XCTUnwrap(AudioTrack.external(from: node, work: work, mount: mount,
            capabilities: descriptor.capabilities, workTitle: work.title, sourceTrackRef: reference))
        let mediaURL = try XCTUnwrap(URL(string: "https://v.weeab0o.xyz/RJ01726738.m3u8"))
        let preparation = ManualExternalAudioPreparation()
        let graph = AudioEffectGraph(settingsStore: AudioEffectsSettingsStore())
        graph.setEnabled(true)
        let player = AVQueuePlayer()
        let service = AudioPlayerService(player: player, systemIntegrationEnabled: false, audioEffects: graph,
            itemFactory: { _ in AVPlayerItem(url: fixture) }, externalMediaResolver: { requested in
                XCTAssertEqual(requested, reference)
                return ResolvedExternalMedia(url: mediaURL, headers: ["Referer": descriptor.baseURL.absoluteString],
                    userAgent: ExternalSourceRequestFactory.userAgent, kind: .hls,
                    supportsByteRangeCache: false, supportsAudioEffects: false, expiresAt: nil)
            }, externalAudioEffectsPreparer: preparation.prepare,
            preparedAudioSourceIDs: [ExternalSourceID.japaneseAsmr])
        defer { service.stopPlayback(); preparation.cancelOutstanding() }
        service.playQueue([track])
        service.pause()
        try await waitUntil { preparation.requests.count == 1 }
        let task = try XCTUnwrap(service.externalAudioEffectsPreparationTask)
        let request = preparation.requests[0]
        XCTAssertEqual(request.url, mediaURL)
        XCTAssertEqual(request.identity, reference.identityKey)
        var transferred = URLRequest(url: request.url)
        request.context.apply(to: &transferred)
        XCTAssertEqual(transferred.value(forHTTPHeaderField: "Referer"), "https://japaneseasmr.com/")
        XCTAssertEqual(transferred.value(forHTTPHeaderField: "User-Agent"), ExternalSourceRequestFactory.userAgent)
        _ = try preparation.complete(0, copying: fixture)
        await task.value
        await service.itemPreparationTask?.value
        XCTAssertNotNil(player.currentItem?.audioMix?.inputParameters.first?.audioTapProcessor)
        XCTAssertEqual(service.currentTrack?.streamUrl, mediaURL.absoluteString)
        XCTAssertEqual(service.currentTrack?.validatedSourceTrackRef, reference)
        XCTAssertFalse(try XCTUnwrap(service.currentTrack).mediaRoute.supportsAudioEffects,
                       "原 HLS 路由的直接混音能力仍为 false；可用能力来自本地资产真实检查")
        XCTAssertFalse(service.wantsToPlay)
        XCTAssertNil(service.error)
    }

    func testPreparedHLSEffectsPrepareOnlyWhenEnabledAndKeepRealTapSeekAndPausedIntent() async throws {
        let fixture = try makeToneFixture()
        let track = japaneseHLSTrack()
        let preparation = ManualExternalAudioPreparation()
        let player = AVQueuePlayer()
        let service = AudioPlayerService(player: player, systemIntegrationEnabled: false,
            itemFactory: { _ in AVPlayerItem(url: fixture) },
            externalAudioEffectsPreparer: preparation.prepare,
            preparedAudioSourceIDs: [ExternalSourceID.japaneseAsmr])
        defer { service.stopPlayback(); preparation.cancelOutstanding() }
        service.playQueue([track])
        service.pause()
        await service.itemPreparationTask?.value
        XCTAssertTrue(preparation.requests.isEmpty, "关闭音效时应直接安装原 HLS，不缓存整轨")
        XCTAssertNil(player.currentItem?.audioMix)
        let generation = service.playbackGeneration

        service.setAudioEffectsEnabled(true)
        try await waitUntil { preparation.requests.count == 1 }
        let task = try XCTUnwrap(service.externalAudioEffectsPreparationTask)
        XCTAssertNil(player.currentItem, "整轨缓存期间不能从另一份 HLS 继续出声")
        let progress = HLSAudioPreparation.Progress(completedSegments: 1, totalSegments: 4, downloadedBytes: 4096)
        preparation.requests[0].progress(progress)
        try await waitUntil { service.externalEffectsPreparation == .preparing(progress) }
        XCTAssertEqual(preparation.requests[0].url.absoluteString, track.streamUrl)
        XCTAssertEqual(preparation.requests[0].context.userAgent, ExternalSourceRequestFactory.userAgent)
        service.seek(to: 8)
        service.pause()
        let preparedURL = try preparation.complete(0, copying: fixture)
        await task.value
        await service.itemPreparationTask?.value
        let item = try XCTUnwrap(player.currentItem)
        XCTAssertEqual((item.asset as? AVURLAsset)?.url, preparedURL)
        XCTAssertNotNil(item.audioMix?.inputParameters.first?.audioTapProcessor,
                        "准备后的本地资产仍须走真实 isComposable、audio track 与 Tap 装配")
        XCTAssertEqual(service.audioEffects.availability, .attached)
        XCTAssertEqual(service.externalEffectsPreparation, .idle)
        XCTAssertEqual(service.currentTrack, track, "缓存文件不得改写原轨道、媒体路由或来源身份")
        XCTAssertEqual(service.playbackGeneration, generation)
        XCTAssertFalse(service.wantsToPlay)
        try await waitUntil { abs(service.authoritativePlaybackTime - 8) < 0.05 }

        service.setAudioEffectsEnabled(false)
        await service.itemPreparationTask?.value
        XCTAssertEqual((player.currentItem?.asset as? AVURLAsset)?.url, fixture, "关闭音效重新使用原 HLS 构造入口")
        XCTAssertEqual(service.currentTrack, track)
        XCTAssertFalse(service.wantsToPlay)
        try await waitUntil { abs(service.authoritativePlaybackTime - 8) < 0.05 }
        XCTAssertFalse(FileManager.default.fileExists(atPath: preparedURL.path), "播放项释放后回收整轨临时缓存")
        XCTAssertNil(service.error)
    }

    func testASMR18FansPlaysNativeHLSImmediatelyEvenWhenAudioEffectsAreEnabled() async throws {
        let fixture = try makeToneFixture()
        let preparation = ManualExternalAudioPreparation()
        let graph = AudioEffectGraph(settingsStore: AudioEffectsSettingsStore())
        graph.setEnabled(true)
        let player = AVQueuePlayer()
        let service = AudioPlayerService(player: player, systemIntegrationEnabled: false, audioEffects: graph,
            itemFactory: { _ in AVPlayerItem(url: fixture) }, externalAudioEffectsPreparer: preparation.prepare)
        defer { service.stopPlayback(); preparation.cancelOutstanding() }
        service.playQueue([asmr18Track()])
        service.pause()
        let itemPreparation = try XCTUnwrap(service.itemPreparationTask)
        await itemPreparation.value
        XCTAssertTrue(preparation.requests.isEmpty, "ASMR18Fans 长音频走原生 HLS 秒开，不得卡在整轨分片预下载")
        XCTAssertNotNil(player.currentItem)
        XCTAssertNil(service.externalAudioEffectsPreparationTask)
        XCTAssertEqual(service.externalEffectsPreparation, .idle)
        XCTAssertNil(service.error)
    }

    func testJapaneseHLSPlaysNativeHLSImmediatelyEvenWhenAudioEffectsAreEnabled() async throws {
        let fixture = try makeToneFixture()
        let preparation = ManualExternalAudioPreparation()
        let graph = AudioEffectGraph(settingsStore: AudioEffectsSettingsStore())
        graph.setEnabled(true)
        let player = AVQueuePlayer()
        let service = AudioPlayerService(player: player, systemIntegrationEnabled: false, audioEffects: graph,
            itemFactory: { _ in AVPlayerItem(url: fixture) }, externalAudioEffectsPreparer: preparation.prepare)
        defer { service.stopPlayback(); preparation.cancelOutstanding() }
        service.playQueue([japaneseHLSTrack()])
        service.pause()
        let itemPreparation = try XCTUnwrap(service.itemPreparationTask)
        await itemPreparation.value
        XCTAssertTrue(preparation.requests.isEmpty, "JapaneseASMR 长音频走原生 HLS 秒开，不得卡在整轨分片预下载")
        XCTAssertNotNil(player.currentItem)
        XCTAssertNil(service.externalAudioEffectsPreparationTask)
        XCTAssertEqual(service.externalEffectsPreparation, .idle)
        XCTAssertNil(service.error)
    }

    func testPreparedHLSCancelsPreparationOnDisableAndTrackChangeAndRejectsLateFiles() async throws {
        let fixture = try makeToneFixture()
        let preparation = ManualExternalAudioPreparation()
        let graph = AudioEffectGraph(settingsStore: AudioEffectsSettingsStore())
        graph.setEnabled(true)
        let player = AVQueuePlayer()
        let service = AudioPlayerService(player: player, systemIntegrationEnabled: false, audioEffects: graph,
            itemFactory: { _ in AVPlayerItem(url: fixture) }, externalAudioEffectsPreparer: preparation.prepare,
            preparedAudioSourceIDs: [ExternalSourceID.japaneseAsmr])
        defer { service.stopPlayback(); preparation.cancelOutstanding() }
        let official = AudioTrack(id: "official-after-preparation", title: "official", streamUrl: fixture.absoluteString,
                                  sourcePath: fixture.path, mediaRoute: .asmrOne)
        service.playQueue([japaneseHLSTrack(), official])
        try await waitUntil { preparation.requests.count == 1 }
        let disabledTask = try XCTUnwrap(service.externalAudioEffectsPreparationTask)
        service.seek(to: 5)
        service.pause()
        service.setAudioEffectsEnabled(false)
        let originalItem = try XCTUnwrap(player.currentItem)
        XCTAssertTrue(disabledTask.isCancelled)
        let disabledURL = try preparation.complete(0, copying: fixture)
        await disabledTask.value
        XCTAssertTrue(player.currentItem === originalItem)
        XCTAssertFalse(service.wantsToPlay)
        XCTAssertFalse(FileManager.default.fileExists(atPath: disabledURL.path))

        service.setAudioEffectsEnabled(true)
        try await waitUntil { preparation.requests.count == 2 }
        let switchedTask = try XCTUnwrap(service.externalAudioEffectsPreparationTask)
        service.playNext()
        service.pause()
        await service.itemPreparationTask?.value
        let officialItem = try XCTUnwrap(player.currentItem)
        preparation.requests[1].progress(.init(completedSegments: 3, totalSegments: 4, downloadedBytes: 8192))
        let lateURL = try preparation.complete(1, copying: fixture)
        await switchedTask.value
        XCTAssertTrue(switchedTask.isCancelled)
        XCTAssertTrue(player.currentItem === officialItem)
        XCTAssertEqual(service.currentTrack?.id, official.id)
        XCTAssertEqual(service.externalEffectsPreparation, .idle)
        XCTAssertNotNil(officialItem.audioMix)
        XCTAssertFalse(FileManager.default.fileExists(atPath: lateURL.path))
        XCTAssertNil(service.error)
    }

    func testPreparedHLSPreparationFailureIsExplicitAndRetryKeepsTheLatestPausedPosition() async throws {
        let fixture = try makeToneFixture()
        let preparation = ManualExternalAudioPreparation()
        let graph = AudioEffectGraph(settingsStore: AudioEffectsSettingsStore())
        graph.setEnabled(true)
        let player = AVQueuePlayer()
        let service = AudioPlayerService(player: player, systemIntegrationEnabled: false, audioEffects: graph,
            itemFactory: { _ in AVPlayerItem(url: fixture) }, externalAudioEffectsPreparer: preparation.prepare,
            preparedAudioSourceIDs: [ExternalSourceID.japaneseAsmr])
        defer { service.stopPlayback(); preparation.cancelOutstanding() }
        let track = japaneseHLSTrack()
        service.playQueue([track])
        try await waitUntil { preparation.requests.count == 1 }
        let failedTask = try XCTUnwrap(service.externalAudioEffectsPreparationTask)
        service.seek(to: 6)
        service.pause()
        try preparation.reject(0, error: URLError(.notConnectedToInternet))
        await failedTask.value
        guard case .failed = service.externalEffectsPreparation else { return XCTFail("缓存错误必须可见并可重试") }
        XCTAssertNotNil(service.error)
        XCTAssertNil(player.currentItem, "不能在缓存失败后静默恢复无音效播放")
        XCTAssertFalse(service.wantsToPlay)

        service.retryExternalAudioEffectsPreparation()
        try await waitUntil { preparation.requests.count == 2 }
        let retryTask = try XCTUnwrap(service.externalAudioEffectsPreparationTask)
        _ = try preparation.complete(1, copying: fixture)
        await retryTask.value
        await service.itemPreparationTask?.value
        XCTAssertEqual(service.currentTrack, track)
        XCTAssertNotNil(player.currentItem?.audioMix)
        XCTAssertFalse(service.wantsToPlay)
        XCTAssertEqual(service.externalEffectsPreparation, .idle)
        try await waitUntil { abs(service.authoritativePlaybackTime - 6) < 0.05 }
        XCTAssertNil(service.error)
    }

    func testHentaiMP3DeclaresEffectsAtProviderAndResolvedMediaBoundaries() async throws {
        let provider = HentaiAsmrSourceProvider()
        XCTAssertTrue(provider.descriptor.capabilities.supportsAudioEffects)
        let reference = SourceTrackRef(
            work: SourceWorkRef(descriptor: provider.descriptor, rawWorkKey: "post:42"),
            rawTrackKey: "post:42/track:1")
        // 已有模板解析不会发送网络请求。
        let media = try await provider.resolveMedia(track: reference)
        XCTAssertEqual(media.kind, .progressiveAudio)
        XCTAssertTrue(media.supportsAudioEffects)
        XCTAssertFalse(media.supportsByteRangeCache)
    }

    func testExternalProductionTapProcessesPCMAndAppliesLiveGain() async throws {
        let url = try makeToneFixture()
        let graph = AudioEffectGraph(settingsStore: AudioEffectsSettingsStore())
        graph.setEnabled(true)
        _ = graph.setGainDB(-12)
        let player = AVQueuePlayer()
        let service = AudioPlayerService(player: player, systemIntegrationEnabled: false, audioEffects: graph)
        defer { service.stopPlayback() }
        // ASMRHentai 的渐进路由使用同一门禁；本地 PCM 不代表真实 Ogg Tap 已经通过。
        let canProcess = AsmrHentaiSourceProvider().descriptor.capabilities.supportsAudioEffects
        service.playQueue([externalTrack(url: url, kind: .progressiveAudio, effects: canProcess)])
        service.pause()
        let preparation = try XCTUnwrap(service.itemPreparationTask)
        await preparation.value
        let item = try XCTUnwrap(player.currentItem)
        _ = try XCTUnwrap(item.audioMix?.inputParameters.first?.audioTapProcessor,
                          "外源必须先通过生产准备链装配 Tap，不能只验证能力标志")
        XCTAssertEqual(graph.availability, .attached)

        // 仅为同一 item 的同一 Graph 开启既有有界采样；生产装配默认不分配捕获缓冲。
        let tracks = try await item.asset.loadTracks(withMediaType: .audio)
        graph.retireAttachment(for: item)
        try graph.attach(to: item, track: XCTUnwrap(tracks.first), captureCapacity: Self.captureCapacity)
        let captureTap = try XCTUnwrap(item.audioMix?.inputParameters.first?.audioTapProcessor)
        try await startPlayback(service: service, player: player, item: item)

        let before = try await samples(graph: graph, item: item, player: player)
        let initialFrames = graph.diagnostics.processedFrames
        _ = graph.setGainDB(-24)
        let after = try await samples(graph: graph, item: item, player: player)
        XCTAssertGreaterThan(rms(before), 0.001)
        XCTAssertEqual(20 * log10(rms(after) / rms(before)), -12, accuracy: 0.15)
        XCTAssertEqual(graph.availability, .active)
        XCTAssertGreaterThan(graph.diagnostics.processCount, 0)
        XCTAssertGreaterThan(graph.diagnostics.processedFrames, initialFrames)
        XCTAssertEqual(graph.diagnostics.invalidFrames, 0)
        XCTAssertEqual(graph.diagnostics.sourceError, 0)
        XCTAssertTrue(player.currentItem === item)
        XCTAssertTrue(item.audioMix?.inputParameters.first?.audioTapProcessor === captureTap,
                      "调节参数不能另建播放器或替换 Tap")
        XCTAssertNil(service.error)
    }

    func testHLSCannotInstallEffectsAndOfficialTrackStillUsesExistingGraph() async throws {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "test_stereo", withExtension: "wav"))
        let player = AVQueuePlayer()
        let graph = AudioEffectGraph(settingsStore: AudioEffectsSettingsStore())
        let service = AudioPlayerService(player: player, systemIntegrationEnabled: false, audioEffects: graph)
        defer { service.stopPlayback() }
        // 文件内容只是无网络夹具；明确的 HLS 路由必须优先于 URL 后缀和误报的支持位。
        let hls = externalTrack(url: url, kind: .hls, effects: true)
        XCTAssertFalse(hls.mediaRoute.supportsAudioEffects)
        let official = AudioTrack(id: "official-fixture", title: "official.wav", streamUrl: url.absoluteString,
                                  sourcePath: url.path, mediaRoute: .asmrOne)
        service.playQueue([hls, official])
        service.pause()
        let hlsPreparation = try XCTUnwrap(service.itemPreparationTask)
        await hlsPreparation.value
        XCTAssertNil(player.currentItem?.audioMix)
        guard case .unsupported = graph.availability else {
            return XCTFail("HLS 应明确报告音效不可用")
        }

        service.playNext()
        service.pause()
        let officialPreparation = try XCTUnwrap(service.itemPreparationTask)
        await officialPreparation.value
        XCTAssertEqual(service.currentTrack?.id, official.id)
        XCTAssertTrue(official.mediaRoute.supportsAudioEffects)
        XCTAssertEqual(graph.availability, .attached)
        XCTAssertNotNil(player.currentItem?.audioMix)
        XCTAssertNil(service.error)
    }

    private static let captureCapacity: UInt32 = 960_000

    private func japaneseHLSTrack() -> AudioTrack {
        let descriptor = JapaneseAsmrSourceProvider().descriptor
        let key = "post:123/audio:main"
        let reference = SourceTrackRef(work: SourceWorkRef(descriptor: descriptor, rawWorkKey: "post:123"), rawTrackKey: key)
        let mount = SourceMountIdentity(providerID: descriptor.providerID, instanceID: descriptor.instanceID,
            rawWorkKey: "post:123", catalogRJ: nil, sourcePageURL: nil, coverURL: nil)
        return AudioTrack(id: reference.identityKey, title: "Japanese fixture",
            streamUrl: "https://v.weeab0o.xyz/RJ01726738.m3u8", duration: 24,
            hash: key, sourceMount: mount,
            mediaRoute: .external(ExternalMediaRoute(headers: ["Referer": descriptor.baseURL.absoluteString],
                userAgent: ExternalSourceRequestFactory.userAgent,
                supportsByteRangeCache: false, supportsAudioEffects: false, requiresPerPlaybackResolution: false, kind: .hls)),
            sourceTrackRef: reference)
    }

    private func asmr18Track() -> AudioTrack {
        let descriptor = Asmr18FansSourceProvider().descriptor
        let key = "post:33560/media:cdn3.cloudintech.net/file/RJ01708868/RJ01708868.m3u8"
        let reference = SourceTrackRef(work: SourceWorkRef(descriptor: descriptor, rawWorkKey: "post:33560"), rawTrackKey: key)
        let mount = SourceMountIdentity(providerID: descriptor.providerID, instanceID: descriptor.instanceID,
            rawWorkKey: "post:33560", catalogRJ: "RJ01708868", sourcePageURL: nil, coverURL: nil)
        return AudioTrack(id: reference.identityKey, title: "ASMR18 fixture",
            streamUrl: "https://cdn3.cloudintech.net/file/RJ01708868/RJ01708868.m3u8", duration: 24,
            hash: key, sourceMount: mount,
            mediaRoute: .external(ExternalMediaRoute(headers: [:], userAgent: "Neiro/ASMR18Fixture",
                supportsByteRangeCache: false, supportsAudioEffects: false, requiresPerPlaybackResolution: false, kind: .hls)),
            sourceTrackRef: reference)
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        guard condition() else { XCTFail("外源音效状态未在截止时间前完成"); throw URLError(.timedOut) }
    }

    private func externalTrack(url: URL, kind: ExternalMediaKind, effects: Bool) -> AudioTrack {
        AudioTrack(id: "external-fixture", title: url.lastPathComponent, streamUrl: url.absoluteString,
            mediaRoute: .external(ExternalMediaRoute(
                headers: [:], userAgent: "Neiro/EffectsFixture", supportsByteRangeCache: false,
                supportsAudioEffects: effects, requiresPerPlaybackResolution: false, kind: kind)))
    }

    /// 与既有 PCM 捕获测试相同的原生音频文件生成方式，避免把解码时钟当作处理成功。
    private func makeToneFixture() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("neiro-external-effects-\(UUID().uuidString).caf")
        addTeardownBlock { try FileManager.default.removeItem(at: url) }
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 48_000))
        buffer.frameLength = buffer.frameCapacity
        let channels = try XCTUnwrap(buffer.floatChannelData)
        for frame in 0..<Int(buffer.frameLength) {
            let sample = Float(0.05 * sin(2 * Double.pi * 1_000 * Double(frame) / 48_000))
            channels[0][frame] = sample
            channels[1][frame] = sample
        }
        do {
            let file = try AVAudioFile(forWriting: url, settings: format.settings)
            for _ in 0..<24 { try file.write(from: buffer) }
        }
        return url
    }

    @MainActor
    private final class PrerollResult { var succeeded: Bool? }

    private func startPlayback(service: AudioPlayerService, player: AVQueuePlayer,
                               item: AVPlayerItem) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(30))
        while player.status != .readyToPlay || item.status != .readyToPlay {
            if let error = player.error ?? item.error { throw error }
            guard ContinuousClock.now < deadline else { throw URLError(.timedOut) }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let result = PrerollResult()
        let ready = expectation(description: "外源夹具原生 preroll 完成")
        player.preroll(atRate: 1) { success in
            Task { @MainActor in
                result.succeeded = success
                ready.fulfill()
            }
        }
        defer { if result.succeeded == nil { player.cancelPendingPrerolls() } }
        await fulfillment(of: [ready], timeout: 30)
        guard result.succeeded == true else { throw URLError(.cannotDecodeContentData) }
        service.play()
    }

    /// 只按实际处理帧与已应用参数修订选择样本，墙钟仅作为失败截止时间。
    private func samples(graph: AudioEffectGraph, item: AVPlayerItem, player: AVQueuePlayer) async throws -> [Float] {
        let revision = graph.makeParameters().revision
        let deadline = ContinuousClock.now.advanced(by: .seconds(12))
        var window: Range<Int>?
        while ContinuousClock.now < deadline {
            if let error = player.error ?? item.error { throw error }
            graph.refreshDiagnostics(for: item)
            switch graph.availability {
            case .unsupported(let reason), .failed(let reason):
                XCTFail(reason)
                throw URLError(.cannotDecodeContentData)
            default: break
            }
            let diagnostics = graph.diagnostics
            if window == nil, diagnostics.appliedRevision == revision, diagnostics.processedFrames > 0,
               let rate = graph.sampleRate {
                let start = Int(diagnostics.processedFrames) + Int(rate * 0.1)
                window = start ..< start + Int(rate * 0.2)
            }
            if let window, diagnostics.processedFrames >= UInt64(window.upperBound) {
                let output = graph.capturedOutput(for: item, capacity: Self.captureCapacity)
                guard output.left.count >= window.upperBound else {
                    XCTFail("实际 PCM 捕获不足：\(diagnostics)")
                    throw URLError(.dataLengthExceedsMaximum)
                }
                let result = Array(output.left[window])
                XCTAssertTrue(result.allSatisfy(\.isFinite))
                return result
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTFail("未收到所需的 Tap 输出：\(graph.diagnostics)")
        throw URLError(.timedOut)
    }

    private func rms(_ samples: [Float]) -> Double {
        sqrt(samples.reduce(0) { $0 + Double($1) * Double($1) } / Double(samples.count))
    }
}

/// 可控下载边界故意允许取消后的结果迟到；资产读取和 Tap 仍使用生产实现。
@MainActor
private final class ManualExternalAudioPreparation {
    struct Request {
        let url: URL
        let context: SourceRequestContext
        let identity: String
        let progress: @Sendable (HLSAudioPreparation.Progress) -> Void
        var continuation: CheckedContinuation<HLSAudioPreparation.PreparedAudio, Error>?
    }
    private(set) var requests: [Request] = []

    func prepare(url: URL, context: SourceRequestContext, identity: String,
                 progress: @escaping @Sendable (HLSAudioPreparation.Progress) -> Void) async throws -> HLSAudioPreparation.PreparedAudio {
        try await withCheckedThrowingContinuation { continuation in
            requests.append(Request(url: url, context: context, identity: identity, progress: progress, continuation: continuation))
        }
    }

    func complete(_ index: Int, copying fixture: URL) throws -> URL {
        let continuation = try XCTUnwrap(requests[index].continuation)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("neiro-prepared-effects-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let destination = directory.appendingPathComponent("audio.caf")
        try FileManager.default.copyItem(at: fixture, to: destination)
        requests[index].continuation = nil
        continuation.resume(returning: HLSAudioPreparation.PreparedAudio(url: destination,
            sourceIdentity: requests[index].identity, duration: 24, directoryURL: directory))
        return destination
    }

    func reject(_ index: Int, error: Error) throws {
        let continuation = try XCTUnwrap(requests[index].continuation)
        requests[index].continuation = nil
        continuation.resume(throwing: error)
    }

    func cancelOutstanding() {
        for index in requests.indices {
            requests[index].continuation?.resume(throwing: CancellationError())
            requests[index].continuation = nil
        }
    }
}
