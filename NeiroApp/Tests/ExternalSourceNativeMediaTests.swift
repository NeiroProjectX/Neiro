import AVKit
import Foundation
import UIKit
import XCTest
@testable import Neiro

/// 真实站点、真实 AVPlayerItem 与生产播放服务；网络和解码失败都必须使测试失败。
/// 用例依赖外网，默认的离线车道跳过；设置 NEIRO_LIVE_SOURCE_MEDIA=1 后才实际执行。
@MainActor
final class ExternalSourceNativeMediaTests: XCTestCase {
    /// 真实站点烟测的离线守卫：跳过的只是执行，不改变任何断言内容。
    private func requireLiveSourceNetwork() throws {
        guard ProcessInfo.processInfo.environment["NEIRO_LIVE_SOURCE_MEDIA"] == "1" else {
            throw XCTSkip("真实站点原生播放烟测需要可访问外网，设置 NEIRO_LIVE_SOURCE_MEDIA=1 后执行")
        }
    }

    func testJapaneseASMRHLSPlaysAndResumesThroughAudioPlayerService() async throws {
        try requireLiveSourceNetwork()
        try await verifyPlayback(
            name: "JapaneseASMR HLS",
            mediaAddress: "https://v.weeab0o.xyz/RJ01726738.m3u8",
            provider: JapaneseAsmrSourceProvider(), workKey: "post:151342",
            trackKey: "post:151342/audio:main")
    }

    func testASMRHentaiOpusPlaysAndResumesThroughAudioPlayerService() async throws {
        try requireLiveSourceNetwork()
        try await verifyPlayback(
            name: "ASMRHentai Ogg Opus",
            mediaAddress: "https://newapi.asmrhentai.net/storage/RJ245055/a_x3n.opus",
            provider: AsmrHentaiSourceProvider(), workKey: "RJ245055", trackKey: "a_x3n")
    }

    private func verifyPlayback(name: String, mediaAddress: String, provider: any ExternalSourceProvider,
                                workKey: String, trackKey: String) async throws {
        let url = try XCTUnwrap(URL(string: mediaAddress))
        let page = try await provider.browse(page: 1, pageSize: 60)
        XCTAssertFalse(page.items.isEmpty, "真实来源列表必须可以解析")
        XCTAssertGreaterThan(page.totalPages, 0)
        let workRef = SourceWorkRef(descriptor: provider.descriptor, rawWorkKey: workKey)
        let work = try await provider.fetchWork(ref: workRef).withLocalID(ExternalWorkIDAllocator.firstID)
        let nodes = try await provider.fetchTracks(ref: workRef)
        let node = try XCTUnwrap(nodes.flatMap { $0.flattenAudio() }.first {
            $0.sourceTrackMount?.rawTrackKey == trackKey
        })
        let mount = try XCTUnwrap(work.sourceMount)
        XCTAssertNotNil(mount.coverURL)
        XCTAssertFalse(work.externalMetadata?.genres.isEmpty ?? true, "真实详情标签必须到达展示模型")
        let track = try XCTUnwrap(AudioTrack.external(
            from: node, work: work, mount: mount, capabilities: provider.descriptor.capabilities,
            workTitle: work.title, sourceTrackRef: SourceTrackRef(work: workRef, rawTrackKey: trackKey)))
        let reference = try XCTUnwrap(track.validatedSourceTrackRef)
        var resolvedReferences: [SourceTrackRef] = []
        let player = AVQueuePlayer()
        player.isMuted = true
        let service = AudioPlayerService(player: player, systemIntegrationEnabled: false,
                                         externalMediaResolver: { requested in
            resolvedReferences.append(requested)
            return try await provider.resolveMedia(track: requested)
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
        var snapshots: [String] = []
        defer {
            snapshots.append(snapshot(player: player, service: service, phase: "finished"))
            record(name: name, url: url, item: attachedItem, player: player, service: service,
                   host: host, snapshots: snapshots)
            service.stopPlayback()
            attachedItem?.cancelPendingSeeks()
            attachedItem?.asset.cancelLoading()
            host.player = nil
            window.isHidden = true
            window.rootViewController = nil
            previousKeyWindow?.makeKey()
            XCTAssertNil(player.currentItem, "关闭烟测必须释放原生媒体")
            XCTAssertNil(service.currentTrack)
            XCTAssertTrue(service.queue.isEmpty)
            XCTAssertFalse(service.isPlaying)
        }

        XCTAssertTrue(host.view.window === window, "原生播放器必须挂在可见宿主中")
        service.playQueue([track])
        let resolution = try XCTUnwrap(service.externalMediaResolutionTask)
        await resolution.value
        let item = try XCTUnwrap(player.currentItem, service.error ?? "生产服务没有安装原生媒体")
        attachedItem = item
        item.preferredForwardBufferDuration = 1
        XCTAssertEqual((item.asset as? AVURLAsset)?.url, url, "烟测必须直接读取真实站点媒体")
        XCTAssertEqual(service.currentTrack?.streamUrl, mediaAddress)
        snapshots.append(snapshot(player: player, service: service, phase: "installed"))

        let deadline = ProcessInfo.processInfo.systemUptime + 30
        try await waitForProgress(item: item, player: player, service: service, seconds: 0.2, deadline: deadline)
        snapshots.append(snapshot(player: player, service: service, phase: "advanced"))
        service.pause()
        let pausedAt = player.currentTime().seconds
        XCTAssertEqual(player.rate, 0)
        XCTAssertFalse(service.isPlaying)
        snapshots.append(snapshot(player: player, service: service, phase: "paused"))
        service.play()
        try await waitForProgress(item: item, player: player, service: service,
                                  seconds: pausedAt + 0.2, deadline: deadline)
        snapshots.append(snapshot(player: player, service: service, phase: "resumed"))
        XCTAssertTrue(player.currentItem === item, "普通暂停恢复应保留同一个真实播放项")
        XCTAssertEqual(resolvedReferences, [reference])
    }

    private func waitForProgress(item: AVPlayerItem, player: AVQueuePlayer, service: AudioPlayerService,
                                 seconds: Double, deadline: TimeInterval) async throws {
        while true {
            // 原始 AVError 必须透传给 XCTest，不能用网络可达或服务端 206 代替解码成功。
            if let error = item.error ?? player.error { throw error }
            if let error = service.error { throw NativeMediaSmokeFailure(message: error) }
            guard item.status != .failed else {
                throw NativeMediaSmokeFailure(message: "AVPlayerItem failed without an AVError")
            }
            let actual = player.currentTime().seconds
            if item.status == .readyToPlay, actual.isFinite, actual >= seconds,
               player.timeControlStatus == .playing, service.isPlaying { return }
            guard ProcessInfo.processInfo.systemUptime < deadline else {
                throw NativeMediaSmokeFailure(message: "Native playback did not reach \(seconds) seconds within 30 seconds")
            }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    private func snapshot(player: AVQueuePlayer, service: AudioPlayerService, phase: String) -> String {
        let item = player.currentItem
        return "\(phase): itemStatus=\(item?.status.rawValue ?? -1) time=\(player.currentTime().seconds) "
            + "rate=\(player.rate) timeControl=\(player.timeControlStatus.rawValue) "
            + "waiting=\(player.reasonForWaitingToPlay?.rawValue ?? "none") servicePlaying=\(service.isPlaying)"
    }

    private func record(name: String, url: URL, item: AVPlayerItem?, player: AVQueuePlayer,
                        service: AudioPlayerService, host: AVPlayerViewController, snapshots: [String]) {
        #if targetEnvironment(simulator)
        let environment = "iOS Simulator"
        #else
        let environment = "iOS device"
        #endif
        let errors = item?.errorLog()?.events.map {
            "domain=\($0.errorDomain) code=\($0.errorStatusCode) comment=\($0.errorComment ?? "none")"
        }.joined(separator: "\n") ?? "none"
        let access = item?.accessLog()?.events.map {
            "bytes=\($0.numberOfBytesTransferred) stalls=\($0.numberOfStalls) bitrate=\($0.observedBitrate)"
        }.joined(separator: "\n") ?? "none"
        let diagnostics = "\(name)\nURL=\(url.absoluteString)\nenvironment=\(environment)"
            + "\nruntime=\(ProcessInfo.processInfo.operatingSystemVersionString)"
            + "\nhostVisible=\(host.viewIfLoaded?.window != nil)\n" + snapshots.joined(separator: "\n")
            + "\nitemError=\(describe(item?.error))\nplayerError=\(describe(player.error))"
            + "\nserviceError=\(service.error ?? "none")\nerrorLog:\n\(errors)\naccessLog:\n\(access)"
        print("External source native media diagnostic:\n\(diagnostics)")
        let attachment = XCTAttachment(string: diagnostics)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func describe(_ error: Error?) -> String {
        guard let error else { return "none" }
        let value = error as NSError
        return "domain=\(value.domain) code=\(value.code) description=\(value.localizedDescription) userInfo=\(value.userInfo)"
    }
}

private struct NativeMediaSmokeFailure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}
