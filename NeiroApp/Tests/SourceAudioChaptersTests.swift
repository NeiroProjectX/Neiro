import AVFoundation
import XCTest
@testable import Neiro

@MainActor
final class SourceAudioChaptersTests: XCTestCase {
    private static let chapters = [
        ExternalAudioChapter(title: "はじめに", startTime: 0),
        ExternalAudioChapter(title: "第二区間", startTime: 253),
        ExternalAudioChapter(title: "第三区間", startTime: 878)
    ]

    func testChapterBoundariesUsePlaybackPositionAndKeepFullTime() throws {
        let work = try makeWork()
        let track = try makeTrack(work)
        for (position, expected) in [(0.0, 0), (252.99, 0), (253, 1), (877.99, 1), (878, 2)] {
            XCTAssertEqual(SourceAudioChapterPlayback.activeIndex(for: work, target: track,
                current: track, position: position), expected)
        }
        XCTAssertNil(SourceAudioChapterPlayback.activeIndex(for: work, target: track,
                                                            current: track, position: .nan))
        XCTAssertEqual(SourceAudioChapterPlayback.formattedTime(253), "00:04:13")
        XCTAssertEqual(SourceAudioChapterPlayback.formattedTime(4_355), "01:12:35")
    }

    func testHighlightRequiresExactSourceAndTrackEvenWithSameRJ() throws {
        let work = try makeWork()
        let target = try makeTrack(work)
        let otherProvider = try makeTrack(makeWork(provider: "other-provider"))
        let otherInstance = try makeTrack(makeWork(instance: "other.example"))
        let otherWork = try makeTrack(makeWork(rawWorkKey: "post:43"))
        let otherTrack = try makeTrack(work, key: "post:42/audio:bonus")
        let official = AudioTrack(id: target.id, title: "本編", streamUrl: target.streamUrl,
                                  workId: work.id, sourceId: work.sourceId, mediaRoute: .asmrOne)
        XCTAssertTrue(PlayerMenuSnapshot.current(track: target, work: work).hasAudioChapters)
        for current in [otherProvider, otherInstance, otherWork, official] {
            XCTAssertNil(SourceAudioChaptersRequest(work: work, track: current))
            XCTAssertFalse(PlayerMenuSnapshot.current(track: current, work: work).hasAudioChapters,
                           "播放器不得用上个来源的详情开放章节入口")
        }
        for current in [otherProvider, otherInstance, otherWork, otherTrack, official] {
            XCTAssertEqual(current.sourceId, target.sourceId)
            XCTAssertNil(SourceAudioChapterPlayback.activeIndex(for: work, target: target,
                                                                current: current, position: 300))
        }
        let refreshedURL = try makeTrack(work, url: "https://media.example/whole.m3u8?token=renewed")
        XCTAssertEqual(SourceAudioChapterPlayback.activeIndex(for: work, target: target,
                                                              current: refreshedURL, position: 300), 1)
        XCTAssertNil(SourceAudioChapterPlayback.targetTrack(for: work, tracks: [target, otherTrack]),
                     "章节未声明多个媒体映射时，不能任取第一条音轨")
    }

    func testSelectionKeepsExistingQueueAndDefersNewSourceSeekUntilReady() async throws {
        let work = try makeWork()
        let target = try makeTrack(work)
        let extra = try makeTrack(work, key: "post:42/audio:bonus")
        let engine = ChapterCommandPlayer()
        let service = AudioPlayerService(player: engine, systemIntegrationEnabled: false,
            itemFactory: { _ in ChapterReadyItem(asset: AVMutableComposition()) },
            effectTrackLoader: { _ in .unsupported("章节测试的 SDK 边界") })
        defer { service.stopPlayback() }

        service.playQueue([target, extra])
        let firstPreparation = try XCTUnwrap(service.itemPreparationTask)
        await firstPreparation.value
        service.pause()
        let oldLoop = try XCTUnwrap(Slice.validated(a: 10_000, b: 20_000, durationMs: 3_600_000))
        XCTAssertTrue(service.setABLoop(slice: oldLoop))
        let generation = service.playbackGeneration
        XCTAssertTrue(SourceAudioChapterPlayback.select(Self.chapters[1], work: work, tracks: [target], player: service))
        XCTAssertEqual(service.playbackGeneration, generation, "同一媒体不得重建播放项")
        XCTAssertEqual(service.queue.map(\.id), [target.id, extra.id], "定位不复制整段音频或丢弃后续队列")
        XCTAssertEqual(engine.seekTargets.last, 253)
        XCTAssertFalse(service.abLoopActive, "跨章节不能被旧 A-B 循环夹回原区间")
        XCTAssertFalse(service.wantsToPlay, "同一媒体仅定位，保留暂停意图")

        let anotherWork = try makeWork(instance: "other.example")
        let anotherTarget = try makeTrack(anotherWork)
        XCTAssertTrue(SourceAudioChapterPlayback.select(Self.chapters[2], work: anotherWork,
                                                        tracks: [anotherTarget], player: service))
        let nextPreparation = try XCTUnwrap(service.itemPreparationTask)
        await nextPreparation.value
        XCTAssertGreaterThan(service.playbackGeneration, generation)
        XCTAssertEqual(service.queue.map(\.id), [anotherTarget.id])
        XCTAssertEqual(engine.seekTargets.last, 878, "首次播放必须通过现有挂起 seek 落到章节起点")
        XCTAssertEqual(service.currentTrack?.sourceMount?.identityKey, anotherWork.sourceMount?.identityKey)

        let currentGeneration = service.playbackGeneration
        XCTAssertFalse(SourceAudioChapterPlayback.select(Self.chapters[0], work: anotherWork,
                                                         tracks: [anotherTarget, target], player: service))
        XCTAssertEqual(service.playbackGeneration, currentGeneration)
    }

    func testBoundChaptersSelectAndHighlightTheirExactMedia() throws {
        let mainKey = "post:42/audio:main"
        let bonusKey = "post:42/audio:bonus"
        let chapters = [
            ExternalAudioChapter(title: "本編", startTime: 0, rawTrackKey: mainKey),
            ExternalAudioChapter(title: "本編二章", startTime: 253, rawTrackKey: mainKey),
            ExternalAudioChapter(title: "特典", startTime: 0, rawTrackKey: bonusKey),
            ExternalAudioChapter(title: "特典二章", startTime: 100, rawTrackKey: bonusKey)
        ]
        var work = try makeWork()
        work.externalMetadata = ExternalWorkMetadata(audioChapters: chapters)
        let main = try makeTrack(work, key: mainKey)
        let bonus = try makeTrack(work, key: bonusKey)
        let tracks = [main, bonus]
        XCTAssertEqual(SourceAudioChapterPlayback.targetTrack(for: chapters[0], work: work, tracks: tracks)?.id, main.id)
        XCTAssertEqual(SourceAudioChapterPlayback.targetTrack(for: chapters[2], work: work, tracks: tracks)?.id, bonus.id)
        XCTAssertEqual(SourceAudioChapterPlayback.activeIndex(for: work, tracks: tracks, current: main, position: 300), 1)
        XCTAssertEqual(SourceAudioChapterPlayback.activeIndex(for: work, tracks: tracks, current: bonus, position: 300), 3)
        XCTAssertNil(SourceAudioChapterPlayback.targetTrack(for: chapters[2], work: work, tracks: [main]))
        XCTAssertNil(SourceAudioChapterPlayback.targetTrack(for: chapters[0], work: work, tracks: [main, main]),
                     "重复身份不能任取一个目标")
        XCTAssertNotNil(SourceAudioChaptersRequest(work: work, track: bonus))
        let unrelated = try makeTrack(work, key: "undeclared")
        XCTAssertNil(SourceAudioChaptersRequest(work: work, track: unrelated))
    }

    func testCrossTrackChapterKeepsQueueAndUsesPendingSeek() async throws {
        let mainKey = "post:42/audio:main"
        let bonusKey = "post:42/audio:bonus"
        let chapter = ExternalAudioChapter(title: "特典二章", startTime: 100, rawTrackKey: bonusKey)
        var work = try makeWork()
        work.externalMetadata = ExternalWorkMetadata(audioChapters: [chapter])
        let main = try makeTrack(work, key: mainKey)
        let bonus = try makeTrack(work, key: bonusKey)
        let engine = ChapterCommandPlayer()
        let service = AudioPlayerService(player: engine, systemIntegrationEnabled: false,
            itemFactory: { _ in ChapterReadyItem(asset: AVMutableComposition()) },
            effectTrackLoader: { _ in .unsupported("章节测试的 SDK 边界") })
        defer { service.stopPlayback() }
        service.playQueue([main, bonus])
        await service.itemPreparationTask?.value
        XCTAssertTrue(SourceAudioChapterPlayback.select(chapter, work: work, tracks: [main, bonus], player: service))
        await service.itemPreparationTask?.value
        XCTAssertEqual(service.queue.map(\.id), [main.id, bonus.id])
        XCTAssertEqual(service.currentTrack?.id, bonus.id)
        XCTAssertEqual(engine.seekTargets.last, 100)
    }

    func testChapterHeaderDomainNamesRenderFullUppercaseDomains() {
        let cases: [(String, String, String)] = [
            (ExternalSourceID.asmr18FansProvider, ExternalSourceID.asmr18FansInstance, "ASMR18.FANS"),
            (ExternalSourceID.jasmrProvider, ExternalSourceID.jasmrInstance, "JASMR.NET"),
            (ExternalSourceID.japaneseAsmrProvider, ExternalSourceID.japaneseAsmrInstance, "JAPANESEASMR.COM"),
            (ExternalSourceID.hentaiAsmrProvider, ExternalSourceID.hentaiAsmrInstance, "HENTAIASMR.MOE"),
            (ExternalSourceID.asmrHentaiProvider, ExternalSourceID.asmrHentaiInstance, "ASMRHENTAI.NET"),
            ("custom", "example.test", "EXAMPLE.TEST")
        ]
        for (provider, instance, expected) in cases {
            let mount = SourceMountIdentity(
                providerID: provider, instanceID: instance, rawWorkKey: "post:1",
                catalogRJ: nil, sourcePageURL: nil, coverURL: nil,
                displayTitle: "Work", sourceBadge: "ShortBadge"
            )
            XCTAssertEqual(mount.presentedDomainName, expected)
        }
    }

    private func makeWork(provider: String = "japaneseasmr", instance: String = "japaneseasmr.com",
                          rawWorkKey: String = "post:42") throws -> Work {
        var work = try Work(id: 42, title: "章节夹具", sourceId: "RJ01234567",
            sourceMount: SourceMountIdentity(providerID: provider, instanceID: instance,
                rawWorkKey: rawWorkKey, catalogRJ: "RJ01234567", sourcePageURL: nil, coverURL: nil))
        work.externalMetadata = ExternalWorkMetadata(audioChapters: Self.chapters)
        return work
    }

    private func makeTrack(_ work: Work, key: String = "post:42/audio:main",
                           url: String = "https://media.example/whole.m3u8") throws -> AudioTrack {
        let mount = try XCTUnwrap(work.sourceMount)
        let descriptor = ExternalSourceDescriptor(providerID: mount.providerID, instanceID: mount.instanceID,
            displayName: "章节夹具", badgeName: "来源", baseURL: URL(string: "https://source.example")!,
            capabilities: .readOnlyExternal)
        let node = try TrackNode(type: .audio, title: "本編", hash: key, mediaStreamUrl: url,
                                 duration: 3_600, sourceTrackMount: SourceTrackMount(rawTrackKey: key))
        let ref = SourceTrackRef(work: SourceWorkRef(descriptor: descriptor, rawWorkKey: mount.rawWorkKey),
                                 rawTrackKey: key)
        return try XCTUnwrap(AudioTrack.external(from: node, work: work, mount: mount,
            capabilities: descriptor.capabilities, workTitle: work.title, sourceTrackRef: ref))
    }
}

/// 只控制 AVPlayer 的 SDK 边界；定位、挂起 seek、队列和来源切换走生产服务。
private final class ChapterReadyItem: AVPlayerItem {
    override var status: AVPlayerItem.Status { .readyToPlay }
    override var duration: CMTime { CMTime(seconds: 3_600, preferredTimescale: 600) }
    override var seekableTimeRanges: [NSValue] {
        [NSValue(timeRange: CMTimeRange(start: .zero, duration: duration))]
    }
}

private final class ChapterCommandPlayer: AVQueuePlayer {
    private var heldItem: AVPlayerItem?
    private var heldRate: Float = 0
    private(set) var seekTargets: [Double] = []
    override var currentItem: AVPlayerItem? { heldItem }
    override var rate: Float {
        get { heldRate }
        set { heldRate = newValue }
    }
    override func insert(_ item: AVPlayerItem, after afterItem: AVPlayerItem?) { heldItem = item }
    override func removeAllItems() { heldItem = nil }
    override func play() {}
    override func pause() { heldRate = 0 }
    override func currentTime() -> CMTime { CMTime(seconds: seekTargets.last ?? 0, preferredTimescale: 600) }
    override func seek(to time: CMTime, toleranceBefore: CMTime, toleranceAfter: CMTime,
                       completionHandler: @escaping @Sendable (Bool) -> Void) {
        seekTargets.append(time.seconds)
        completionHandler(true)
    }
}
