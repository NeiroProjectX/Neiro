import AVFoundation
import SwiftData
import XCTest
@testable import Neiro

@MainActor
final class AudioPlayerStandbyQueueTests: XCTestCase {
    @MainActor private struct Environment {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = "NeiroStandbyTests-" + UUID().uuidString
        let defaults: UserDefaults
        let store: StandbyQueueStore

        init() throws {
            defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            store = StandbyQueueStore(directory: root, defaults: defaults)
        }

        func cleanup() {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }

        func player() -> AudioPlayerService {
            AudioPlayerService(systemIntegrationEnabled: false, standbyStore: store,
                               itemFactory: { _ in AVPlayerItem(asset: AVMutableComposition()) })
        }
    }

    private func track(_ id: String, workID: Int = 42, context: SubtitleTrackContext? = nil) -> AudioTrack {
        AudioTrack(id: id, title: "01.mp3", streamUrl: "https://example.invalid/" + id,
                   duration: 180, workId: workID, hash: "\(workID)/\(id)",
                   mediaRoute: .asmrOne, subtitleContext: context)
    }

    func testNewInstanceRestoresQueueIndexAndPendingSeekTarget() throws {
        let env = try Environment()
        defer { env.cleanup() }
        let original = env.player()
        defer { original.stopPlayback() }
        original.playQueue([track("one"), track("two"), track("three")], from: 1, seekTo: 45)
        original.saveStandbySnapshot()
        let restored = env.player()
        defer { restored.stopPlayback() }
        XCTAssertEqual(restored.queue.map(\.id), ["one", "two", "three"])
        XCTAssertEqual(restored.currentIndex, 1)
        XCTAssertEqual(restored.currentTrack?.id, "two")
        XCTAssertEqual(restored.position, 45)
        XCTAssertEqual(try env.store.load()?.position, 45)
    }

    func testExplicitSingleTrackReplacesOlderAlbumOfSameWork() throws {
        let env = try Environment()
        defer { env.cleanup() }
        let original = env.player()
        defer { original.stopPlayback() }
        original.playQueue([track("old-one"), track("old-two")])
        original.playQueue([track("different-directory")], seekTo: 37)
        let restored = env.player()
        defer { restored.stopPlayback() }
        XCTAssertEqual(restored.queue.map(\.id), ["different-directory"])
        XCTAssertEqual(restored.currentTrack?.id, "different-directory")
        XCTAssertEqual(restored.position, 37)
        XCTAssertEqual(try env.store.load()?.queueIsComplete, true)
    }

    func testSubtitleIdentitySurvivesColdStartWithoutDeletingItsStorage() throws {
        let env = try Environment()
        defer { env.cleanup() }
        let context = SubtitleTrackContext(workID: 42, sourceID: "RJ00000042",
                                           relativePath: ["CD1", "01.mp3"], trackHash: "42/one", duration: 180)
        let original = env.player()
        defer { original.stopPlayback() }
        original.play(track: track("one", context: context))
        let restored = env.player()
        defer { restored.stopPlayback() }
        XCTAssertEqual(restored.currentTrack?.subtitleContext?.stableKey, context.stableKey)
    }

    func testLegacyQueueMigratesOnceAndClearPreventsLegacyResurrection() throws {
        let env = try Environment()
        defer { env.cleanup() }
        let snapshot = StandbyQueueSnapshot(tracks: [StandbyTrackSnapshot(track: track("legacy"), position: 15)],
                                           currentIndex: 0, position: 15)
        env.defaults.set(try JSONEncoder().encode(snapshot), forKey: StandbyQueueStore.legacyQueueKey)
        XCTAssertEqual(try env.store.load()?.tracks.first?.id, "legacy")
        XCTAssertNil(env.defaults.data(forKey: StandbyQueueStore.legacyQueueKey))
        try env.store.clear()
        XCTAssertNil(try env.store.load())
    }

    func testLegacySingleTrackCanRequestHydrationButExplicitSingleQueueCannot() throws {
        let env = try Environment()
        defer { env.cleanup() }
        let legacy = StandbyTrackSnapshot(track: track("legacy-single"), position: 19)
        env.defaults.set(try JSONEncoder().encode(legacy), forKey: StandbyQueueStore.trackKey)
        XCTAssertEqual(try env.store.load()?.queueIsComplete, false)
        let service = env.player()
        defer { service.stopPlayback() }
        service.play(track: track("explicit-single"))
        XCTAssertEqual(try env.store.load()?.queueIsComplete, true)
        XCTAssertEqual(try env.store.load()?.tracks.first?.id, "explicit-single")
    }

    func testSingleWorkClearRemapsOtherCurrentTrackAndPreservesPosition() throws {
        let env = try Environment()
        defer { env.cleanup() }
        try env.store.save(StandbyQueueSnapshot(tracks: [
            StandbyTrackSnapshot(track: track("delete", workID: 1), position: 0),
            StandbyTrackSnapshot(track: track("keep", workID: 2), position: 25)
        ], currentIndex: 1, position: 25))
        try env.store.clear(workID: 1)
        let restored = try XCTUnwrap(env.store.load())
        XCTAssertEqual(restored.tracks.map(\.id), ["keep"])
        XCTAssertEqual(restored.currentIndex, 0)
        XCTAssertEqual(restored.position, 25)
    }

    func testPrivacyClearCannotBeUndoneByLaterBackgroundSnapshot() async throws {
        let env = try Environment()
        defer { env.cleanup() }
        let service = env.player()
        defer { service.stopPlayback() }
        let container = try ModelContainer(for: PlaybackCheckpoint.self, WorkPlaybackHistory.self,
            ListeningSession.self, PrivacyTombstone.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        service.persistenceCoordinator = PlaybackPersistenceCoordinator(store: PlaybackPersistenceStore(container: container))
        service.play(track: track("private"))
        let outcome = await service.privacyClearAll()
        XCTAssertTrue(outcome.isFullySuccessful)
        service.forceCheckpoint()
        service.saveStandbySnapshot()
        XCTAssertNil(try env.store.load())
    }

    func testCloseReleasesCurrentItemAndForgetsStandby() throws {
        let env = try Environment()
        defer { env.cleanup() }
        let service = env.player()
        service.play(track: track("close"))
        service.clearCurrentTrack()
        XCTAssertNil(service.currentTrack)
        XCTAssertTrue(service.queue.isEmpty)
        XCTAssertNil(try env.store.load())
        let restored = env.player()
        XCTAssertNil(restored.currentTrack)
    }

    func testExternalSnapshotRequiresProviderResolutionAndKeepsCapabilities() throws {
        var capabilities = SourceCapabilities.readOnlyExternal
        capabilities.supportsProgressiveDownload = false
        let descriptor = ExternalSourceDescriptor(providerID: "provider", instanceID: "instance",
            displayName: "Source", badgeName: "Source", baseURL: try XCTUnwrap(URL(string: "https://example.invalid")),
            capabilities: capabilities)
        let reference = SourceTrackRef(work: SourceWorkRef(descriptor: descriptor, rawWorkKey: "work"), rawTrackKey: "one")
        let mount = SourceMountIdentity(providerID: "provider", instanceID: "instance", rawWorkKey: "work",
                                        catalogRJ: nil, sourcePageURL: nil, coverURL: nil)
        let source = AudioTrack(id: "external", title: "HLS", streamUrl: "https://example.invalid/expired.m3u8",
            hash: "one", sourceMount: mount, mediaRoute: .external(ExternalMediaRoute(
                headers: ["Referer": "https://example.invalid"], userAgent: "test",
                supportsByteRangeCache: false, supportsAudioEffects: false,
                requiresPerPlaybackResolution: false, kind: .hls)), sourceTrackRef: reference)
        let snapshot = StandbyTrackSnapshot(track: source, position: 30)
        let decoded = try JSONDecoder().decode(StandbyTrackSnapshot.self, from: JSONEncoder().encode(snapshot))
        let restored = decoded.toAudioTrack()
        XCTAssertNil(restored.streamUrl)
        XCTAssertEqual(restored.validatedSourceTrackRef, reference)
        XCTAssertTrue(restored.needsExternalMediaResolution(at: Date(), startingPlayback: true))
        guard case .external(let route) = restored.mediaRoute else { return XCTFail("Lost external route") }
        XCTAssertEqual(route.kind, .hls)
        XCTAssertFalse(route.supportsByteRangeCache)
        XCTAssertFalse(route.supportsAudioEffects)
    }

    func testInvalidSnapshotDoesNotReplaceValidState() throws {
        let env = try Environment()
        defer { env.cleanup() }
        try env.store.save(StandbyQueueSnapshot(tracks: [StandbyTrackSnapshot(track: track("valid"), position: 0)],
                                               currentIndex: 0, position: 0))
        XCTAssertThrowsError(try env.store.save(StandbyQueueSnapshot(tracks: [], currentIndex: 0, position: .nan)))
        XCTAssertEqual(try env.store.load()?.tracks.first?.id, "valid")
    }

    func testStandbySnapshotPersistsVoiceActorsAndDecodesLegacyJSONWithoutKey() throws {
        let withVAs = AudioTrack(id: "42-1/2", title: "01.mp3",
                                 streamUrl: "https://example.invalid/01.mp3",
                                 artist: "Circle", workId: 42, hash: "1/2",
                                 mediaRoute: .asmrOne,
                                 voiceActors: ["Actor A", "Actor B"])
        let snapshot = StandbyTrackSnapshot(track: withVAs, position: 12)
        let decoded = try JSONDecoder().decode(StandbyTrackSnapshot.self, from: JSONEncoder().encode(snapshot))
        XCTAssertEqual(decoded.toAudioTrack().voiceActors, ["Actor A", "Actor B"])

        let legacyJSON = Data(#"{"id":"42-1/2","title":"01.mp3","artist":"Circle","workId":42,"hash":"1/2"}"#.utf8)
        let legacyDecoded = try JSONDecoder().decode(StandbyTrackSnapshot.self, from: legacyJSON)
        XCTAssertNil(legacyDecoded.toAudioTrack().voiceActors)
    }

    func testWorkMetadataCacheIsBoundedAndReturnsCachedWork() throws {
        let env = try Environment()
        defer { env.cleanup() }
        let service = env.player()
        defer { service.stopPlayback() }
        for id in 1...30 {
            let work = try Work(id: id, title: "Work \(id)")
            service.cacheWork(work)
        }
        XCTAssertNil(service.cachedWork(for: 1))
        XCTAssertNil(service.cachedWork(for: 6))
        XCTAssertEqual(service.cachedWork(for: 7)?.title, "Work 7")
        XCTAssertEqual(service.cachedWork(for: 30)?.title, "Work 30")
    }

    func testResumingRestoredStandbyTrackPreservesSavedPositionAndDurationWhileLoading() throws {
        let env = try Environment()
        defer { env.cleanup() }
        let original = env.player()
        defer { original.stopPlayback() }
        original.playQueue([track("one"), track("two")], from: 1, seekTo: 72)
        XCTAssertEqual(original.position, 72, accuracy: 0.001, "带初始定位切入时不应先把进度条归零")
        original.saveStandbySnapshot()

        let restored = env.player()
        defer { restored.stopPlayback() }
        XCTAssertEqual(restored.position, 72, accuracy: 0.001)
        XCTAssertEqual(restored.duration, 180, accuracy: 0.001)

        // 冷启动恢复后点击继续播放：加载完成前进度与总时长都必须保持在原位置。
        restored.play()
        XCTAssertEqual(restored.position, 72, accuracy: 0.001)
        XCTAssertEqual(restored.duration, 180, accuracy: 0.001)
    }

    func testStandbySnapshotRetainsRuntimeDurationWhenTrackMetadataLacksDuration() async throws {
        let env = try Environment()
        defer { env.cleanup() }
        let durationlessTrack = AudioTrack(
            id: "unknown-dur",
            title: "01.mp3",
            streamUrl: "https://example.invalid/unknown-dur",
            duration: nil,
            workId: 42,
            hash: "42/unknown-dur",
            mediaRoute: .asmrOne
        )
        let originalPlayer = StandbySeekableQueuePlayer()
        let original = AudioPlayerService(
            player: originalPlayer,
            systemIntegrationEnabled: false,
            standbyStore: env.store,
            itemFactory: { _ in StandbyDurationReadyItem(asset: AVMutableComposition()) },
            effectTrackLoader: { _ in .unsupported("待命测试边界") }
        )
        defer { original.stopPlayback() }
        original.playQueue([durationlessTrack], seekTo: 95)
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while original.duration <= 0, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(original.duration, 240, accuracy: 0.001)
        original.saveStandbySnapshot()

        let restored = env.player()
        defer { restored.stopPlayback() }
        XCTAssertEqual(restored.duration, 240, accuracy: 0.001)
        XCTAssertEqual(restored.position, 95, accuracy: 0.001)

        restored.play()
        XCTAssertEqual(restored.position, 95, accuracy: 0.001)
        XCTAssertEqual(restored.duration, 240, accuracy: 0.001)
    }

    func testClearExternalTrackIfActiveStopsExternalPlaybackAndPreservesOfficialTrack() throws {
        let env = try Environment()
        defer { env.cleanup() }
        let service = env.player()
        defer { service.stopPlayback() }

        let officialTrack = track("official", workID: 1001)
        service.playQueue([officialTrack], from: 0)
        XCTAssertEqual(service.currentTrack?.id, "official")

        service.clearExternalTrackIfActive()
        XCTAssertEqual(service.currentTrack?.id, "official", "主站音轨不得因停用外源而被误停")

        let mount = SourceMountIdentity(
            providerID: ExternalSourceID.alistProvider,
            instanceID: ExternalSourceID.alistMoonInstance,
            rawWorkKey: "moon/demo",
            catalogRJ: nil,
            sourcePageURL: nil,
            coverURL: nil
        )
        let externalTrack = AudioTrack(
            id: "ext-moon-1",
            title: "01.mp3",
            streamUrl: "https://media.example.invalid/01.mp3",
            duration: 120,
            workId: 0,
            hash: "moon/demo/01.mp3",
            sourceMount: mount,
            mediaRoute: .external(ExternalMediaRoute(
                headers: [:],
                userAgent: "NeiroTest",
                supportsByteRangeCache: false,
                supportsAudioEffects: false,
                requiresPerPlaybackResolution: false
            ))
        )
        service.playQueue([externalTrack], from: 0)
        XCTAssertEqual(service.currentTrack?.id, "ext-moon-1")

        service.clearExternalTrackIfActive()
        XCTAssertNil(service.currentTrack, "关闭外部音源后应立即停止并清空外源音轨")
        XCTAssertTrue(service.queue.isEmpty)
        XCTAssertNil(try env.store.load(), "清理外源曲目后待命队列也应一并清除")
    }
}

private final class StandbyDurationReadyItem: AVPlayerItem {
    override var status: AVPlayerItem.Status { .readyToPlay }
    override var duration: CMTime { CMTime(seconds: 240, preferredTimescale: 600) }
    override var seekableTimeRanges: [NSValue] {
        [NSValue(timeRange: CMTimeRange(start: .zero, duration: duration))]
    }
}

private final class StandbySeekableQueuePlayer: AVQueuePlayer {
    private var heldItem: AVPlayerItem?
    private var playheadSeconds: Double = 0

    override var currentItem: AVPlayerItem? { heldItem }
    override func insert(_ item: AVPlayerItem, after afterItem: AVPlayerItem?) { heldItem = item }
    override func removeAllItems() { heldItem = nil }
    override func play() {}
    override func pause() {}
    override func currentTime() -> CMTime { CMTime(seconds: playheadSeconds, preferredTimescale: 600) }
    override func seek(to time: CMTime, toleranceBefore: CMTime, toleranceAfter: CMTime,
                       completionHandler: @escaping @Sendable (Bool) -> Void) {
        playheadSeconds = time.seconds
        completionHandler(true)
    }
}
