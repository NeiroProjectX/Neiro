import AVFoundation
import XCTest
import UIKit
@testable import Neiro

@MainActor
final class VideoAudioOnlyAndOrientationTests: XCTestCase {
    func testAspectPolicyDetectsLandscapeRotatedPortraitAndFallback() {
        XCTAssertTrue(NeiroVideoAspectPolicy.prefersLandscape(
            naturalSize: CGSize(width: 1920, height: 1080),
            preferredTransform: .identity
        ))
        XCTAssertFalse(NeiroVideoAspectPolicy.prefersLandscape(
            naturalSize: CGSize(width: 1080, height: 1920),
            preferredTransform: .identity
        ))
        XCTAssertFalse(NeiroVideoAspectPolicy.prefersLandscape(
            naturalSize: CGSize(width: 320, height: 180),
            preferredTransform: CGAffineTransform(rotationAngle: .pi / 2)
        ))
        XCTAssertTrue(NeiroVideoAspectPolicy.prefersLandscape(
            naturalSize: CGSize(width: 1080, height: 1080),
            preferredTransform: .identity
        ))
        XCTAssertTrue(NeiroVideoAspectPolicy.prefersLandscape(
            naturalSize: .zero,
            preferredTransform: .identity
        ))
    }

    func testOrientationControllerUnlocksOnlyWhileFullscreenTokenIsActive() {
        guard UIDevice.current.userInterfaceIdiom != .pad else { return }
        let controller = InterfaceOrientationController.shared
        let first = UUID()
        let second = UUID()
        defer {
            controller.endFullscreenVideo(token: first)
            controller.endFullscreenVideo(token: second)
        }

        XCTAssertFalse(controller.isFullscreenVideoActive)
        XCTAssertEqual(controller.supportedInterfaceOrientations, .portrait)

        controller.beginFullscreenVideo(token: first, preferredLandscape: true)
        XCTAssertTrue(controller.isFullscreenVideoActive)
        XCTAssertEqual(controller.supportedInterfaceOrientations, [.landscapeLeft, .landscapeRight])

        controller.setFullscreenOrientation(landscape: false)
        XCTAssertEqual(controller.supportedInterfaceOrientations, .portrait)

        controller.setFullscreenOrientation(landscape: true)
        XCTAssertEqual(controller.supportedInterfaceOrientations, [.landscapeLeft, .landscapeRight])

        controller.beginFullscreenVideo(token: second, preferredLandscape: false)
        controller.endFullscreenVideo(token: first)
        XCTAssertTrue(controller.isFullscreenVideoActive)
        XCTAssertEqual(controller.supportedInterfaceOrientations, .portrait)

        controller.endFullscreenVideo(token: second)
        XCTAssertFalse(controller.isFullscreenVideoActive)
        XCTAssertEqual(controller.supportedInterfaceOrientations, .portrait)
    }

    func testOrientationControllerSmoothTransitionReleasesMaskUntilFinished() {
        guard UIDevice.current.userInterfaceIdiom != .pad else { return }
        let controller = InterfaceOrientationController.shared
        let token = UUID()
        defer { controller.endFullscreenVideo(token: token) }

        controller.beginFullscreenVideo(token: token, preferredLandscape: false)
        XCTAssertEqual(controller.supportedInterfaceOrientations, .portrait)

        // 两阶段旋转起步时同时放行竖屏与横屏，防止尚未动画前提前踢出当前方向造成硬切。
        controller.requestSmoothFullscreenOrientation(landscape: true)
        XCTAssertEqual(controller.supportedInterfaceOrientations, [.portrait, .landscapeLeft, .landscapeRight])

        controller.finishOrientationTransition()
        XCTAssertEqual(controller.supportedInterfaceOrientations, [.landscapeLeft, .landscapeRight])

        controller.requestSmoothFullscreenOrientation(landscape: false)
        XCTAssertEqual(controller.supportedInterfaceOrientations, [.portrait, .landscapeLeft, .landscapeRight])

        controller.finishOrientationTransition()
        XCTAssertEqual(controller.supportedInterfaceOrientations, .portrait)
    }

    func testFullscreenEpisodeMenuSizePolicyStaysCompactAcrossOrientations() {
        let policy = NeiroMenuSizePolicy.fullscreenEpisodes

        // 竖屏可用区内：宽约 70%（<=260pt）、高约 42%（<=280pt）
        let portraitAvail = CGSize(width: 369, height: 760)
        XCTAssertEqual(policy.resolveMaximumWidth(available: portraitAvail), 258.3, accuracy: 0.5)
        XCTAssertEqual(policy.resolveMaximumHeight(available: portraitAvail, placementMaxHeight: 680), 280, accuracy: 0.5)

        // 横屏可用区内：宽约 38%（<=270pt）、高约 68%（<=220pt）
        let landscapeAvail = CGSize(width: 710, height: 348)
        XCTAssertEqual(policy.resolveMaximumWidth(available: landscapeAvail), 269.8, accuracy: 0.5)
        XCTAssertEqual(policy.resolveMaximumHeight(available: landscapeAvail, placementMaxHeight: 280), 220, accuracy: 0.5)
    }

    func testPrimaryVideoNodeBuildsAudioOnlyTrackWithEffectsBypassed() throws {
        let node = try TrackNode(type: .video, title: "bonus_part1.mp4", hash: "100/part1", duration: 6900)
        let baseURL = try XCTUnwrap(URL(string: "https://api.asmr.one"))
        XCTAssertNil(AudioTrack(from: node, workId: 100, baseURL: baseURL, artworkUrl: nil))

        let track = try XCTUnwrap(AudioTrack(
            from: node,
            workId: 100,
            baseURL: baseURL,
            artworkUrl: "https://api.asmr.one/cover.jpg",
            allowsPlayableVideo: true
        ))
        XCTAssertTrue(track.isVideoAudioTrack)
        XCTAssertFalse(track.supportsAudioEffectsPlayback)
        XCTAssertEqual(track.streamUrl, "https://api.asmr.one/api/media/stream/100/part1")
    }

    func testExternalVideoNodeAudioOnlyResolvesProgressiveVideoWithoutAudioEffects() throws {
        let mount = SourceMountIdentity(
            providerID: ExternalSourceID.alistProvider,
            instanceID: ExternalSourceID.alistMoonInstance,
            rawWorkKey: "dir/work",
            catalogRJ: nil,
            sourcePageURL: nil,
            coverURL: nil
        )
        let work = try Work(
            id: 1_000_000_123,
            title: "261018_part1",
            sourceId: nil,
            sourceType: "dlsite",
            sourceUrl: "https://toumei.example.test/work",
            duration: 6900,
            otherLanguageEditions: nil,
            sourceMount: mount
        )
        var capabilities = SourceCapabilities.readOnlyExternal
        capabilities.supportsAudioEffects = true
        capabilities.supportsByteRangeCache = true
        let descriptor = ExternalSourceDescriptor(
            providerID: ExternalSourceID.alistProvider,
            instanceID: ExternalSourceID.alistMoonInstance,
            displayName: "TOUMEI",
            badgeName: "TOUMEI",
            baseURL: try XCTUnwrap(URL(string: "https://toumei.example.test")),
            capabilities: capabilities
        )
        let node = try TrackNode(
            type: .video,
            title: "261018_part1.mp4",
            hash: "dir/work/part1.mp4",
            duration: 6900,
            sourceTrackMount: SourceTrackMount(rawTrackKey: "dir/work/part1.mp4")
        )
        let ref = SourceTrackRef(
            work: SourceWorkRef(descriptor: descriptor, rawWorkKey: "dir/work"),
            rawTrackKey: "dir/work/part1.mp4"
        )

        XCTAssertNil(AudioTrack.external(
            from: node, work: work, mount: mount, capabilities: capabilities,
            workTitle: work.title, sourceTrackRef: ref
        ))

        let pending = try XCTUnwrap(AudioTrack.external(
            from: node, work: work, mount: mount, capabilities: capabilities,
            workTitle: work.title, sourceTrackRef: ref, allowsPlayableVideo: true
        ))
        XCTAssertTrue(pending.isVideoAudioTrack)
        XCTAssertFalse(pending.supportsAudioEffectsPlayback)

        let resolvedMedia = ResolvedExternalMedia(
            url: try XCTUnwrap(URL(string: "https://cdn.example.test/part1.mp4")),
            headers: ["Referer": "https://toumei.example.test/"],
            userAgent: "Neiro/Test",
            kind: .progressiveVideo,
            supportsByteRangeCache: true,
            supportsAudioEffects: true,
            expiresAt: nil
        )
        let resolved = try pending.resolvingExternalMedia(resolvedMedia)
        XCTAssertTrue(resolved.isVideoAudioTrack)
        XCTAssertFalse(resolved.mediaRoute.supportsByteRangeCache)
        XCTAssertFalse(resolved.supportsAudioEffectsPlayback)
        XCTAssertEqual(resolved.streamUrl, "https://cdn.example.test/part1.mp4")
    }

    func testStandbySnapshotRoundTripsVideoAudioTrackFlag() throws {
        let snapshot = StandbyTrackSnapshot(
            id: "v-1",
            title: "part1.mp4",
            streamUrl: "https://cdn.example.test/part1.mp4",
            artist: "Circle",
            album: "Work",
            artworkUrl: nil,
            duration: 120,
            workId: 42,
            sourceId: nil,
            hash: "42/part1",
            position: 13,
            lyricUrl: nil,
            sourcePath: nil,
            sourceMount: nil,
            isExternal: false,
            sourceTrackRef: nil,
            subtitleContext: nil,
            voiceActors: nil,
            isLocal: false,
            isSelfHosted: false,
            isVideoAudioTrack: true
        )
        let data = try JSONEncoder().encode(snapshot)
        let decoded = try JSONDecoder().decode(StandbyTrackSnapshot.self, from: data)
        let track = decoded.toAudioTrack()
        XCTAssertTrue(track.isVideoAudioTrack)
        XCTAssertFalse(track.supportsAudioEffectsPlayback)
    }

    func testFilePlaybackIdentityMatchesPlayingVideoAudioTrack() throws {
        let node = try TrackNode(type: .video, title: "movie.mp4", hash: "7/movie")
        let playing = AudioTrack(
            id: "7-7/movie",
            title: "movie.mp4",
            streamUrl: "https://api.asmr.one/api/media/stream/7/movie",
            hash: "7/movie",
            mediaRoute: .asmrOne,
            isVideoAudioTrack: true
        )
        XCTAssertTrue(FilePlaybackIdentity.matches(node, current: playing))
    }

    func testVideoTimeFormattingProducesCompactClockAndExactRates() {
        XCTAssertEqual(VideoTimeFormatting.string(for: 13), "0:13")
        XCTAssertEqual(VideoTimeFormatting.string(for: 6900), "1:55:00")
        XCTAssertEqual(VideoTimeFormatting.rateLabel(0.75), "0.75x")
        XCTAssertEqual(VideoTimeFormatting.rateLabel(1.0), "1.0x")
        XCTAssertEqual(VideoTimeFormatting.rateLabel(1.25), "1.25x")
        XCTAssertEqual(VideoTimeFormatting.rateLabel(1.5), "1.5x")
        XCTAssertEqual(VideoTimeFormatting.rateLabel(2.0), "2.0x")
    }

    func testVideoBufferPolicyTracksCurrentSegmentAndIgnoresStaleRanges() {
        let stale = CMTimeRange(
            start: CMTime(seconds: 0, preferredTimescale: 1),
            duration: CMTime(seconds: 40, preferredTimescale: 1)
        )
        let active = CMTimeRange(
            start: CMTime(seconds: 1200, preferredTimescale: 1),
            duration: CMTime(seconds: 300, preferredTimescale: 1)
        )
        let progress = NeiroVideoBufferPolicy.bufferedProgress(
            for: [stale, active],
            currentTime: 1250,
            duration: 3000
        )
        XCTAssertEqual(progress, 0.5, accuracy: 0.001)

        XCTAssertEqual(NeiroVideoBufferPolicy.bufferedProgress(
            for: [stale],
            currentTime: 1250,
            duration: 3000
        ), 0)

        XCTAssertEqual(NeiroVideoBufferPolicy.bufferedProgress(
            for: [active],
            currentTime: 1180,
            duration: 3000
        ), 0.5, accuracy: 0.001)

        XCTAssertEqual(NeiroVideoBufferPolicy.bufferedProgress(
            for: [active],
            currentTime: 100,
            duration: 0
        ), 0)
    }

    func testPinchZoomDecisionSwitchesAspectFillWithHysteresis() {
        XCTAssertNil(NeiroVideoAspectPolicy.aspectFillDecision(currentFill: false, pinchScale: 1.05))
        XCTAssertEqual(NeiroVideoAspectPolicy.aspectFillDecision(currentFill: false, pinchScale: 1.12), true)
        XCTAssertNil(NeiroVideoAspectPolicy.aspectFillDecision(currentFill: true, pinchScale: 1.25))
        XCTAssertNil(NeiroVideoAspectPolicy.aspectFillDecision(currentFill: true, pinchScale: 0.92))
        XCTAssertEqual(NeiroVideoAspectPolicy.aspectFillDecision(currentFill: true, pinchScale: 0.88), false)
        XCTAssertNil(NeiroVideoAspectPolicy.aspectFillDecision(currentFill: false, pinchScale: 0.70))
        XCTAssertNil(NeiroVideoAspectPolicy.aspectFillDecision(currentFill: false, pinchScale: .nan))
        XCTAssertNil(NeiroVideoAspectPolicy.aspectFillDecision(currentFill: false, pinchScale: 0))
    }

    func testSpeedBoostStateMachineHandlesHoldSlideUpHysteresisAndUnlock() {
        var boost = VideoSpeedBoostState.inactive
        XCTAssertFalse(boost.isActive)

        boost.beginHold()
        XCTAssertEqual(boost, .holding(armingLock: false))
        XCTAssertFalse(boost.updateHoldDrag(deltaY: -20))
        XCTAssertTrue(boost.updateHoldDrag(deltaY: -42))
        XCTAssertTrue(boost.isArmingLock)

        // 仍在迟滞回退区 (-42 < deltaY <= -24) 内保持预备态
        XCTAssertFalse(boost.updateHoldDrag(deltaY: -30))
        XCTAssertTrue(boost.isArmingLock)

        // 滑回迟滞区间下方取消预备态
        XCTAssertTrue(boost.updateHoldDrag(deltaY: -20))
        XCTAssertFalse(boost.isArmingLock)
        XCTAssertFalse(boost.endHold())
        XCTAssertEqual(boost, .inactive)

        // 重新长按并上滑锁定
        boost.beginHold()
        XCTAssertTrue(boost.updateHoldDrag(deltaY: -50))
        XCTAssertTrue(boost.endHold())
        XCTAssertEqual(boost, .locked)
        XCTAssertTrue(boost.isLocked)

        boost.unlock()
        XCTAssertEqual(boost, .inactive)
    }

    func testLockedZoomStatePreservesFocalCornerAndClampsPanAndBounds() {
        let viewport = CGSize(width: 400, height: 800)
        var zoom = NeiroVideoZoomState()
        XCTAssertFalse(zoom.isZoomed)

        // 从左上区域焦点捏合放大到 2.0x：偏移应把左上象限往右下推入视野，保持锚点下内容不动
        zoom.applyPinch(incrementalScale: 2.0, anchorPoint: CGPoint(x: 100, y: 200), viewportSize: viewport)
        XCTAssertTrue(zoom.isZoomed)
        XCTAssertEqual(zoom.scale, 2.0, accuracy: 0.001)
        XCTAssertEqual(zoom.offset.width, 100, accuracy: 0.001)
        XCTAssertEqual(zoom.offset.height, 200, accuracy: 0.001)

        // 超出上限只收敛至 3.0x，且平移受画布边界严格约束不漏黑边
        zoom.applyPinch(incrementalScale: 5.0, anchorPoint: CGPoint(x: 200, y: 400), viewportSize: viewport)
        XCTAssertEqual(zoom.scale, 3.0, accuracy: 0.001)
        zoom.applyPanDelta(CGSize(width: -5000, height: 5000), viewportSize: viewport)
        XCTAssertEqual(zoom.offset.width, -400, accuracy: 0.001)
        XCTAssertEqual(zoom.offset.height, 800, accuracy: 0.001)

        // 缩小至 <= 1.02x 时干净吸附复原，清空偏移
        zoom.applyPinch(incrementalScale: 0.34, anchorPoint: CGPoint(x: 200, y: 400), viewportSize: viewport)
        XCTAssertEqual(zoom.scale, 1.0, accuracy: 0.001)
        XCTAssertEqual(zoom.offset, .zero)
        XCTAssertFalse(zoom.isZoomed)
    }

    func testSelfHostedDirectoryVideoBuildsAudioOnlyTrackOnlyWhenEnabled() throws {
        let entry = SelfHostedDirectoryEntry(
            type: .video,
            name: "sample_part1.mp4",
            path: "/folder/sample_part1.mp4",
            hash: "sh-vid-1",
            duration: 3600
        )
        let baseURL = try XCTUnwrap(URL(string: "https://selfhosted.example.test"))
        XCTAssertNil(entry.toAudioTrack(baseURL: baseURL, mediaRoute: .selfHosted(headers: [:]), directoryFolderName: "SUZU"))

        let audioTrack = try XCTUnwrap(
            entry.toAudioTrack(
                baseURL: baseURL,
                mediaRoute: .selfHosted(headers: [:]),
                directoryFolderName: "SUZU",
                allowsPlayableVideo: true
            )
        )
        XCTAssertTrue(audioTrack.isVideoAudioTrack)
        XCTAssertTrue(audioTrack.isFromDirectoryTree)
        XCTAssertFalse(audioTrack.supportsAudioEffectsPlayback)
        XCTAssertEqual(audioTrack.artist, "SUZU")

        let snapshot = StandbyTrackSnapshot(track: audioTrack, position: 42)
        let restored = snapshot.toAudioTrack()
        XCTAssertTrue(restored.isFromDirectoryTree)
        XCTAssertTrue(restored.isVideoAudioTrack)
    }

    func testVideoBufferPolicyAdaptsToNetworkPathConditions() {
        XCTAssertEqual(NeiroVideoBufferPolicy.preferredForwardBufferDuration(for: nil), 30, accuracy: 0.001)
        XCTAssertEqual(
            NeiroVideoBufferPolicy.preferredForwardBufferDuration(isConstrained: false, isExpensive: false),
            30,
            accuracy: 0.001
        )
        XCTAssertEqual(
            NeiroVideoBufferPolicy.preferredForwardBufferDuration(isConstrained: false, isExpensive: true),
            20,
            accuracy: 0.001
        )
        XCTAssertEqual(
            NeiroVideoBufferPolicy.preferredForwardBufferDuration(isConstrained: true, isExpensive: false),
            12,
            accuracy: 0.001
        )
        XCTAssertEqual(
            NeiroVideoBufferPolicy.preferredForwardBufferDuration(isConstrained: true, isExpensive: true),
            12,
            accuracy: 0.001
        )
    }

    func testVideoPlaybackCoordinatorRetainsRestoresAndClearsPiP() throws {
        let coordinator = NeiroVideoPlaybackCoordinator.shared
        coordinator.stopAllPiP()
        defer { coordinator.stopAllPiP() }

        let node = try TrackNode(type: .video, title: "pip_part1.mp4", hash: "pip/1", duration: 1200)
        let model = NeiroVideoPlayerModel(
            episodes: [NeiroVideoEpisode(node: node)],
            isExternalSource: false,
            defaultContext: .asmrOne
        )

        XCTAssertFalse(model.isDismissingForAudioOnly)
        model.prepareForAudioOnlyDismissal()
        XCTAssertTrue(model.isDismissingForAudioOnly)

        coordinator.retainForBackgroundPiP(model) { _, _ in }
        XCTAssertTrue(coordinator.activePiPModel === model)
        XCTAssertNotNil(coordinator.activeAudioOnlyHandler)

        coordinator.handleRestoreRequest(for: model)
        XCTAssertTrue(coordinator.restoredFullscreenModel === model)

        // 注册可见宿主后，restoredFullscreenModel 与 activePiPModel 必须保持稳定，PiP 停止时不得销毁。
        let hostToken = UUID()
        model.registerVisibleHost(hostToken)
        XCTAssertTrue(model.hasVisiblePlayerUI)
        XCTAssertTrue(coordinator.restoredFullscreenModel === model)
        model.handlePiPDidStop()
        XCTAssertTrue(coordinator.restoredFullscreenModel === model)
        XCTAssertFalse(model.isTornDown)

        // 全屏界面可见时触发关闭（onDismiss 先于 onDisappear），仍须干净释放并清除活跃画中画引用。
        coordinator.dismissRestoredFullscreen(for: model)
        XCTAssertNil(coordinator.restoredFullscreenModel)
        XCTAssertNil(coordinator.activePiPModel)
        XCTAssertTrue(model.isTornDown)

        // 已销毁模型不可再被重新托管回画中画队列
        coordinator.retainForBackgroundPiP(model)
        XCTAssertNil(coordinator.activePiPModel)
    }

    func testPiPStopClearsDormantHostWithoutTearingDownVisiblePlayer() throws {
        let coordinator = NeiroVideoPlaybackCoordinator.shared
        coordinator.stopAllPiP()
        defer { coordinator.stopAllPiP() }

        let node = try TrackNode(type: .video, title: "pip_part2.mp4", hash: "pip/2", duration: 900)
        let model = NeiroVideoPlayerModel(
            episodes: [NeiroVideoEpisode(node: node)],
            isExternalSource: false,
            defaultContext: .asmrOne
        )
        let sheetToken = UUID()
        model.registerVisibleHost(sheetToken)
        coordinator.retainForBackgroundPiP(model)
        XCTAssertTrue(coordinator.activePiPModel === model)

        // 仍有半屏宿主可见时关闭 PiP，只清理后台 PiP 引用而保留播放控制器
        model.handlePiPDidStop()
        XCTAssertNil(coordinator.activePiPModel)
        XCTAssertFalse(model.isTornDown)

        // 无任何可见宿主且无待恢复全屏时关闭 PiP，才执行完整销毁
        model.unregisterVisibleHost(sheetToken)
        coordinator.retainForBackgroundPiP(model)
        model.handlePiPDidStop()
        XCTAssertNil(coordinator.activePiPModel)
        XCTAssertTrue(model.isTornDown)
    }
}
