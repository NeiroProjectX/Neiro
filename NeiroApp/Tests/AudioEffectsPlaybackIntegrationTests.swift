import AVFoundation
import Foundation
import SwiftData
import UniformTypeIdentifiers
import XCTest
@testable import Neiro

/// Exercises the production preparation/seek/play chain with real bundled audio tracks.
/// Only AVPlayer's SDK boundary is controlled; playback decisions remain in the service.
@MainActor
final class AudioEffectsPlaybackIntegrationTests: XCTestCase {
    func testDefaultEffectsPreparationSupportsLocalAsmrOneAudio() async throws {
        let fixture = try await EffectsPlaybackFixture.load(id: "default-local")
        let player = AVQueuePlayer()
        let service = AudioPlayerService(player: player, systemIntegrationEnabled: false)
        defer { service.stopPlayback() }
        service.playQueue([fixture.audioTrack])
        let task = try XCTUnwrap(service.itemPreparationTask)
        await task.value
        let item = try XCTUnwrap(player.currentItem)
        XCTAssertTrue((item.asset as? AVURLAsset)?.url.isFileURL == true)
        XCTAssertEqual(service.audioEffects.availability, .attached)
        XCTAssertNotNil(item.audioMix)
        XCTAssertNil(service.error)
    }

    func testDefaultEffectsPreparationSupportsAsmrOneResourceLoaderAsset() async throws {
        let sourceURL = try XCTUnwrap(URL(string: "https://api.asmr.one/api/media/stream/1/2"))
        let key = try XCTUnwrap(AudioCacheKey(workId: 1, hash: "1/2"))
        let assetURL = try XCTUnwrap(AudioCacheResourceLoader.assetURL(for: sourceURL, key: key, generation: 1))
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [EffectsFixtureHTTPProtocol.self]
        configuration.timeoutIntervalForRequest = 5
        configuration.timeoutIntervalForResource = 10
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let client = AudioCacheHTTPClient(session: session)
        let fixture = try await EffectsPlaybackFixture.load(id: "cached-fixture")
        let bytes = try Data(contentsOf: fixture.url)
        let probeRange = try XCTUnwrap(ByteRange(lower: 0, upper: 0))
        let probe = try await client.fetch(url: sourceURL, range: probeRange)
        XCTAssertEqual(probe.statusCode, 206)
        XCTAssertEqual(probe.data, Data(bytes.prefix(1)))
        XCTAssertEqual(probe.contentRange, "bytes 0-0/\(bytes.count)")
        XCTAssertEqual(audioContentTypeIdentifier(mime: probe.contentType, url: sourceURL), UTType.wav.identifier)
        let tailRange = try XCTUnwrap(ByteRange(lower: Int64(bytes.count - 64), upper: Int64(bytes.count - 1)))
        let tail = try await client.fetch(url: sourceURL, range: tailRange)
        XCTAssertEqual(tail.data, Data(bytes.suffix(64)), "实际 HTTP 夹具必须返回准确的末尾区间")
        let loader = AudioCacheResourceLoader(sourceURL: sourceURL, cacheKey: key, generation: 1,
                                              generationGate: AudioResourceGenerationGate(initialValue: 1),
                                              httpClient: client)
        let asset = AVURLAsset(url: assetURL)
        asset.resourceLoader.setDelegate(loader, queue: loader.delegateQueue)
        let item = AVPlayerItem(asset: asset)
        // 仅替换网络传输为本地 WAV；资产解析、音效准备与 Tap 安装使用生产实现。
        let service = AudioPlayerService(systemIntegrationEnabled: false, itemFactory: { _ in item })
        defer {
            service.stopPlayback()
            loader.cancel()
        }
        service.playQueue([AudioTrack(id: "cached-official", title: "cached.wav",
                                      streamUrl: sourceURL.absoluteString, workId: 1, hash: "1/2",
                                      mediaRoute: .asmrOne)])
        let task = try XCTUnwrap(service.itemPreparationTask)
        let prepared = expectation(description: "The real cached asset completed effects preparation")
        Task { @MainActor in
            await task.value
            prepared.fulfill()
        }
        await fulfillment(of: [prepared], timeout: 10)
        XCTAssertEqual((item.asset as? AVURLAsset)?.url.host, "resource")
        let diagnostics = "itemError=\(String(describing: item.error)), errorLog=\(String(describing: item.errorLog()?.events.map { ($0.errorDomain, $0.errorStatusCode, $0.errorComment) }))"
        XCTAssertEqual(service.audioEffects.availability, .attached, diagnostics)
        XCTAssertNotNil(item.audioMix, diagnostics)
        XCTAssertNil(service.error, diagnostics)
    }

    func testDefaultEffectsPreparationHonorsExternalCapabilityAndRestoresOfficialAudio() async throws {
        let fixture = try await EffectsPlaybackFixture.load(id: "official-after-external")
        let external = AudioTrack(id: "external", title: "external.wav", streamUrl: fixture.url.absoluteString,
                                  mediaRoute: .external(ExternalMediaRoute(headers: [:], userAgent: "Neiro/Test",
                                                                           supportsByteRangeCache: false,
                                                                           supportsAudioEffects: false,
                                                                           requiresPerPlaybackResolution: false)))
        let player = AVQueuePlayer()
        let service = AudioPlayerService(player: player, systemIntegrationEnabled: false)
        defer { service.stopPlayback() }
        service.playQueue([external, fixture.audioTrack])
        let externalTask = try XCTUnwrap(service.itemPreparationTask)
        await externalTask.value
        XCTAssertEqual(service.audioEffects.availability, .unsupported("外部音源暂不支持音效，继续播放原声"))
        XCTAssertNil(player.currentItem?.audioMix)

        service.playNext()
        let officialTask = try XCTUnwrap(service.itemPreparationTask)
        await officialTask.value
        XCTAssertEqual(service.currentTrack?.id, fixture.audioTrack.id)
        XCTAssertEqual(service.audioEffects.availability, .attached)
        XCTAssertNotNil(player.currentItem?.audioMix)
        XCTAssertNil(service.error)
    }

    func testLateTrackAfterRapidTrackSwitchCannotReplaceCurrentEffects() async throws {
        let first = try await EffectsPlaybackFixture.load(id: "first")
        let second = try await EffectsPlaybackFixture.load(id: "second")
        let harness = EffectsPlaybackHarness(items: [first.item, second.item])
        defer { harness.dispose() }

        harness.service.playQueue([first.audioTrack, second.audioTrack])
        let firstTask = try await preparationTask(in: harness, for: first.item)
        let firstGeneration = harness.service.playbackGeneration
        harness.service.playNext()
        let secondTask = try await preparationTask(in: harness, for: second.item)
        XCTAssertGreaterThan(harness.service.playbackGeneration, firstGeneration)
        XCTAssertEqual(harness.graph.availability, .preparing)
        XCTAssertEqual(harness.player.rate, 0)

        try harness.loader.resolve(second.item, with: .track(second.assetTrack))
        await secondTask.value
        XCTAssertTrue(harness.player.currentItem === second.item)
        XCTAssertNotNil(second.item.audioMix)
        XCTAssertEqual(harness.graph.availability, .attached)
        XCTAssertEqual(harness.player.rate, 1)
        let playCalls = harness.player.playCalls

        try harness.loader.resolve(first.item, with: .track(first.assetTrack))
        await firstTask.value
        XCTAssertTrue(harness.player.currentItem === second.item)
        XCTAssertNil(first.item.audioMix, "取消后返回的旧音轨不能再安装 Tap")
        XCTAssertNotNil(second.item.audioMix)
        XCTAssertEqual(harness.graph.availability, .attached)
        XCTAssertEqual(harness.player.playCalls, playCalls)
        XCTAssertNil(harness.service.error)
    }

    func testLateLoadFailureCannotFailTheReplacementTrack() async throws {
        let first = try await EffectsPlaybackFixture.load(id: "first")
        let second = try await EffectsPlaybackFixture.load(id: "second")
        let harness = EffectsPlaybackHarness(items: [first.item, second.item])
        defer { harness.dispose() }

        harness.service.playQueue([first.audioTrack, second.audioTrack])
        let firstTask = try await preparationTask(in: harness, for: first.item)
        harness.service.playNext()
        let secondTask = try await preparationTask(in: harness, for: second.item)
        let reason = "测试音源明确不支持混音"
        try harness.loader.resolve(second.item, with: .unsupported(reason))
        await secondTask.value

        try harness.loader.reject(first.item, with: EffectsFixtureLoadError.denied)
        await firstTask.value
        XCTAssertTrue(harness.player.currentItem === second.item)
        XCTAssertEqual(harness.graph.availability, .unsupported(reason))
        XCTAssertNil(first.item.audioMix)
        XCTAssertNil(second.item.audioMix)
        XCTAssertEqual(harness.player.rate, 1)
        XCTAssertTrue(harness.service.wantsToPlay)
        XCTAssertNil(harness.service.error)
        XCTAssertNil(harness.service.recoveryTask)
    }

    func testNativeFallbackWithinSameGenerationRejectsOldPreparation() async throws {
        let fixture = try await EffectsPlaybackFixture.load(id: "fallback")
        let harness = EffectsPlaybackHarness(items: [fixture.item])
        defer { harness.dispose() }

        harness.service.playQueue([fixture.audioTrack])
        let oldTask = try await preparationTask(in: harness, for: fixture.item)
        let generation = harness.service.playbackGeneration
        harness.service.replaceCurrentItemWithNativeStream(fixture.url, generation: generation)
        let replacement = try XCTUnwrap(harness.player.currentItem)
        XCTAssertFalse(replacement === fixture.item)
        XCTAssertEqual(harness.service.playbackGeneration, generation)
        XCTAssertTrue(harness.player.seekTargets.isEmpty, "起播 0 秒回落原生流不应注入多余 zero seek")
        let replacementTask = try await preparationTask(in: harness, for: replacement)
        let replacementTracks = try await replacement.asset.loadTracks(withMediaType: .audio)
        let replacementTrack = try XCTUnwrap(replacementTracks.first)
        try harness.loader.resolve(replacement, with: .track(replacementTrack))
        await replacementTask.value
        XCTAssertEqual(harness.graph.availability, .attached)
        XCTAssertNotNil(replacement.audioMix)

        try harness.loader.resolve(fixture.item, with: .unsupported("迟到的旧音源结果"))
        await oldTask.value
        XCTAssertTrue(harness.player.currentItem === replacement)
        XCTAssertEqual(harness.service.playbackGeneration, generation)
        XCTAssertEqual(harness.graph.availability, .attached)
        XCTAssertNotNil(replacement.audioMix)
        XCTAssertNil(fixture.item.audioMix)
        XCTAssertNil(harness.service.error)
    }

    func testStopDuringPreparationRejectsLateTrackAndKeepsCurrentItemStopped() async throws {
        let fixture = try await EffectsPlaybackFixture.load(id: "stop")
        let harness = EffectsPlaybackHarness(items: [fixture.item])
        defer { harness.dispose() }

        harness.service.playQueue([fixture.audioTrack], seekTo: 90)
        let task = try await preparationTask(in: harness, for: fixture.item)
        harness.service.stop()
        XCTAssertTrue(harness.player.currentItem === fixture.item)
        XCTAssertEqual(harness.graph.availability, .idle)
        try harness.loader.resolve(fixture.item, with: .track(fixture.assetTrack))
        await task.value

        XCTAssertTrue(harness.player.currentItem === fixture.item)
        XCTAssertNil(fixture.item.audioMix)
        XCTAssertEqual(harness.graph.availability, .idle)
        XCTAssertEqual(harness.player.rate, 0)
        XCTAssertEqual(harness.player.playCalls, 0)
        XCTAssertTrue(harness.player.seekTargets.isEmpty, "未准备好的 item 不提交物理 seek；恢复时从零重建")
        XCTAssertEqual(harness.service.position, 0)
        XCTAssertFalse(harness.service.wantsToPlay)
    }

    func testStopPlaybackDuringPreparationCannotRepopulateClearedGraph() async throws {
        let fixture = try await EffectsPlaybackFixture.load(id: "clear")
        let harness = EffectsPlaybackHarness(items: [fixture.item])
        defer { harness.dispose() }

        harness.service.playQueue([fixture.audioTrack])
        let task = try await preparationTask(in: harness, for: fixture.item)
        harness.service.stopPlayback()
        try harness.loader.resolve(fixture.item, with: .track(fixture.assetTrack))
        await task.value

        XCTAssertNil(harness.player.currentItem)
        XCTAssertNil(harness.service.currentTrack)
        XCTAssertTrue(harness.service.queue.isEmpty)
        XCTAssertNil(fixture.item.audioMix)
        XCTAssertEqual(harness.graph.availability, .idle)
        XCTAssertEqual(harness.player.rate, 0)
        XCTAssertEqual(harness.player.playCalls, 0)
        XCTAssertFalse(harness.service.wantsToPlay)
    }

    func testPauseAndSpeedChangesDuringPreparationRequireExplicitResume() async throws {
        let fixture = try await EffectsPlaybackFixture.load(id: "pause")
        let harness = EffectsPlaybackHarness(items: [fixture.item])
        defer { harness.dispose() }

        harness.service.playQueue([fixture.audioTrack])
        let task = try await preparationTask(in: harness, for: fixture.item)
        harness.service.setSpeed(1.5)
        XCTAssertTrue(harness.service.wantsToPlay)
        XCTAssertEqual(harness.player.rate, 0, "ready item 仍需等待音效准备")
        XCTAssertEqual(harness.player.playCalls, 0)
        harness.service.pause()
        harness.service.setSpeed(1.25)
        try harness.loader.resolve(fixture.item, with: .track(fixture.assetTrack))
        await task.value

        XCTAssertEqual(harness.graph.availability, .attached)
        XCTAssertEqual(harness.player.rate, 0)
        XCTAssertEqual(harness.player.playCalls, 0)
        XCTAssertFalse(harness.service.wantsToPlay)
        harness.service.play()
        XCTAssertEqual(harness.player.rate, 1.25)
        XCTAssertTrue(harness.service.wantsToPlay)
        XCTAssertNotNil(fixture.item.audioMix)
    }

    func testLatestSeekDuringPreparationReplacesRestorationBeforePlayback() async throws {
        let fixture = try await EffectsPlaybackFixture.load(id: "pending-seek")
        let harness = EffectsPlaybackHarness(items: [fixture.item])
        defer { harness.dispose() }

        harness.service.playQueue([fixture.audioTrack], seekTo: 90)
        let task = try await preparationTask(in: harness, for: fixture.item)
        harness.service.seek(to: 25)
        harness.service.seek(to: 55)
        XCTAssertTrue(harness.player.seekTargets.isEmpty, "音效准备完成前只记录最新位置")
        try harness.loader.resolve(fixture.item, with: .track(fixture.assetTrack))
        await task.value

        XCTAssertEqual(harness.player.seekTargets, [55])
        XCTAssertEqual(harness.service.position, 55)
        XCTAssertEqual(harness.graph.availability, .attached)
        XCTAssertEqual(harness.player.rate, 0, "定位 completion 返回前不能启动")
        harness.service.setSpeed(1.5)
        XCTAssertEqual(harness.player.rate, 0)
        try harness.player.completeNextSeek()
        await drainMainQueue()
        XCTAssertEqual(harness.player.rate, 1.5)
        XCTAssertEqual(harness.player.seekTargets, [55])
    }

    func testOldSeekCompletionCannotReleaseLatestSeekPlaybackGate() async throws {
        let fixture = try await EffectsPlaybackFixture.load(id: "seek-completion")
        let harness = EffectsPlaybackHarness(items: [fixture.item])
        defer { harness.dispose() }

        harness.service.playQueue([fixture.audioTrack], seekTo: 90)
        let task = try await preparationTask(in: harness, for: fixture.item)
        try harness.loader.resolve(fixture.item, with: .track(fixture.assetTrack))
        await task.value
        harness.service.seek(to: 25)
        XCTAssertEqual(harness.player.seekTargets, [90, 25])
        try harness.player.completeNextSeek()
        await drainMainQueue()
        XCTAssertEqual(harness.player.rate, 0)
        XCTAssertEqual(harness.player.playCalls, 0, "旧 completion 不得解除新定位的门禁")
        XCTAssertEqual(harness.service.position, 25)

        try harness.player.completeNextSeek()
        await drainMainQueue()
        XCTAssertEqual(harness.player.rate, 1)
        XCTAssertEqual(harness.player.playCalls, 1)
        XCTAssertEqual(harness.service.position, 25)
    }

    func testMediaResetWithoutAutoResumeWaitsForExplicitPlayAfterPreparation() async throws {
        let first = try await EffectsPlaybackFixture.load(id: "reset")
        let replacement = try await EffectsPlaybackFixture.load(id: "reset")
        let harness = EffectsPlaybackHarness(items: [first.item, replacement.item])
        defer { harness.dispose() }

        harness.service.playQueue([first.audioTrack], seekTo: 45)
        let oldTask = try await preparationTask(in: harness, for: first.item)
        harness.service.rebuildCurrentItemAfterMediaReset(allowResume: false)
        let newTask = try await preparationTask(in: harness, for: replacement.item)
        try harness.loader.resolve(replacement.item, with: .track(replacement.assetTrack))
        await newTask.value
        XCTAssertEqual(harness.player.seekTargets, [45])
        try harness.player.completeNextSeek()
        await drainMainQueue()
        harness.service.setSpeed(1.5)
        XCTAssertTrue(harness.service.wantsToPlay, "保留意图不代表获得自动恢复许可")
        XCTAssertEqual(harness.player.rate, 0)
        XCTAssertEqual(harness.player.playCalls, 0)

        try harness.loader.resolve(first.item, with: .track(first.assetTrack))
        await oldTask.value
        XCTAssertNil(first.item.audioMix)
        XCTAssertEqual(harness.graph.availability, .attached)
        harness.service.play()
        XCTAssertTrue(harness.player.currentItem === replacement.item)
        XCTAssertEqual(harness.player.rate, 1.5)
        XCTAssertEqual(harness.service.position, 45)
    }

    func testTrackLoadErrorRemainsFailureInsteadOfUnsupportedPlayback() async throws {
        let fixture = try await EffectsPlaybackFixture.load(id: "failure")
        let harness = EffectsPlaybackHarness(items: [fixture.item])
        defer { harness.dispose() }

        harness.service.playQueue([fixture.audioTrack])
        let task = try await preparationTask(in: harness, for: fixture.item)
        try harness.loader.reject(fixture.item, with: EffectsFixtureLoadError.denied)
        await task.value

        let message = NetworkErrorText.message(for: EffectsFixtureLoadError.denied,
                                               fallback: "音频或视频播放失败，请重试")
        XCTAssertEqual(harness.service.error, message)
        XCTAssertEqual(harness.graph.availability, .failed(message))
        XCTAssertNil(fixture.item.audioMix)
        XCTAssertEqual(harness.player.rate, 0)
        XCTAssertEqual(harness.player.playCalls, 0)
        XCTAssertFalse(harness.service.wantsToPlay)
        XCTAssertNil(harness.service.recoveryTask)
    }

    func testMetadataAndItemFailureForSameItemPreserveOneRecoveryAttempt() async throws {
        let fixture = try await EffectsPlaybackFixture.load(id: "duplicate-failure")
        let harness = EffectsPlaybackHarness(items: [fixture.item])
        defer { harness.dispose() }
        let track = AudioTrack(id: "1-100/200", title: "Recovery fixture",
                               streamUrl: fixture.url.absoluteString, duration: 180,
                               workId: 1, hash: "100/200", sourcePath: fixture.url.path, mediaRoute: .asmrOne)
        let key = try XCTUnwrap(AudioCacheKey(track: track))

        harness.service.playQueue([track])
        let preparation = try await preparationTask(in: harness, for: fixture.item)
        let failure = URLError(.timedOut)
        try harness.loader.reject(fixture.item, with: failure)
        await preparation.value
        let recovery = try XCTUnwrap(harness.service.recoveryTask)
        let window = try XCTUnwrap(harness.service.recoveryPolicy.window(for: key))
        XCTAssertEqual(window.rebuildsUsed, 1)

        // The SDK may report the same failing asset after the metadata loader has failed.
        harness.service.playerItemFailed(fixture.item, generation: harness.service.playbackGeneration,
                                         error: URLError(.cannotConnectToHost))
        XCTAssertFalse(recovery.isCancelled)
        XCTAssertNotNil(harness.service.recoveryTask)
        XCTAssertEqual(harness.service.recoveryPolicy.window(for: key), window)
        let expectedMessage = NetworkErrorText.message(for: failure, fallback: "音频或视频播放失败，请重试")
        XCTAssertEqual(harness.service.error, expectedMessage)
        XCTAssertEqual(harness.graph.availability, .failed(expectedMessage))
        XCTAssertNil(fixture.item.audioMix)
        XCTAssertEqual(harness.player.rate, 0)
    }

    private func preparationTask(in harness: EffectsPlaybackHarness,
                                 for item: AVPlayerItem) async throws -> Task<Void, Never> {
        let task = try XCTUnwrap(harness.service.itemPreparationTask)
        await fulfillment(of: [harness.loader.expectRequest(for: item)], timeout: 2)
        await drainMainQueue()
        return task
    }

    func testPrivacyClearDuringPreparationDoesNotInvalidateCurrentItem() async throws {
        let fixture = try await EffectsPlaybackFixture.load(id: "privacy-prepare")
        let harness = EffectsPlaybackHarness(items: [fixture.item])
        let (coordinator, _) = try makePersistence()
        harness.service.persistenceCoordinator = coordinator
        defer { harness.dispose() }
        harness.service.playQueue([trackedTrack(fixture)])
        let task = try await preparationTask(in: harness, for: fixture.item)
        let generation = harness.service.playbackGeneration
        let outcome = await harness.service.privacyClearAll()
        XCTAssertNil(outcome.diagnostics)
        XCTAssertEqual(harness.service.playbackGeneration, generation)
        try harness.loader.resolve(fixture.item, with: .track(fixture.assetTrack))
        await task.value
        XCTAssertNotNil(fixture.item.audioMix)
        XCTAssertEqual(harness.player.rate, 1)
        XCTAssertEqual(harness.graph.availability, .attached)
    }

    func testPrivacyClearDuringSeekDoesNotLeavePlaybackGateClosed() async throws {
        let fixture = try await EffectsPlaybackFixture.load(id: "privacy-seek")
        let harness = EffectsPlaybackHarness(items: [fixture.item])
        let (coordinator, _) = try makePersistence()
        harness.service.persistenceCoordinator = coordinator
        defer { harness.dispose() }
        harness.service.playQueue([trackedTrack(fixture)], seekTo: 42)
        let task = try await preparationTask(in: harness, for: fixture.item)
        try harness.loader.resolve(fixture.item, with: .track(fixture.assetTrack))
        await task.value
        XCTAssertEqual(harness.player.rate, 0)
        let outcome = await harness.service.privacyClearWork(workID: 1)
        XCTAssertNil(outcome.diagnostics)
        try harness.player.completeNextSeek()
        await drainMainQueue()
        XCTAssertEqual(harness.player.rate, 1)
        XCTAssertEqual(harness.service.position, 42)
    }

    func testTapSourceFailureBeforeItemErrorStillUsesExistingRecovery() async throws {
        let fixture = try await EffectsPlaybackFixture.load(id: "source-order")
        let harness = EffectsPlaybackHarness(items: [fixture.item])
        defer { harness.dispose() }
        harness.service.playQueue([trackedTrack(fixture)])
        let task = try await preparationTask(in: harness, for: fixture.item)
        try harness.loader.resolve(fixture.item, with: .track(fixture.assetTrack))
        await task.value
        fixture.item.sourceFailure = NSError(domain: NSOSStatusErrorDomain, code: -1)
        harness.service.audioEffectsFailed(fixture.item, sourceError: -1, message: "取源失败")
        XCTAssertEqual(harness.player.rate, 0)
        XCTAssertFalse(harness.service.wantsToPlay)
        harness.service.playerItemFailed(fixture.item, generation: harness.service.playbackGeneration,
                                         error: URLError(.timedOut))
        let recovery = try XCTUnwrap(harness.service.recoveryTask)
        harness.service.playerItemFailed(fixture.item, generation: harness.service.playbackGeneration,
                                         error: URLError(.cannotConnectToHost))
        XCTAssertFalse(recovery.isCancelled)
        XCTAssertNotNil(harness.service.recoveryTask)
    }

    func testUserPauseAfterTapSourceFailureCancelsRecoveryIntent() async throws {
        let fixture = try await EffectsPlaybackFixture.load(id: "source-cancel")
        let harness = EffectsPlaybackHarness(items: [fixture.item])
        defer { harness.dispose() }
        harness.service.playQueue([trackedTrack(fixture)])
        let task = try await preparationTask(in: harness, for: fixture.item)
        try harness.loader.resolve(fixture.item, with: .track(fixture.assetTrack))
        await task.value
        harness.service.audioEffectsFailed(fixture.item, sourceError: -1, message: "取源失败")
        harness.service.pause()
        harness.service.playerItemFailed(fixture.item, generation: harness.service.playbackGeneration,
                                         error: URLError(.timedOut))
        XCTAssertNil(harness.service.recoveryTask)
        XCTAssertFalse(harness.service.wantsToPlay)
    }

    func testTapKnownSourceFailureSchedulesOnceWithoutWaitingForItemFailure() async throws {
        let fixture = try await EffectsPlaybackFixture.load(id: "tap-source-only")
        let harness = EffectsPlaybackHarness(items: [fixture.item])
        defer { harness.dispose() }
        let track = trackedTrack(fixture)
        let key = try XCTUnwrap(AudioCacheKey(track: track))
        harness.service.playQueue([track])
        let preparation = try await preparationTask(in: harness, for: fixture.item)
        try harness.loader.resolve(fixture.item, with: .track(fixture.assetTrack))
        await preparation.value
        fixture.item.sourceFailure = NSError(domain: AVFoundationErrorDomain, code: AVError.Code.unknown.rawValue,
                                             userInfo: [NSUnderlyingErrorKey: URLError(.timedOut)])
        harness.service.audioEffectsFailed(fixture.item, sourceError: -1, message: "取源失败")

        XCTAssertEqual(fixture.item.status, .readyToPlay, "测试没有提交 item.status 失败或 KVO")
        let scheduled = try XCTUnwrap(harness.service.recoveryTask)
        let window = try XCTUnwrap(harness.service.recoveryPolicy.window(for: key))
        XCTAssertEqual(window.rebuildsUsed, 1)
        XCTAssertFalse(harness.service.wantsToPlay)
        XCTAssertEqual(harness.player.rate, 0)
        harness.service.audioEffectsFailed(fixture.item, sourceError: -1, message: "重复取源失败")
        harness.service.playerItemFailed(fixture.item, generation: harness.service.playbackGeneration,
                                         error: URLError(.networkConnectionLost))
        XCTAssertFalse(scheduled.isCancelled)
        XCTAssertNotNil(harness.service.recoveryTask)
        XCTAssertEqual(harness.service.recoveryPolicy.window(for: key), window)

        harness.service.pause()
        XCTAssertTrue(scheduled.isCancelled)
        XCTAssertNil(harness.service.recoveryTask)
        harness.service.playerItemFailed(fixture.item, generation: harness.service.playbackGeneration,
                                         error: URLError(.timedOut))
        XCTAssertNil(harness.service.recoveryTask, "暂停后迟到的 KVO 不得重新安排恢复")
    }

    func testTapErrorsDoNotTreatBareStatusOrAuthenticationFailureAsTransientNetworkErrors() async throws {
        let failures: [Error?] = [
            nil,
            NSError(domain: NSOSStatusErrorDomain, code: URLError.timedOut.rawValue),
            URLError(.userAuthenticationRequired),
            AudioCacheResourceLoaderError.httpStatus(401)
        ]
        for failure in failures {
            let fixture = try await EffectsPlaybackFixture.load(id: "tap-nonrecoverable")
            let harness = EffectsPlaybackHarness(items: [fixture.item])
            defer { harness.dispose() }
            let track = trackedTrack(fixture)
            let key = try XCTUnwrap(AudioCacheKey(track: track))
            harness.service.playQueue([track])
            let preparation = try await preparationTask(in: harness, for: fixture.item)
            try harness.loader.resolve(fixture.item, with: .track(fixture.assetTrack))
            await preparation.value
            fixture.item.sourceFailure = failure
            harness.service.audioEffectsFailed(fixture.item, sourceError: Int32(URLError.timedOut.rawValue), message: "取源失败")
            XCTAssertNil(harness.service.recoveryTask)
            XCTAssertNil(harness.service.recoveryPolicy.window(for: key))
            XCTAssertNotNil(harness.service.error)
            XCTAssertEqual(harness.player.rate, 0)
            XCTAssertFalse(harness.service.wantsToPlay)
        }
    }

    func testPitchModeUpdatesCurrentItemWithoutStartingPausedPlayback() async throws {
        let fixture = try await EffectsPlaybackFixture.load(id: "pitch-paused")
        let harness = EffectsPlaybackHarness(items: [fixture.item])
        defer { harness.dispose() }
        XCTAssertEqual(harness.service.playbackPitchMode, .preserve)
        harness.service.playQueue([fixture.audioTrack])
        let preparation = try await preparationTask(in: harness, for: fixture.item)
        XCTAssertEqual(fixture.item.audioTimePitchAlgorithm, .spectral)
        harness.service.pause()
        harness.service.setSpeed(1.5)
        harness.service.setPlaybackPitchMode(.followSpeed)
        XCTAssertEqual(fixture.item.audioTimePitchAlgorithm, .varispeed)
        XCTAssertEqual(harness.player.playCalls, 0)
        XCTAssertFalse(harness.service.wantsToPlay)
        try harness.loader.resolve(fixture.item, with: .track(fixture.assetTrack))
        await preparation.value
        harness.graph.setEnabled(true)
        harness.service.setPlaybackPitchMode(.preserve)
        harness.graph.setEnabled(false)
        XCTAssertEqual(fixture.item.audioTimePitchAlgorithm, .spectral)
        XCTAssertEqual(harness.service.speed, 1.5)
        XCTAssertEqual(harness.player.rate, 0)
        XCTAssertEqual(harness.player.playCalls, 0)
        harness.service.play()
        let playCalls = harness.player.playCalls
        harness.service.setPlaybackPitchMode(.followSpeed)
        XCTAssertEqual(fixture.item.audioTimePitchAlgorithm, .varispeed)
        XCTAssertEqual(harness.player.rate, 1.5)
        XCTAssertEqual(harness.player.playCalls, playCalls, "切换音调算法不能重复发送播放命令")
    }

    func testPitchModeSurvivesTrackChangesAndMediaReset() async throws {
        let first = try await EffectsPlaybackFixture.load(id: "pitch-first")
        let next = try await EffectsPlaybackFixture.load(id: "pitch-next")
        let reset = try await EffectsPlaybackFixture.load(id: "pitch-next")
        let harness = EffectsPlaybackHarness(items: [first.item, next.item, reset.item])
        defer { harness.dispose() }
        harness.service.setPlaybackPitchMode(.followSpeed)
        harness.service.setSpeed(1.25)
        harness.service.playQueue([first.audioTrack, next.audioTrack])
        let firstTask = try await preparationTask(in: harness, for: first.item)
        try harness.loader.resolve(first.item, with: .track(first.assetTrack))
        await firstTask.value
        XCTAssertEqual(first.item.audioTimePitchAlgorithm, .varispeed)
        harness.service.playNext()
        let nextTask = try await preparationTask(in: harness, for: next.item)
        try harness.loader.resolve(next.item, with: .track(next.assetTrack))
        await nextTask.value
        XCTAssertEqual(next.item.audioTimePitchAlgorithm, .varispeed)
        XCTAssertEqual(harness.player.rate, 1.25)

        harness.service.rebuildCurrentItemAfterMediaReset(allowResume: false)
        let resetTask = try await preparationTask(in: harness, for: reset.item)
        try harness.loader.resolve(reset.item, with: .track(reset.assetTrack))
        await resetTask.value
        XCTAssertEqual(reset.item.audioTimePitchAlgorithm, .varispeed)
        XCTAssertEqual(harness.service.playbackPitchMode, .followSpeed)
        XCTAssertEqual(harness.service.speed, 1.25)
        XCTAssertEqual(harness.player.rate, 0)
        try harness.player.completeNextSeek()
        await drainMainQueue()
        XCTAssertEqual(harness.player.rate, 0)
        let playCalls = harness.player.playCalls
        harness.service.setPlaybackPitchMode(.preserve)
        XCTAssertEqual(reset.item.audioTimePitchAlgorithm, .spectral)
        XCTAssertEqual(harness.player.playCalls, playCalls)
        XCTAssertEqual(harness.player.rate, 0)
    }

    func testAudioFailureSettlesPlayingTailExactlyOnce() async throws {
        let fixture = try await EffectsPlaybackFixture.load(id: "failure-tail")
        let harness = EffectsPlaybackHarness(items: [fixture.item])
        let (coordinator, store) = try makePersistence()
        harness.service.persistenceCoordinator = coordinator
        defer { harness.dispose() }
        harness.service.playQueue([trackedTrack(fixture)])
        let task = try await preparationTask(in: harness, for: fixture.item)
        try harness.loader.resolve(fixture.item, with: .track(fixture.assetTrack))
        await task.value
        harness.player.reportTimeControl(.playing)
        await drainMainQueue()
        await harness.service.waitForPendingPersistence()
        XCTAssertTrue(harness.service.isPlaying)
        try await Task.sleep(nanoseconds: 30_000_000)
        harness.service.audioEffectsFailed(fixture.item, message: "DSP 故障")
        await harness.service.waitForPendingPersistence()
        let first = await store.fetchHistory(workID: 1)
        let seconds = try XCTUnwrap(first).totalListenSeconds
        XCTAssertGreaterThan(seconds, 0, "五秒周期tick之前的尾段也必须结算")
        harness.service.audioEffectsFailed(fixture.item, message: "重复故障")
        await harness.service.waitForPendingPersistence()
        let second = await store.fetchHistory(workID: 1)
        XCTAssertEqual(try XCTUnwrap(second).totalListenSeconds, seconds)
    }

    func testNativeFallbackSettlesPlayingTailBeforeReplacingItem() async throws {
        let fixture = try await EffectsPlaybackFixture.load(id: "fallback-tail")
        let harness = EffectsPlaybackHarness(items: [fixture.item])
        let (coordinator, store) = try makePersistence()
        harness.service.persistenceCoordinator = coordinator
        defer { harness.dispose() }
        harness.service.playQueue([trackedTrack(fixture)])
        let task = try await preparationTask(in: harness, for: fixture.item)
        try harness.loader.resolve(fixture.item, with: .track(fixture.assetTrack))
        await task.value
        harness.player.reportTimeControl(.playing)
        await drainMainQueue()
        await harness.service.waitForPendingPersistence()
        try await Task.sleep(nanoseconds: 30_000_000)
        harness.service.replaceCurrentItemWithNativeStream(fixture.url,
                                                           generation: harness.service.playbackGeneration)
        let replacement = try XCTUnwrap(harness.player.currentItem)
        _ = try await preparationTask(in: harness, for: replacement)
        await harness.service.waitForPendingPersistence()
        let history = await store.fetchHistory(workID: 1)
        XCTAssertGreaterThan(try XCTUnwrap(history).totalListenSeconds, 0)
        XCTAssertEqual(harness.player.rate, 0)
    }

    private func trackedTrack(_ fixture: EffectsPlaybackFixture) -> AudioTrack {
        AudioTrack(id: "1-100/200", title: fixture.audioTrack.title,
                   streamUrl: "https://example.invalid/audio.mp3", duration: 180,
                   workId: 1, hash: "100/200", mediaRoute: .asmrOne)
    }

    func testNativeFallbackDuringMediaResetConsumesOnlySavedResetPosition() async throws {
        let first = try await EffectsPlaybackFixture.load(id: "reset-fallback")
        let reset = try await EffectsPlaybackFixture.load(id: "reset-fallback")
        let harness = EffectsPlaybackHarness(items: [first.item, reset.item])
        defer { harness.dispose() }
        harness.service.playQueue([first.audioTrack], seekTo: 3)
        let firstTask = try await preparationTask(in: harness, for: first.item)
        harness.service.rebuildCurrentItemAfterMediaReset(allowResume: false)
        let resetTask = try await preparationTask(in: harness, for: reset.item)
        harness.service.replaceCurrentItemWithNativeStream(first.url,
                                                           generation: harness.service.playbackGeneration)
        let native = try XCTUnwrap(harness.player.currentItem)
        let nativeTask = try await preparationTask(in: harness, for: native)
        // The native item is real; a muted, paused SDK player loads it without emitting sound.
        let host = AVPlayer(playerItem: native)
        host.isMuted = true
        defer { host.replaceCurrentItem(with: nil) }
        for _ in 0..<100 where native.status == .unknown {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(native.status, .readyToPlay)
        let tracks = try await native.asset.loadTracks(withMediaType: .audio)
        try harness.loader.resolve(native, with: .track(try XCTUnwrap(tracks.first)))
        await nativeTask.value
        XCTAssertEqual(harness.player.seekTargets, [3])
        try harness.player.completeNextSeek()
        await drainMainQueue()
        XCTAssertEqual(harness.player.seekTargets, [3], "不能再消费回退时误加的零秒定位")
        XCTAssertEqual(harness.service.position, 3)
        XCTAssertEqual(harness.player.rate, 0)
        try harness.loader.resolve(first.item, with: .track(first.assetTrack))
        try harness.loader.resolve(reset.item, with: .track(reset.assetTrack))
        await firstTask.value
        await resetTask.value
        withExtendedLifetime(host) {}
    }

    private func makePersistence() throws -> (PlaybackPersistenceCoordinator, PlaybackPersistenceStore) {
        let container = try ModelContainer(
            for: PlaybackCheckpoint.self, WorkPlaybackHistory.self, ListeningSession.self, PrivacyTombstone.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let store = PlaybackPersistenceStore(container: container)
        return (PlaybackPersistenceCoordinator(store: store), store)
    }

    private func drainMainQueue() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async { continuation.resume() }
        }
    }
}

/// 为生产 ResourceLoader 提供真实 WAV 字节，测试不访问任何媒体服务器。
private final class EffectsFixtureHTTPProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        do {
            guard let url = request.url,
                  let fixture = Bundle(for: EffectsFixtureHTTPProtocol.self).url(forResource: "test_stereo", withExtension: "wav"),
                  let contentType = UTType.wav.preferredMIMEType,
                  let header = request.value(forHTTPHeaderField: "Range"), header.hasPrefix("bytes=") else {
                throw URLError(.badServerResponse)
            }
            let data = try Data(contentsOf: fixture)
            let bounds = header.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
            guard bounds.count == 2, let lower = Int(bounds[0]), let requestedUpper = Int(bounds[1]) else {
                throw URLError(.badServerResponse)
            }
            let upper = min(requestedUpper, data.count - 1)
            guard lower >= 0, lower <= upper else { throw URLError(.badServerResponse) }
            let bytes = data.subdata(in: lower..<(upper + 1))
            let response = HTTPURLResponse(url: url, statusCode: 206, httpVersion: nil,
                                           headerFields: ["Content-Type": contentType,
                                                          "Content-Length": String(bytes.count),
                                                          "Content-Range": "bytes \(lower)-\(upper)/\(data.count)"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: bytes)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

@MainActor
private struct EffectsPlaybackFixture {
    let url: URL
    let item: EffectsReadyPlayerItem
    let assetTrack: AVAssetTrack
    let audioTrack: AudioTrack

    static func load(id: String) async throws -> Self {
        let url = try XCTUnwrap(Bundle(for: AudioEffectsPlaybackIntegrationTests.self)
            .url(forResource: "test_stereo", withExtension: "wav"))
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        let assetTrack = try XCTUnwrap(tracks.first)
        return Self(url: url, item: EffectsReadyPlayerItem(asset: asset), assetTrack: assetTrack,
                    audioTrack: AudioTrack(id: id, title: id, streamUrl: url.absoluteString,
                                           duration: 180, sourcePath: url.path, mediaRoute: .asmrOne))
    }
}

@MainActor
private final class EffectsPlaybackHarness {
    let player: EffectsCommandQueuePlayer
    let graph: AudioEffectGraph
    let loader: EffectsManualTrackLoader
    let service: AudioPlayerService

    init(items: [AVPlayerItem]) {
        var remaining = items
        let player = EffectsCommandQueuePlayer()
        let graph = AudioEffectGraph(settingsStore: AudioEffectsSettingsStore())
        let loader = EffectsManualTrackLoader()
        self.player = player
        self.graph = graph
        self.loader = loader
        service = AudioPlayerService(player: player, systemIntegrationEnabled: false,
                                     audioEffects: graph, itemFactory: { _ in
            guard !remaining.isEmpty else {
                XCTFail("测试未预期的播放项重建")
                return nil
            }
            return remaining.removeFirst()
        }, effectTrackLoader: { item in try await loader.load(item) })
    }

    func dispose() {
        service.stopPlayback()
        loader.cancelOutstandingRequests()
    }
}

/// Deliberately ignores task cancellation until the test delivers the result.
@MainActor
private final class EffectsManualTrackLoader {
    private var pending: [ObjectIdentifier: CheckedContinuation<AudioEffectTrackLoadResult, Error>] = [:]
    private var waiting: [ObjectIdentifier: XCTestExpectation] = [:]

    func load(_ item: AVPlayerItem) async throws -> AudioEffectTrackLoadResult {
        try await withCheckedThrowingContinuation { continuation in
            let id = ObjectIdentifier(item)
            guard pending[id] == nil else {
                XCTFail("同一个 item 不能重复开始准备")
                continuation.resume(throwing: EffectsFixtureLoadError.duplicateRequest)
                return
            }
            pending[id] = continuation
            waiting.removeValue(forKey: id)?.fulfill()
        }
    }

    func expectRequest(for item: AVPlayerItem) -> XCTestExpectation {
        let expectation = XCTestExpectation(description: "effect track request entered")
        let id = ObjectIdentifier(item)
        if pending[id] != nil {
            expectation.fulfill()
        } else {
            waiting[id] = expectation
        }
        return expectation
    }

    func resolve(_ item: AVPlayerItem, with result: AudioEffectTrackLoadResult) throws {
        let continuation = try XCTUnwrap(pending.removeValue(forKey: ObjectIdentifier(item)))
        continuation.resume(returning: result)
    }

    func reject(_ item: AVPlayerItem, with error: Error) throws {
        let continuation = try XCTUnwrap(pending.removeValue(forKey: ObjectIdentifier(item)))
        continuation.resume(throwing: error)
    }

    func cancelOutstandingRequests() {
        let continuations = Array(pending.values)
        pending.removeAll()
        for continuation in continuations { continuation.resume(throwing: CancellationError()) }
    }
}

/// Synthetic readiness and duration prevent decoder timing from hiding preparation races.
private final class EffectsReadyPlayerItem: AVPlayerItem {
    var sourceFailure: Error?
    override var error: Error? { sourceFailure }
    override var status: AVPlayerItem.Status { .readyToPlay }
    override var duration: CMTime { CMTime(seconds: 180, preferredTimescale: 600) }
}

/// Records SDK commands and lets tests deliver seek completions in order; never opens audio output.
private final class EffectsCommandQueuePlayer: AVQueuePlayer {
    private var simulatedTimeControl: AVPlayer.TimeControlStatus = .paused
    private var heldItem: AVPlayerItem?
    private var requestedRate: Float = 0
    private var playheadSeconds: Double = 0
    private var pendingSeeks: [@Sendable (Bool) -> Void] = []
    private(set) var playCalls = 0
    private(set) var seekTargets: [Double] = []

    override var currentItem: AVPlayerItem? { heldItem }
    override var timeControlStatus: AVPlayer.TimeControlStatus { simulatedTimeControl }
    override var rate: Float {
        get { requestedRate }
        set { requestedRate = newValue }
    }
    override func insert(_ item: AVPlayerItem, after afterItem: AVPlayerItem?) { heldItem = item }
    override func removeAllItems() { heldItem = nil }
    override func play() { playCalls += 1 }
    override func pause() { requestedRate = 0 }
    override func currentTime() -> CMTime { CMTime(seconds: playheadSeconds, preferredTimescale: 600) }

    override func seek(to time: CMTime, toleranceBefore: CMTime, toleranceAfter: CMTime) {
        seekTargets.append(time.seconds)
        playheadSeconds = time.seconds
    }

    override func seek(to time: CMTime, toleranceBefore: CMTime, toleranceAfter: CMTime,
                       completionHandler: @escaping @Sendable (Bool) -> Void) {
        seekTargets.append(time.seconds)
        playheadSeconds = time.seconds
        pendingSeeks.append(completionHandler)
    }

    func completeNextSeek() throws {
        XCTAssertFalse(pendingSeeks.isEmpty, "必须存在待完成的真实服务 seek 命令")
        guard !pendingSeeks.isEmpty else { throw EffectsFixtureLoadError.missingSeek }
        pendingSeeks.removeFirst()(true)
    }

    func reportTimeControl(_ status: AVPlayer.TimeControlStatus) {
        willChangeValue(forKey: "timeControlStatus")
        simulatedTimeControl = status
        didChangeValue(forKey: "timeControlStatus")
    }
}

private enum EffectsFixtureLoadError: Error, LocalizedError {
    case denied
    case missingSeek
    case duplicateRequest

    var errorDescription: String? {
        switch self {
        case .denied: return "测试音源读取失败"
        case .missingSeek: return "测试缺少待完成的定位命令"
        case .duplicateRequest: return "测试收到重复的音轨准备请求"
        }
    }
}
