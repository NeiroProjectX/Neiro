import AVKit
import Foundation
import UIKit
import XCTest
@testable import Neiro

/// 已核验的全年龄作品；章节、解析路由和播放均使用生产实现。
@MainActor
final class Asmr18FansPlaybackTests: XCTestCase {
    func testHLSPlaysFromParsedChapterPausesAndSeeksThroughRegistry() async throws {
        let suite = "Asmr18FansPlaybackTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = ExternalSourcesSettings(defaults: defaults)
        settings.setEnabled(true)
        let registry = ExternalSourceRegistry(settings: settings)
        let provider = Asmr18FansSourceProvider()
        registry.register(provider)
        XCTAssertEqual(provider.descriptor.identityKey, ExternalSourceID.asmr18Fans)
        let registered = try XCTUnwrap(registry.provider(forProviderID: ExternalSourceID.asmr18Fans))
        let workRef = SourceWorkRef(descriptor: registered.descriptor, rawWorkKey: "post:33560")
        let fetchedWork = try await registered.fetchWork(ref: workRef)
        let mount = try XCTUnwrap(fetchedWork.sourceMount)
        let work = try XCTUnwrap(registry.stampLocalID(fetchedWork, mount: mount))
        XCTAssertEqual(mount.catalogRJ, "RJ01708868")
        let chapters = try XCTUnwrap(work.externalMetadata?.audioChapters)
        let initialChapter = try XCTUnwrap(chapters.first { $0.startTime > 0 })
        let trackKey = try XCTUnwrap(initialChapter.rawTrackKey,
                                    "源站章节必须绑定真实媒体，不能按同一 RJ 猜轨道")
        let openingChapter = try XCTUnwrap(chapters.first {
            $0.startTime == 0 && $0.rawTrackKey == trackKey
        })
        let nodes = try await registered.fetchTracks(ref: workRef)
        let tracks = try nodes.flatMap { $0.flattenAudio() }.map { node in
            let key = try XCTUnwrap(node.sourceTrackMount?.rawTrackKey)
            return try XCTUnwrap(AudioTrack.external(
                from: node, work: work, mount: mount, capabilities: registered.descriptor.capabilities,
                workTitle: work.title, sourceTrackRef: SourceTrackRef(work: workRef, rawTrackKey: key)))
        }
        let target = try XCTUnwrap(tracks.first { $0.validatedSourceTrackRef?.rawTrackKey == trackKey })
        let reference = try XCTUnwrap(target.validatedSourceTrackRef)
        var resolvedReferences: [SourceTrackRef] = []
        let player = AVQueuePlayer()
        player.isMuted = true
        let service = AudioPlayerService(player: player, systemIntegrationEnabled: false,
                                         externalMediaResolver: { requested in
            resolvedReferences.append(requested)
            return try await registry.resolveMedia(for: requested)
        })

        let audioSession = AVAudioSession.sharedInstance()
        let originalCategory = audioSession.category
        let originalMode = audioSession.mode
        let originalOptions = audioSession.categoryOptions
        addTeardownBlock {
            try audioSession.setActive(false, options: .notifyOthersOnDeactivation)
            try audioSession.setCategory(originalCategory, mode: originalMode, options: originalOptions)
        }
        try audioSession.setCategory(.playback, mode: .default)
        try audioSession.setActive(true)

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive })
        let previousKeyWindow = scene.windows.first { $0.isKeyWindow }
        let host = AVPlayerViewController()
        host.player = player
        host.showsPlaybackControls = false
        let window = UIWindow(windowScene: scene)
        window.frame = scene.coordinateSpace.bounds
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.layoutIfNeeded()

        var attachedItem: AVPlayerItem?
        var resolvedAssetURL: URL?
        var snapshots: [String] = []
        defer {
            snapshots.append(snapshot(player: player, service: service, phase: "finished"))
            record(url: resolvedAssetURL, item: attachedItem, player: player, service: service, snapshots: snapshots)
            service.stopPlayback()
            attachedItem?.cancelPendingSeeks()
            attachedItem?.asset.cancelLoading()
            host.player = nil
            window.isHidden = true
            window.rootViewController = nil
            previousKeyWindow?.makeKey()
            XCTAssertNil(player.currentItem)
            XCTAssertNil(service.currentTrack)
            XCTAssertTrue(service.queue.isEmpty)
            XCTAssertFalse(service.isPlaying)
        }

        XCTAssertTrue(host.view.window === window)
        let deadline = ProcessInfo.processInfo.systemUptime + 45
        XCTAssertTrue(SourceAudioChapterPlayback.select(initialChapter, work: work, tracks: tracks, player: service),
                      "首次点章节必须通过现有挂起 seek 开始播放")
        let resolution = try XCTUnwrap(service.externalMediaResolutionTask)
        await resolution.value
        let item = try XCTUnwrap(player.currentItem, service.error ?? "注册表未解析出原生播放项")
        attachedItem = item
        item.preferredForwardBufferDuration = 1
        let assetURL = try XCTUnwrap((item.asset as? AVURLAsset)?.url)
        resolvedAssetURL = assetURL
        XCTAssertTrue(["hls.asmr18.fans", "cdn3.cloudintech.net"].contains(assetURL.host?.lowercased() ?? ""))
        XCTAssertEqual(assetURL.pathExtension.lowercased(), "m3u8")
        XCTAssertEqual(service.currentTrack?.validatedSourceTrackRef, reference)
        snapshots.append(snapshot(player: player, service: service, phase: "installed"))
        try await wait(item: item, player: player, service: service, deadline: deadline,
                       phase: "initial chapter playback") {
            player.currentTime().seconds >= initialChapter.startTime + 0.2
                && player.timeControlStatus == .playing && service.isPlaying
        }
        XCTAssertLessThan(player.currentTime().seconds, initialChapter.startTime + 3,
                          "首次播放必须落在源站章节起点附近")
        snapshots.append(snapshot(player: player, service: service, phase: "chapter-advanced"))

        service.pause()
        try await wait(item: item, player: player, service: service, deadline: deadline,
                       phase: "hls pause settled") {
            player.rate == 0 && player.timeControlStatus == .paused && !service.isPlaying
        }
        let pausedAt = player.currentTime().seconds
        try await Task.sleep(for: .milliseconds(180))
        XCTAssertEqual(player.rate, 0)
        XCTAssertEqual(player.currentTime().seconds, pausedAt, accuracy: 0.1)
        XCTAssertFalse(service.wantsToPlay)
        XCTAssertFalse(service.isPlaying)
        snapshots.append(snapshot(player: player, service: service, phase: "paused"))

        let generation = service.playbackGeneration
        XCTAssertTrue(SourceAudioChapterPlayback.select(openingChapter, work: work, tracks: tracks, player: service))
        try await wait(item: item, player: player, service: service, deadline: deadline,
                       phase: "paused chapter seek") {
            abs(player.currentTime().seconds - openingChapter.startTime) < 0.75
                && player.rate == 0 && !service.isPlaying
        }
        XCTAssertFalse(service.wantsToPlay, "同媒体章节定位必须保留暂停意图")
        XCTAssertEqual(service.playbackGeneration, generation, "章节定位不得重建队列")
        XCTAssertEqual(service.queue.map(\.id), [target.id])
        snapshots.append(snapshot(player: player, service: service, phase: "chapter-seeked"))

        let resumedAt = player.currentTime().seconds
        service.play()
        try await wait(item: item, player: player, service: service, deadline: deadline,
                       phase: "resumed playback") {
            player.currentTime().seconds >= resumedAt + 0.2
                && player.timeControlStatus == .playing && service.isPlaying
        }
        snapshots.append(snapshot(player: player, service: service, phase: "resumed"))
        XCTAssertTrue(player.currentItem === item)
        XCTAssertEqual(service.currentTrack?.validatedSourceTrackRef, reference)
        XCTAssertEqual(resolvedReferences, [reference], "章节与暂停恢复不得重复解析或替换来源")
    }

    private func wait(item: AVPlayerItem, player: AVQueuePlayer, service: AudioPlayerService,
                      deadline: TimeInterval, phase: String, condition: () -> Bool) async throws {
        while true {
            if let error = item.error ?? player.error { throw error }
            if let error = service.error { throw Asmr18PlaybackFailure(message: error) }
            guard item.status != .failed else {
                throw Asmr18PlaybackFailure(message: "AVPlayerItem failed without an AVError")
            }
            if item.status == .readyToPlay, player.currentTime().seconds.isFinite, condition() { return }
            guard ProcessInfo.processInfo.systemUptime < deadline else {
                throw Asmr18PlaybackFailure(message: "Timed out: \(phase); "
                    + snapshot(player: player, service: service, phase: phase))
            }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    private func snapshot(player: AVQueuePlayer, service: AudioPlayerService, phase: String) -> String {
        "\(phase): status=\(player.currentItem?.status.rawValue ?? -1) time=\(player.currentTime().seconds) "
            + "rate=\(player.rate) timeControl=\(player.timeControlStatus.rawValue) "
            + "waiting=\(player.reasonForWaitingToPlay?.rawValue ?? "none") playing=\(service.isPlaying)"
    }

    private func record(url: URL?, item: AVPlayerItem?, player: AVQueuePlayer,
                        service: AudioPlayerService, snapshots: [String]) {
        let errors = item?.errorLog()?.events.map {
            "domain=\($0.errorDomain) code=\($0.errorStatusCode) comment=\($0.errorComment ?? "none")"
        }.joined(separator: "\n") ?? "none"
        let access = item?.accessLog()?.events.map {
            "bytes=\($0.numberOfBytesTransferred) stalls=\($0.numberOfStalls) bitrate=\($0.observedBitrate)"
        }.joined(separator: "\n") ?? "none"
        let safeURLSummary = url.map { resolved in
            "\(resolved.scheme ?? "https")://\(resolved.host ?? "")/.../\(resolved.lastPathComponent)"
        } ?? "unresolved"
        let diagnostic = "ASMR18Fans HLS\nURL=\(safeURLSummary)"
            + "\nruntime=\(ProcessInfo.processInfo.operatingSystemVersionString)\n"
            + snapshots.joined(separator: "\n")
            + "\nitemError=\(String(describing: item?.error))\nplayerError=\(String(describing: player.error))"
            + "\nserviceError=\(service.error ?? "none")\nerrorLog:\n\(errors)\naccessLog:\n\(access)"
        print(diagnostic)
        let attachment = XCTAttachment(string: diagnostic)
        attachment.name = "ASMR18Fans native chapter playback"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}

private struct Asmr18PlaybackFailure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}
