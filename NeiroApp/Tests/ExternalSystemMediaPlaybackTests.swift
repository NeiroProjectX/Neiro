import AVKit
import MediaPlayer
import UIKit
import XCTest
@testable import Neiro

@MainActor
final class ExternalSystemMediaPlaybackTests: XCTestCase {
    func testPrimaryAndExternalAudioShareRemotePlaybackAndPositionCommands() async throws {
        for external in [false, true] {
            try await withAudioPlayer { service, player, _, url in
                let track = try self.track(url: url, external: external)
                let session = try XCTUnwrap(service.systemNowPlayingSession?.session)
                service.playQueue([track])
                try await self.waitUntil("音频没有成为系统媒体会话", service: service, player: player) {
                    service.isPlaying && session.isActive && player.currentTime().seconds >= 0.2
                }
                let commands = session.remoteCommandCenter
                XCTAssertTrue(commands.playCommand.isEnabled)
                XCTAssertTrue(commands.pauseCommand.isEnabled)
                XCTAssertTrue(commands.skipForwardCommand.isEnabled)
                XCTAssertTrue(commands.skipBackwardCommand.isEnabled)
                XCTAssertTrue(commands.changePlaybackPositionCommand.isEnabled)
                XCTAssertEqual(commands.skipForwardCommand.preferredIntervals, [15])
                XCTAssertEqual(commands.skipBackwardCommand.preferredIntervals, [15])
                XCTAssertEqual(session.nowPlayingInfoCenter.nowPlayingInfo?[MPMediaItemPropertyArtist] as? String,
                               external ? "ASMRMOON.COM" : "")

                XCTAssertEqual(service.dispatchSystemRemoteCommand(.pause), .success)
                XCTAssertEqual(player.rate, 0)
                try self.assertNowPlaying(session, title: track.title, rate: 0, seconds: player.currentTime().seconds)
                for (command, expected) in [
                    (SystemRemotePlaybackCommand.changePosition(20), 20.0),
                    (.skipForward, 35.0),
                    (.skipBackward, 20.0)
                ] {
                    XCTAssertEqual(service.dispatchSystemRemoteCommand(command), .success)
                    try await self.waitUntil("系统定位命令未到达真实播放器", service: service, player: player) {
                        abs(player.currentTime().seconds - expected) < 0.05
                    }
                    try self.assertNowPlaying(session, title: track.title, rate: 0, seconds: expected)
                }
                let item = player.currentItem
                XCTAssertEqual(service.dispatchSystemRemoteCommand(.play), .success)
                try await self.waitUntil("锁屏恢复命令没有继续播放", service: service, player: player) {
                    service.isPlaying && player.currentTime().seconds >= 20.2
                }
                XCTAssertTrue(player.currentItem === item)
                try self.assertNowPlaying(session, title: track.title, rate: 1, seconds: player.currentTime().seconds)
                service.stopPlayback()
                XCTAssertNil(session.nowPlayingInfoCenter.nowPlayingInfo)
                XCTAssertFalse(commands.playCommand.isEnabled)
                XCTAssertFalse(commands.changePlaybackPositionCommand.isEnabled)
            }
        }
    }

    func testExternalAudioUsesDisguisedNowPlayingMetadataWhenEnabled() async throws {
        let defaults = UserDefaults.standard
        let disguiseKey = AudioPlayerService.lockScreenDisguiseStorageKey
        let titleKey = "neiro.privacy.disguiseTitle"
        let artistKey = "neiro.privacy.disguiseArtist"
        let albumKey = "neiro.privacy.disguiseAlbum"
        let originalDisguise = defaults.object(forKey: disguiseKey)
        let originalTitle = defaults.object(forKey: titleKey)
        let originalArtist = defaults.object(forKey: artistKey)
        let originalAlbum = defaults.object(forKey: albumKey)
        defer {
            if let originalDisguise { defaults.set(originalDisguise, forKey: disguiseKey) }
            else { defaults.removeObject(forKey: disguiseKey) }
            if let originalTitle { defaults.set(originalTitle, forKey: titleKey) }
            else { defaults.removeObject(forKey: titleKey) }
            if let originalArtist { defaults.set(originalArtist, forKey: artistKey) }
            else { defaults.removeObject(forKey: artistKey) }
            if let originalAlbum { defaults.set(originalAlbum, forKey: albumKey) }
            else { defaults.removeObject(forKey: albumKey) }
        }
        defaults.set(true, forKey: disguiseKey)
        defaults.set("Private audio", forKey: titleKey)
        defaults.set("Neiro test", forKey: artistKey)
        defaults.set("Private album", forKey: albumKey)

        try await withAudioPlayer { service, player, _, url in
            service.setLockScreenDisguised(true)
            let track = try self.track(url: url, external: true)
            let session = try XCTUnwrap(service.systemNowPlayingSession?.session)
            service.playQueue([track])
            try await self.waitUntil("外源伪装音频未成为系统媒体会话", service: service, player: player) {
                service.isPlaying && session.isActive && player.currentTime().seconds >= 0.2
            }

            let info = try XCTUnwrap(session.nowPlayingInfoCenter.nowPlayingInfo)
            XCTAssertEqual(info[MPMediaItemPropertyTitle] as? String, "Private audio")
            XCTAssertEqual(info[MPMediaItemPropertyArtist] as? String, "Neiro test")
            XCTAssertEqual(info[MPMediaItemPropertyAlbumTitle] as? String, "Private album")
            XCTAssertTrue(info[MPMediaItemPropertyArtwork] is MPMediaItemArtwork)
        }
    }

    func testExternalAudioReclaimsItsSessionAfterAnotherPlayerTakesControl() async throws {
        try await withAudioPlayer { service, player, host, url in
            let track = try self.track(url: url, external: true)
            let session = try XCTUnwrap(service.systemNowPlayingSession?.session)
            service.playQueue([track])
            try await self.waitUntil("外源音频未取得系统控制权", service: service, player: player) {
                service.isPlaying && session.isActive && player.currentTime().seconds >= 0.2
            }
            service.pause()

            // AVKit 可以选择不接管纯音频；用公开 API 明确制造真实的会话竞争。
            // 竞争者只使用 AVPlayerLayer，避免为已由 AVKit 管理的 player 重复绑定第二个 session。
            let competitor = AVPlayer(url: url)
            let competingSession = MPNowPlayingSession(players: [competitor])
            competingSession.automaticallyPublishesNowPlayingInfo = false
            competingSession.nowPlayingInfoCenter.nowPlayingInfo = [
                MPMediaItemPropertyTitle: "Competing player",
                MPNowPlayingInfoPropertyPlaybackRate: NSNumber(value: 1.0)
            ]
            let competingLayer = AVPlayerLayer(player: competitor)
            host.view.layer.addSublayer(competingLayer)
            competingLayer.frame = host.view.bounds
            let stopCompetingPlayback: @MainActor () -> Void = {
                competitor.pause()
                competitor.currentItem?.asset.cancelLoading()
                competitor.replaceCurrentItem(with: nil)
                competingSession.nowPlayingInfoCenter.nowPlayingInfo = nil
                competingLayer.player = nil
                competingLayer.removeFromSuperlayer()
            }
            defer { stopCompetingPlayback() }
            competitor.play()
            try await self.waitUntil("竞争播放器未就绪", service: service, player: competitor) {
                competitor.currentTime().seconds >= 0.2 && competingSession.canBecomeActive
            }
            let activated = await competingSession.becomeActiveIfPossible()
            XCTAssertTrue(activated, "系统必须实际授予竞争会话控制权")
            try await self.waitUntil("原音频会话没有失去控制权", service: service, player: competitor) {
                competingSession.isActive && !session.isActive
            }
            XCTAssertFalse(service.wantsToPlay, "暂停的音频不得抢回其他播放器的控制权")
            stopCompetingPlayback()
            XCTAssertNil(competitor.currentItem)

            XCTAssertEqual(service.dispatchSystemRemoteCommand(.play), .success)
            try await self.waitUntil("竞争播放器停止后音频没有重新取得系统控制权", service: service, player: player) {
                service.isPlaying && session.isActive
            }
            XCTAssertFalse(competingSession.isActive)
            XCTAssertTrue(service.systemNowPlayingSession?.session === session)
            XCTAssertTrue(session.remoteCommandCenter.playCommand.isEnabled)
            XCTAssertTrue(session.remoteCommandCenter.pauseCommand.isEnabled)
            XCTAssertTrue(session.remoteCommandCenter.skipForwardCommand.isEnabled)
            XCTAssertTrue(session.remoteCommandCenter.skipBackwardCommand.isEnabled)
            XCTAssertTrue(session.remoteCommandCenter.changePlaybackPositionCommand.isEnabled)
            try self.assertNowPlaying(session, title: track.title, rate: 1, seconds: player.currentTime().seconds)
        }
    }

    private func assertNowPlaying(_ session: MPNowPlayingSession, title: String, rate: Double,
                                  seconds: Double, file: StaticString = #filePath, line: UInt = #line) throws {
        let info = try XCTUnwrap(session.nowPlayingInfoCenter.nowPlayingInfo, file: file, line: line)
        XCTAssertEqual(info[MPMediaItemPropertyTitle] as? String, title, file: file, line: line)
        let rawRate = info[MPNowPlayingInfoPropertyPlaybackRate]
        let publishedRate = rawRate as? NSNumber
        let rateType = rawRate.map { String(reflecting: type(of: $0)) } ?? "missing"
        let diagnostic = "rateType=\(rateType) rawRate=\(String(describing: rawRate)) "
            + "expected=\(rate) active=\(session.isActive) "
            + "centerPlaybackState(macOS-only)=\(session.nowPlayingInfoCenter.playbackState.rawValue) info=\(info)"
        if publishedRate?.doubleValue != rate {
            print("Now Playing rate diagnostic: \(diagnostic)")
            let attachment = XCTAttachment(string: diagnostic)
            attachment.name = "Now Playing numeric contract"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        // 缺失 key 或非数值仍明确失败，不能把 nil 解释成暂停。
        let presentRate = try XCTUnwrap(rawRate, diagnostic, file: file, line: line)
        let value = try XCTUnwrap(presentRate as? NSNumber, diagnostic, file: file, line: line)
        XCTAssertEqual(value.doubleValue, rate, diagnostic, file: file, line: line)
        let elapsed = try XCTUnwrap(info[MPNowPlayingInfoPropertyElapsedPlaybackTime] as? Double, file: file, line: line)
        XCTAssertEqual(elapsed, seconds, accuracy: 0.6, file: file, line: line)
    }

    private func withAudioPlayer(
        _ body: (AudioPlayerService, AVQueuePlayer, UIViewController, URL) async throws -> Void
    ) async throws {
        let url = try silentAudioFixture()
        let audioSession = AVAudioSession.sharedInstance()
        let originalCategory = audioSession.category
        let originalMode = audioSession.mode
        let originalOptions = audioSession.categoryOptions
        addTeardownBlock {
            try audioSession.setActive(false, options: .notifyOthersOnDeactivation)
            try audioSession.setCategory(originalCategory, mode: originalMode, options: originalOptions)
        }
        let player = AVQueuePlayer()
        let service = AudioPlayerService(player: player, effectTrackLoader: { _ in
            .unsupported("本地夹具只验证系统媒体控制")
        })
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive })
        let previousKeyWindow = scene.windows.first { $0.isKeyWindow }
        let host = UIViewController()
        let layer = AVPlayerLayer(player: player)
        host.loadViewIfNeeded()
        host.view.layer.addSublayer(layer)
        let window = UIWindow(windowScene: scene)
        window.frame = scene.coordinateSpace.bounds
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.layoutIfNeeded()
        layer.frame = host.view.bounds
        do {
            try await body(service, player, host, url)
            await close(service: service, player: player, host: host, window: window, layer: layer,
                        previousKeyWindow: previousKeyWindow)
        } catch {
            await close(service: service, player: player, host: host, window: window, layer: layer,
                        previousKeyWindow: previousKeyWindow)
            throw error
        }
    }

    private func close(service: AudioPlayerService, player: AVQueuePlayer, host: UIViewController,
                       window: UIWindow, layer: AVPlayerLayer, previousKeyWindow: UIWindow?) async {
        if let preview = host.presentedViewController as? NativeVideoPreviewController { preview.tearDown() }
        if host.presentedViewController != nil {
            await withCheckedContinuation { continuation in host.dismiss(animated: false) { continuation.resume() } }
        }
        let item = player.currentItem
        service.stopPlayback()
        item?.asset.cancelLoading()
        layer.player = nil
        layer.removeFromSuperlayer()
        window.isHidden = true
        window.rootViewController = nil
        previousKeyWindow?.makeKey()
    }

    private func track(url: URL, external: Bool) throws -> AudioTrack {
        let mount = external ? SourceMountIdentity(providerID: ExternalSourceID.alistProvider,
            instanceID: ExternalSourceID.alistMoonInstance,
            rawWorkKey: "work", catalogRJ: nil, sourcePageURL: nil, coverURL: nil) : nil
        let route: AudioMediaRoute = external
            ? .external(ExternalMediaRoute(headers: [:], userAgent: ExternalSourceRequestFactory.userAgent,
                supportsByteRangeCache: false, supportsAudioEffects: false, requiresPerPlaybackResolution: false))
            : .asmrOne
        return AudioTrack(id: external ? "external-track" : "primary-track", title: external ? "External audio" : "Primary audio",
                          streamUrl: url.absoluteString, duration: 60, workId: external ? 1_000_000_000 : 42,
                          sourceMount: mount, mediaRoute: route)
    }

    private func silentAudioFixture() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("Neiro-SystemMedia-\(UUID().uuidString).wav")
        addTeardownBlock { try FileManager.default.removeItem(at: url) }
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 8_000, channels: 1))
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 480_000))
        buffer.frameLength = buffer.frameCapacity
        let samples = try XCTUnwrap(buffer.floatChannelData)
        samples[0].initialize(repeating: 0, count: Int(buffer.frameLength))
        try file.write(from: buffer)
        return url
    }

    private func waitUntil(_ message: String, service: AudioPlayerService, player: AVPlayer,
                           condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(8))
        while !condition(), ContinuousClock.now < deadline {
            if let error = player.currentItem?.error ?? player.error { throw error }
            try await Task.sleep(for: .milliseconds(25))
        }
        guard condition() else {
            let session = service.systemNowPlayingSession?.session
            let detail = "\(message): runtime=\(ProcessInfo.processInfo.operatingSystemVersionString) "
                + "status=\(player.currentItem?.status.rawValue ?? -1) rate=\(player.rate) time=\(player.currentTime().seconds) "
                + "sessionActive=\(session?.isActive ?? false) canActivate=\(session?.canBecomeActive ?? false) "
                + "wantsToPlay=\(service.wantsToPlay) serviceError=\(service.error ?? "none")"
            let attachment = XCTAttachment(string: detail)
            attachment.name = "System media ownership"
            attachment.lifetime = .keepAlways
            add(attachment)
            XCTFail(detail)
            throw NSError(domain: "NeiroSystemMediaTests", code: 1, userInfo: [NSLocalizedDescriptionKey: detail])
        }
    }
}
