import AVFoundation
import XCTest
@testable import Neiro

@MainActor
final class ExternalPlaybackResolutionTests: XCTestCase {
    func testOnlyTheInstalledTrackResolvesAndListLoopKeepsTheCompleteQueue() async throws {
        let first = try pendingTrack(key: "first")
        let second = try pendingTrack(key: "second")
        let harness = ExternalResolutionHarness()
        defer { harness.dispose() }
        harness.service.playQueue([first, second])
        await fulfillment(of: [harness.resolver.expectRequest(0)], timeout: 3)
        XCTAssertEqual(harness.resolver.requests.map(\.rawTrackKey), ["first"])
        XCTAssertTrue(harness.items.tracks.isEmpty)
        XCTAssertEqual(harness.service.queue.count, 2)
        let firstMedia = try media(key: "first")
        try await harness.finish(0, with: .success(firstMedia))
        XCTAssertNil(harness.service.queue[0].pendingSourceTrackRef)
        XCTAssertEqual(harness.service.queue[0].sourceTrackRef, first.sourceTrackRef)
        XCTAssertNotNil(harness.service.queue[1].pendingSourceTrackRef)
        XCTAssertEqual(harness.items.tracks.last?.mediaRoute.headers, firstMedia.headers)
        XCTAssertEqual(harness.items.tracks.last?.mediaRoute.userAgent, firstMedia.userAgent)
        XCTAssertNil(AudioCacheKey(track: try XCTUnwrap(harness.service.currentTrack)))

        harness.service.setLoopMode(.list)
        harness.service.handleTrackEnd()
        await fulfillment(of: [harness.resolver.expectRequest(1)], timeout: 3)
        XCTAssertEqual(harness.resolver.requests.map(\.rawTrackKey), ["first", "second"])
        try await harness.finish(1, with: .success(try media(key: "second")))
        harness.service.handleTrackEnd()
        XCTAssertFalse(harness.service.wantsToPlay, "列表模式播完队列最后一首后停止")
        harness.service.play(at: 0)
        await harness.finishItemPreparation()
        XCTAssertEqual(harness.service.currentTrack?.id, first.id)
        XCTAssertEqual(harness.service.queue.count, 2)
        XCTAssertEqual(harness.resolver.requests.count, 2, "无签名且未过期的队列项不重复解析")
        XCTAssertEqual(harness.items.tracks.map(\.id), [first.id, second.id, first.id])
    }

    func testSignedListLoopRefreshesTheURLAndRetainsEachSourceReference() async throws {
        let first = try pendingTrack(key: "first", requiresPerPlaybackResolution: true)
        let second = try pendingTrack(key: "second", requiresPerPlaybackResolution: true)
        let harness = ExternalResolutionHarness()
        defer { harness.dispose() }
        harness.service.playQueue([first, second])
        await fulfillment(of: [harness.resolver.expectRequest(0)], timeout: 3)
        try await harness.finish(0, with: .success(try media(key: "first-v1")))
        harness.service.setLoopMode(.random)
        harness.service.handleTrackEnd()
        await fulfillment(of: [harness.resolver.expectRequest(1)], timeout: 3)
        try await harness.finish(1, with: .success(try media(key: "second-v1")))
        harness.service.handleTrackEnd()
        await fulfillment(of: [harness.resolver.expectRequest(2)], timeout: 3)
        let freshMedia = try media(key: "first-v2")
        try await harness.finish(2, with: .success(freshMedia))
        XCTAssertEqual(harness.resolver.requests.map(\.rawTrackKey), ["first", "second", "first"])
        XCTAssertEqual(harness.service.queue.map(\.sourceTrackRef), [first.sourceTrackRef, second.sourceTrackRef])
        XCTAssertEqual(harness.service.currentTrack?.streamUrl, freshMedia.url.absoluteString)
        XCTAssertEqual(harness.items.tracks.map(\.id), [first.id, second.id, first.id])
        XCTAssertTrue(harness.items.tracks.allSatisfy { $0.pendingSourceTrackRef == nil })
    }

    func testSignedReselectionAndSingleLoopUseFreshMedia() async throws {
        let track = try pendingTrack(key: "single", requiresPerPlaybackResolution: true)
        let harness = ExternalResolutionHarness()
        defer { harness.dispose() }
        harness.service.playQueue([track])
        await fulfillment(of: [harness.resolver.expectRequest(0)], timeout: 3)
        try await harness.finish(0, with: .success(try media(key: "single-v1")))
        harness.service.play(at: 0)
        await fulfillment(of: [harness.resolver.expectRequest(1)], timeout: 3)
        try await harness.finish(1, with: .success(try media(key: "single-v2")))
        harness.service.setLoopMode(.single)
        harness.service.handleTrackEnd()
        await fulfillment(of: [harness.resolver.expectRequest(2)], timeout: 3)
        let freshMedia = try media(key: "single-v3")
        try await harness.finish(2, with: .success(freshMedia))
        XCTAssertEqual(harness.resolver.requests, Array(repeating: try XCTUnwrap(track.sourceTrackRef), count: 3))
        XCTAssertEqual(harness.service.currentTrack?.streamUrl, freshMedia.url.absoluteString)
        XCTAssertEqual(harness.items.tracks.count, 3)
    }

    func testStoppingAResolvedSignedTrackRefreshesMediaWhenPlaybackRestarts() async throws {
        let track = try pendingTrack(key: "restart", requiresPerPlaybackResolution: true)
        let harness = ExternalResolutionHarness()
        defer { harness.dispose() }
        harness.service.playQueue([track])
        await fulfillment(of: [harness.resolver.expectRequest(0)], timeout: 3)
        try await harness.finish(0, with: .success(try media(key: "before-stop")))
        harness.service.stop()
        harness.service.play()
        await fulfillment(of: [harness.resolver.expectRequest(1)], timeout: 3)
        let freshMedia = try media(key: "after-stop")
        try await harness.finish(1, with: .success(freshMedia))
        XCTAssertEqual(harness.service.queue.count, 1)
        XCTAssertEqual(harness.service.currentTrack?.sourceTrackRef, track.sourceTrackRef)
        XCTAssertEqual(harness.service.currentTrack?.streamUrl, freshMedia.url.absoluteString)
        XCTAssertEqual(harness.player.seekTargets.last, 0)
    }

    func testResolvedSignedTrackRetriesPlaybackFailureAtTheRequestedPosition() async throws {
        let harness = ExternalResolutionHarness()
        defer { harness.dispose() }
        harness.service.playQueue([try pendingTrack(key: "failed-item", requiresPerPlaybackResolution: true)])
        await fulfillment(of: [harness.resolver.expectRequest(0)], timeout: 3)
        try await harness.finish(0, with: .success(try media(key: "before-failure")))
        harness.service.seek(to: 48)
        harness.service.playerItemFailed(try XCTUnwrap(harness.player.currentItem),
                                         generation: harness.service.playbackGeneration,
                                         error: ExternalResolutionTestError.denied)
        XCTAssertNotNil(harness.service.error)
        harness.service.play()
        await fulfillment(of: [harness.resolver.expectRequest(1)], timeout: 3)
        let freshMedia = try media(key: "after-failure")
        try await harness.finish(1, with: .success(freshMedia))
        XCTAssertNil(harness.service.error)
        XCTAssertEqual(harness.service.currentTrack?.streamUrl, freshMedia.url.absoluteString)
        XCTAssertEqual(harness.player.seekTargets.last, 48)
        XCTAssertEqual(harness.items.tracks.count, 2)
    }

    func testResolvedSignedTrackRefreshesAfterMediaResetWithoutLosingPauseOrSeek() async throws {
        let track = try pendingTrack(key: "resolved-reset", requiresPerPlaybackResolution: true)
        let harness = ExternalResolutionHarness()
        defer { harness.dispose() }
        harness.service.playQueue([track])
        await fulfillment(of: [harness.resolver.expectRequest(0)], timeout: 3)
        try await harness.finish(0, with: .success(try media(key: "before-reset")))
        harness.service.pause()
        harness.service.seek(to: 36)
        let playCalls = harness.player.playCalls
        harness.service.rebuildCurrentItemAfterMediaReset(allowResume: false)
        await fulfillment(of: [harness.resolver.expectRequest(1)], timeout: 3)
        harness.service.seek(to: 64)
        let freshMedia = try media(key: "after-reset")
        try await harness.finish(1, with: .success(freshMedia))
        XCTAssertFalse(harness.service.wantsToPlay)
        XCTAssertEqual(harness.player.playCalls, playCalls)
        XCTAssertEqual(harness.player.seekTargets.last, 64)
        XCTAssertEqual(harness.service.currentTrack?.sourceTrackRef, track.sourceTrackRef)
        XCTAssertEqual(harness.service.currentTrack?.streamUrl, freshMedia.url.absoluteString)
    }

    func testUnsignedMediaIsReusedUntilItsExpiryThenResolvedAgain() async throws {
        var now = Date(timeIntervalSince1970: 2_000_000_000)
        let harness = ExternalResolutionHarness(now: { now })
        defer { harness.dispose() }
        harness.service.playQueue([try pendingTrack(key: "expires")])
        await fulfillment(of: [harness.resolver.expectRequest(0)], timeout: 3)
        try await harness.finish(0, with: .success(try media(key: "before-expiry",
                                                          expiresAt: now.addingTimeInterval(60))))
        harness.service.play(at: 0)
        await harness.finishItemPreparation()
        XCTAssertNil(harness.service.externalMediaResolutionTask)
        XCTAssertEqual(harness.resolver.requests.count, 1)
        now = now.addingTimeInterval(61)
        harness.service.play(at: 0)
        await fulfillment(of: [harness.resolver.expectRequest(1)], timeout: 3)
        let freshMedia = try media(key: "after-expiry", expiresAt: now.addingTimeInterval(60))
        try await harness.finish(1, with: .success(freshMedia))
        XCTAssertEqual(harness.service.currentTrack?.streamUrl, freshMedia.url.absoluteString)
        XCTAssertEqual(harness.items.tracks.count, 3)
    }

    func testSignedPauseReusesAnUnexpiredItemAndExpiredResumePreservesLatestIntent() async throws {
        var now = Date(timeIntervalSince1970: 2_000_000_000)
        let harness = ExternalResolutionHarness(now: { now })
        defer { harness.dispose() }
        harness.service.playQueue([try pendingTrack(key: "paused-expiry", requiresPerPlaybackResolution: true)])
        await fulfillment(of: [harness.resolver.expectRequest(0)], timeout: 3)
        try await harness.finish(0, with: .success(try media(key: "paused-v1",
                                                          expiresAt: now.addingTimeInterval(60))))
        harness.service.pause()
        harness.service.seek(to: 25)
        harness.service.play()
        XCTAssertNil(harness.service.externalMediaResolutionTask)
        XCTAssertEqual(harness.resolver.requests.count, 1, "未过期的暂停恢复不重新解析签名")
        harness.service.pause()
        harness.service.seek(to: 55)
        now = now.addingTimeInterval(61)
        let playCalls = harness.player.playCalls
        harness.service.play()
        await fulfillment(of: [harness.resolver.expectRequest(1)], timeout: 3)
        harness.service.pause()
        harness.service.seek(to: 70)
        try await harness.finish(1, with: .success(try media(key: "paused-v2",
                                                          expiresAt: now.addingTimeInterval(60))))
        XCTAssertFalse(harness.service.wantsToPlay)
        XCTAssertEqual(harness.player.playCalls, playCalls)
        XCTAssertEqual(harness.player.seekTargets.last, 70)
        harness.service.play()
        await fulfillment(of: [harness.player.expectPlay(after: playCalls)], timeout: 3)
        XCTAssertEqual(harness.resolver.requests.count, 2)
    }

    func testAnAlreadyExpiredResolutionFailsExplicitlyAndCanRetry() async throws {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let harness = ExternalResolutionHarness(now: { now })
        defer { harness.dispose() }
        let track = try pendingTrack(key: "expired-result")
        harness.service.playQueue([track])
        await fulfillment(of: [harness.resolver.expectRequest(0)], timeout: 3)
        try await harness.finish(0, with: .success(try media(key: "stale",
                                                          expiresAt: now.addingTimeInterval(-1))))
        let expectedExpired = NetworkErrorText.message(for: ExternalSourceError.signedURLExpired,
                                                       fallback: "音频或视频播放失败，请重试")
        XCTAssertTrue(harness.service.error?.contains(expectedExpired) == true)
        XCTAssertTrue(harness.items.tracks.isEmpty)
        XCTAssertEqual(harness.service.currentTrack?.sourceTrackRef, track.sourceTrackRef)
        harness.service.play()
        await fulfillment(of: [harness.resolver.expectRequest(1)], timeout: 3)
        try await harness.finish(1, with: .success(try media(key: "fresh",
                                                          expiresAt: now.addingTimeInterval(60))))
        XCTAssertNil(harness.service.error)
        XCTAssertEqual(harness.items.tracks.count, 1)
    }

    func testPauseAndLatestSeekDuringResolutionSurviveInstallation() async throws {
        let harness = ExternalResolutionHarness()
        defer { harness.dispose() }
        harness.service.playQueue([try pendingTrack(key: "paused")])
        await fulfillment(of: [harness.resolver.expectRequest(0)], timeout: 3)
        harness.service.seek(to: 25)
        harness.service.pause()
        harness.service.seek(to: 55)
        try await harness.finish(0, with: .success(try media(key: "paused")))
        XCTAssertEqual(harness.player.seekTargets, [55])
        XCTAssertFalse(harness.service.wantsToPlay)
        XCTAssertEqual(harness.player.playCalls, 0)
        harness.service.play()
        await fulfillment(of: [harness.player.expectPlay()], timeout: 3)
        XCTAssertTrue(harness.service.wantsToPlay)
        XCTAssertEqual(harness.resolver.requests.count, 1)
    }

    func testSwitchingSourcesWithTheSameWorkIDRejectsTheOldResolution() async throws {
        let first = try pendingTrack(key: "same", instance: "first-source")
        let second = try pendingTrack(key: "same", instance: "second-source")
        let harness = ExternalResolutionHarness()
        defer { harness.dispose() }
        harness.service.playQueue([first])
        await fulfillment(of: [harness.resolver.expectRequest(0)], timeout: 3)
        let oldTask = try XCTUnwrap(harness.service.externalMediaResolutionTask)
        harness.service.playQueue([second])
        await fulfillment(of: [harness.resolver.expectRequest(1)], timeout: 3)
        try await harness.finish(1, with: .success(try media(key: "second")))
        try harness.resolver.complete(0, with: .success(try media(key: "old")))
        await oldTask.value
        XCTAssertEqual(first.workId, second.workId)
        XCTAssertEqual(harness.service.currentTrack?.sourceMount?.instanceID, "second-source")
        XCTAssertEqual(harness.items.tracks.map(\.id), [second.id])
        XCTAssertEqual(harness.service.queue.map(\.id), [second.id])
        XCTAssertNil(harness.service.error)
    }

    func testStopRejectsLateResolutionAndRetainedQueueCanRetry() async throws {
        for clearQueue in [false, true] {
            let harness = ExternalResolutionHarness()
            defer { harness.dispose() }
            harness.service.playQueue([try pendingTrack(key: "stopped")])
            await fulfillment(of: [harness.resolver.expectRequest(0)], timeout: 3)
            let oldTask = try XCTUnwrap(harness.service.externalMediaResolutionTask)
            if clearQueue { harness.service.stopPlayback() }
            else { harness.service.stop() }
            try harness.resolver.complete(0, with: .success(try media(key: "late")))
            await oldTask.value
            XCTAssertTrue(harness.items.tracks.isEmpty)
            XCTAssertNil(harness.player.currentItem)
            XCTAssertFalse(harness.service.wantsToPlay)
            if clearQueue {
                XCTAssertNil(harness.service.currentTrack)
                XCTAssertTrue(harness.service.queue.isEmpty)
            } else {
                XCTAssertNotNil(harness.service.currentTrack?.pendingSourceTrackRef)
                harness.service.play()
                await fulfillment(of: [harness.resolver.expectRequest(1)], timeout: 3)
                try await harness.finish(1, with: .success(try media(key: "replayed")))
                XCTAssertNil(harness.service.currentTrack?.pendingSourceTrackRef)
                XCTAssertEqual(harness.items.tracks.count, 1)
            }
        }
    }

    func testResolutionFailureRemainsExplicitAndRetryKeepsRequestedPosition() async throws {
        let harness = ExternalResolutionHarness()
        defer { harness.dispose() }
        harness.service.playQueue([try pendingTrack(key: "retry")], seekTo: 42)
        await fulfillment(of: [harness.resolver.expectRequest(0)], timeout: 3)
        try await harness.finish(0, with: .failure(ExternalResolutionTestError.denied))
        let expectedDenied = NetworkErrorText.message(for: ExternalResolutionTestError.denied,
                                                      fallback: "音频或视频播放失败，请重试")
        XCTAssertEqual(harness.service.error, "解析外部音源失败：\(expectedDenied)")
        XCTAssertFalse(harness.service.wantsToPlay)
        XCTAssertNil(harness.player.currentItem)
        XCTAssertNotNil(harness.service.currentTrack?.pendingSourceTrackRef)
        harness.service.play()
        await fulfillment(of: [harness.resolver.expectRequest(1)], timeout: 3)
        try await harness.finish(1, with: .success(try media(key: "retry")))
        XCTAssertNil(harness.service.error)
        XCTAssertEqual(harness.player.seekTargets, [42])
        XCTAssertEqual(harness.items.tracks.count, 1)
        XCTAssertEqual(harness.resolver.requests.count, 2)
    }

    func testMediaResetCancelsOldResolutionAndKeepsResumePermissionAndSeek() async throws {
        let harness = ExternalResolutionHarness()
        defer { harness.dispose() }
        harness.service.playQueue([try pendingTrack(key: "reset")], seekTo: 30)
        await fulfillment(of: [harness.resolver.expectRequest(0)], timeout: 3)
        let oldTask = try XCTUnwrap(harness.service.externalMediaResolutionTask)
        harness.service.rebuildCurrentItemAfterMediaReset(allowResume: false)
        await fulfillment(of: [harness.resolver.expectRequest(1)], timeout: 3)
        harness.service.seek(to: 62)
        try harness.resolver.complete(0, with: .success(try media(key: "old-reset")))
        await oldTask.value
        XCTAssertTrue(harness.items.tracks.isEmpty)
        try await harness.finish(1, with: .success(try media(key: "reset")))
        XCTAssertTrue(harness.service.wantsToPlay)
        XCTAssertEqual(harness.player.playCalls, 0)
        XCTAssertEqual(harness.player.seekTargets, [62])
        harness.service.play()
        await fulfillment(of: [harness.player.expectPlay()], timeout: 3)
        XCTAssertEqual(harness.resolver.requests.count, 2)
    }

    func testExplicitPlayDuringResetResolutionUsesTheLatestPermission() async throws {
        let harness = ExternalResolutionHarness()
        defer { harness.dispose() }
        harness.service.playQueue([try pendingTrack(key: "manual-reset")])
        await fulfillment(of: [harness.resolver.expectRequest(0)], timeout: 3)
        harness.service.rebuildCurrentItemAfterMediaReset(allowResume: false)
        await fulfillment(of: [harness.resolver.expectRequest(1)], timeout: 3)
        harness.service.play()
        try await harness.finish(1, with: .success(try media(key: "manual-reset")))
        await fulfillment(of: [harness.player.expectPlay()], timeout: 3)
        XCTAssertTrue(harness.service.wantsToPlay)
        XCTAssertEqual(harness.items.tracks.count, 1)
    }

    func testInterruptionDuringResolutionPreventsPlaybackUntilResume() async throws {
        let harness = ExternalResolutionHarness()
        defer { harness.dispose() }
        harness.service.playQueue([try pendingTrack(key: "interrupted")])
        await fulfillment(of: [harness.resolver.expectRequest(0)], timeout: 3)
        harness.service.suspendForInterruption()
        try await harness.finish(0, with: .success(try media(key: "interrupted")))
        XCTAssertEqual(harness.player.playCalls, 0)
        XCTAssertTrue(harness.service.wantsToPlay)
        XCTAssertTrue(harness.service.resumeFromInterruption())
        await fulfillment(of: [harness.player.expectPlay()], timeout: 3)
        XCTAssertEqual(harness.resolver.requests.count, 1)
    }

    func testMissingResolverFailsWithoutConstructingAnItemOrOfficialCacheIdentity() throws {
        let player = ExternalResolutionQueuePlayer()
        let items = ExternalResolutionItemRecorder()
        let service = AudioPlayerService(player: player, systemIntegrationEnabled: false,
                                          itemFactory: { items.makeItem(for: $0) })
        defer { service.stopPlayback() }
        let track = try pendingTrack(key: "unconfigured")
        service.playQueue([track])
        XCTAssertEqual(service.error,
                       NetworkErrorText.message(for: ExternalSourceError.providerUnavailable,
                                                fallback: "音频或视频播放失败，请重试"))
        XCTAssertFalse(service.wantsToPlay)
        XCTAssertNil(service.externalMediaResolutionTask)
        XCTAssertNil(player.currentItem)
        XCTAssertTrue(items.tracks.isEmpty)
        XCTAssertNil(AudioCacheKey(track: track))
    }

    func testPlaybackDurationPolicyProtectsOpusAndInflatedRemoteVBRDurations() {
        let opusRoute = ExternalMediaRoute(
            headers: [:],
            userAgent: "Neiro/Fixture",
            supportsByteRangeCache: false,
            supportsAudioEffects: true,
            requiresPerPlaybackResolution: false
        )
        let opusTrack = AudioTrack(
            id: "rj01496665-aj41",
            title: "特典②23分間.opus",
            streamUrl: "https://media.example.test/RJ01496665/a_j41.opus",
            duration: 1393,
            mediaRoute: .external(opusRoute)
        )
        XCTAssertEqual(
            PlaybackDurationPolicy.resolvedDuration(
                for: opusTrack,
                authoritativeDuration: opusTrack.duration,
                observedItemDuration: 5410.9
            ),
            1393,
            accuracy: 0.001
        )

        let mp3Track = AudioTrack(
            id: "remote-vbr-mp3",
            title: "01.mp3",
            streamUrl: "https://media.example.test/01.mp3",
            duration: 600,
            mediaRoute: .external(opusRoute)
        )
        XCTAssertEqual(
            PlaybackDurationPolicy.resolvedDuration(
                for: mp3Track,
                authoritativeDuration: mp3Track.duration,
                observedItemDuration: 2400
            ),
            600,
            accuracy: 0.001
        )
        XCTAssertEqual(
            PlaybackDurationPolicy.resolvedDuration(
                for: mp3Track,
                authoritativeDuration: mp3Track.duration,
                observedItemDuration: 604.2
            ),
            604.2,
            accuracy: 0.001
        )

        let missingDurationTrack = AudioTrack(
            id: "missing-dur",
            title: "01.mp3",
            streamUrl: "https://media.example.test/01.mp3",
            duration: nil,
            mediaRoute: .asmrOne
        )
        XCTAssertEqual(
            PlaybackDurationPolicy.resolvedDuration(
                for: missingDurationTrack,
                authoritativeDuration: nil,
                observedItemDuration: 240
            ),
            240,
            accuracy: 0.001
        )
    }

    func testAudioPlayerServiceKeepsAuthoritativeOpusDurationAndRefinesMissingOggDuration() async throws {
        let player = ExternalResolutionQueuePlayer()
        let service = AudioPlayerService(
            player: player,
            systemIntegrationEnabled: false,
            itemFactory: { _ in InflatedOpusReadyItem(asset: AVMutableComposition()) },
            effectTrackLoader: { _ in .unsupported("测试边界") }
        )
        defer { service.stopPlayback() }

        let opusRoute = ExternalMediaRoute(
            headers: [:],
            userAgent: "Neiro/Fixture",
            supportsByteRangeCache: false,
            supportsAudioEffects: true,
            requiresPerPlaybackResolution: false
        )
        let trackWithMeta = AudioTrack(
            id: "opus-with-meta",
            title: "a_j41.opus",
            streamUrl: "https://media.example.test/a_j41.opus",
            duration: 1393,
            mediaRoute: .external(opusRoute)
        )
        service.playQueue([trackWithMeta])
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(service.duration, 1393, accuracy: 0.001)

        service.streamingDurationProber = { _, ext, _, _ in
            ext == "opus" ? 1393.459 : nil
        }
        let durationlessOpus = AudioTrack(
            id: "opus-without-meta",
            title: "no_meta.opus",
            streamUrl: "https://media.example.test/no_meta.opus",
            duration: nil,
            mediaRoute: .external(opusRoute)
        )
        service.playQueue([durationlessOpus])
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while abs(service.duration - 1393.459) > 0.01, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(service.duration, 1393.459, accuracy: 0.001)
    }

    private func pendingTrack(key: String, instance: String = "source",
                              requiresPerPlaybackResolution: Bool = false) throws -> AudioTrack {
        var capabilities = SourceCapabilities.readOnlyExternal
        capabilities.requiresPerPlaybackMediaResolution = requiresPerPlaybackResolution
        let descriptor = ExternalSourceDescriptor(providerID: "resolution-fixture", instanceID: instance,
                                                   displayName: "Resolution test", badgeName: "Test",
                                                   baseURL: try XCTUnwrap(URL(string: "https://source.example.test")),
                                                   capabilities: capabilities)
        let mount = SourceMountIdentity(providerID: descriptor.providerID, instanceID: instance,
                                       rawWorkKey: "root", catalogRJ: nil,
                                       sourcePageURL: descriptor.baseURL, coverURL: nil)
        let work = try Work(id: 1_000_000_000, title: "Pending work", sourceMount: mount)
        let node = try TrackNode(type: .audio, title: key, hash: key, duration: 180,
                                sourceTrackMount: SourceTrackMount(rawTrackKey: key))
        let reference = SourceTrackRef(work: SourceWorkRef(descriptor: descriptor, rawWorkKey: "root"),
                                       rawTrackKey: key)
        return try XCTUnwrap(AudioTrack.external(from: node, work: work, mount: mount,
                                                 capabilities: descriptor.capabilities, workTitle: work.title,
                                                 sourceTrackRef: reference))
    }

    private func media(key: String, expiresAt: Date? = nil) throws -> ResolvedExternalMedia {
        ResolvedExternalMedia(url: try XCTUnwrap(URL(string: "https://media.example.test/\(key).mp3")),
                              headers: ["Referer": "https://source.example.test/", "X-Source-Token": "fixture"],
                              userAgent: "Neiro/ResolutionFixture", kind: .progressiveAudio,
                              supportsByteRangeCache: false, supportsAudioEffects: false, expiresAt: expiresAt)
    }
}

@MainActor
private final class ExternalResolutionHarness {
    let player: ExternalResolutionQueuePlayer
    let items: ExternalResolutionItemRecorder
    let resolver: ExternalResolutionManualResolver
    let service: AudioPlayerService

    init(now: @escaping () -> Date = Date.init) {
        let player = ExternalResolutionQueuePlayer()
        let items = ExternalResolutionItemRecorder()
        let resolver = ExternalResolutionManualResolver()
        self.player = player
        self.items = items
        self.resolver = resolver
        service = AudioPlayerService(player: player, systemIntegrationEnabled: false,
                                      itemFactory: { items.makeItem(for: $0) },
                                      externalMediaResolver: { try await resolver.resolve($0) },
                                      externalMediaNow: now,
                                      effectTrackLoader: { _ in .unsupported("只记录播放器命令") })
    }

    func finish(_ index: Int, with result: Result<ResolvedExternalMedia, Error>) async throws {
        let task = try XCTUnwrap(service.externalMediaResolutionTask)
        try resolver.complete(index, with: result)
        await task.value
        await finishItemPreparation()
    }

    func finishItemPreparation() async {
        if let task = service.itemPreparationTask { await task.value }
    }

    func dispose() {
        service.stopPlayback()
        resolver.cancelOutstandingRequests()
    }
}

/// 故意让取消后的请求仍可返回，验证生产代次守卫会拒绝迟到结果。
@MainActor
private final class ExternalResolutionManualResolver {
    private(set) var requests: [SourceTrackRef] = []
    private var pending: [Int: CheckedContinuation<ResolvedExternalMedia, Error>] = [:]
    private var waiting: [Int: XCTestExpectation] = [:]

    func resolve(_ reference: SourceTrackRef) async throws -> ResolvedExternalMedia {
        let index = requests.count
        requests.append(reference)
        return try await withCheckedThrowingContinuation { continuation in
            pending[index] = continuation
            waiting.removeValue(forKey: index)?.fulfill()
        }
    }

    func expectRequest(_ index: Int) -> XCTestExpectation {
        let expectation = XCTestExpectation(description: "external resolution request \(index)")
        if pending[index] != nil { expectation.fulfill() }
        else { waiting[index] = expectation }
        return expectation
    }

    func complete(_ index: Int, with result: Result<ResolvedExternalMedia, Error>) throws {
        guard let continuation = pending.removeValue(forKey: index) else {
            throw ExternalResolutionTestError.missingRequest
        }
        continuation.resume(with: result)
    }

    func cancelOutstandingRequests() {
        let remaining = Array(pending.values)
        pending.removeAll()
        remaining.forEach { $0.resume(throwing: CancellationError()) }
    }
}

@MainActor
private final class ExternalResolutionItemRecorder {
    private(set) var tracks: [AudioTrack] = []
    func makeItem(for track: AudioTrack) -> AVPlayerItem {
        XCTAssertNil(track.pendingSourceTrackRef, "未解析的引用不能进入 AVPlayerItem 构造")
        XCTAssertNotNil(track.streamUrl)
        tracks.append(track)
        return ExternalResolutionReadyItem(asset: AVMutableComposition())
    }
}

private final class ExternalResolutionReadyItem: AVPlayerItem {
    override var status: AVPlayerItem.Status { .readyToPlay }
    override var duration: CMTime { CMTime(seconds: 180, preferredTimescale: 600) }
}

private final class InflatedOpusReadyItem: AVPlayerItem {
    override var status: AVPlayerItem.Status { .readyToPlay }
    override var duration: CMTime { CMTime(seconds: 5410.9, preferredTimescale: 600) }
}

/// 只替换 SDK 命令边界，不创建音频输出；业务状态仍由 AudioPlayerService 维护。
private final class ExternalResolutionQueuePlayer: AVQueuePlayer {
    private var heldItem: AVPlayerItem?
    private var requestedRate: Float = 0
    private var seconds: Double = 0
    private var playExpectation: XCTestExpectation?
    private(set) var playCalls = 0
    private(set) var seekTargets: [Double] = []
    override var currentItem: AVPlayerItem? { heldItem }
    override var timeControlStatus: AVPlayer.TimeControlStatus { .paused }
    override var rate: Float {
        get { requestedRate }
        set { requestedRate = newValue }
    }
    override func insert(_ item: AVPlayerItem, after afterItem: AVPlayerItem?) { heldItem = item }
    override func removeAllItems() { heldItem = nil }
    override func pause() { requestedRate = 0 }
    override func play() {
        playCalls += 1
        playExpectation?.fulfill()
        playExpectation = nil
    }
    override func currentTime() -> CMTime { CMTime(seconds: seconds, preferredTimescale: 600) }
    override func seek(to time: CMTime, toleranceBefore: CMTime, toleranceAfter: CMTime,
                       completionHandler: @escaping @Sendable (Bool) -> Void) {
        seekTargets.append(time.seconds)
        seconds = time.seconds
        completionHandler(true)
    }
    func expectPlay(after previousCalls: Int = 0) -> XCTestExpectation {
        let expectation = XCTestExpectation(description: "player receives play command")
        if playCalls > previousCalls { expectation.fulfill() }
        else { playExpectation = expectation }
        return expectation
    }
}

private enum ExternalResolutionTestError: LocalizedError {
    case denied, missingRequest
    var errorDescription: String? {
        switch self {
        case .denied: return "fixture denied"
        case .missingRequest: return "Missing external resolution request"
        }
    }
}
