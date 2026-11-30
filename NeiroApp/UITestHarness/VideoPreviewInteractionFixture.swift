#if DEBUG && NEIRO_INTERACTION_HARNESS
import AVKit
import CoreVideo
import Observation
import SwiftUI

@MainActor
struct VideoPreviewInteractionFixture: View {
    @State private var player: AVPlayer?
    @State private var showingPreview = false
    @State private var failure = ""
    @State private var probe = VideoInteractionProbe()

    var body: some View {
        VStack(spacing: 16) {
            Text(probe.report).font(.caption2).lineLimit(2).accessibilityIdentifier("video-root-report")
            if player != nil {
                Button("打开视频") { showingPreview = true }.accessibilityIdentifier("video-open")
            }
            Text(failure).accessibilityIdentifier("video-fixture-error")
        }
        .sheet(isPresented: $showingPreview, onDismiss: { probe.capture() }) {
            VStack {
                Button("关闭预览") { showingPreview = false }.accessibilityIdentifier("video-preview-close")
                if let player { VideoInteractionPlayer(player: player, probe: probe) }
            }
            .presentationDetents([.large])
        }
        .task {
            do {
                let rotated = ProcessInfo.processInfo.arguments.contains("--video-portrait")
                player = AVPlayer(url: try await VideoInteractionMovie.make(rotated: rotated))
            } catch { failure = "视频夹具失败：\(error)" }
        }
    }
}

private struct VideoInteractionPlayer: UIViewControllerRepresentable {
    let player: AVPlayer
    let probe: VideoInteractionProbe
    func makeCoordinator() -> VideoInteractionProbe { probe }
    func makeUIViewController(context: Context) -> NativeVideoPreviewController {
        let controller = NativeVideoPreviewController(player: player)
        controller.loadViewIfNeeded()
        probe.attach(controller, player: player)
        player.play()
        return controller
    }
    func updateUIViewController(_ controller: NativeVideoPreviewController, context: Context) {
        controller.update(player: player)
    }
    static func dismantleUIViewController(_ controller: NativeVideoPreviewController, coordinator: VideoInteractionProbe) {
        controller.tearDown()
        coordinator.stopPlaybackObservation()
        Task { @MainActor in coordinator.capture() }
    }
}

/// Reports playback and lifecycle from the production AVKit controller.
@MainActor @Observable
private final class VideoInteractionProbe {
    var report = "preparing"
    @ObservationIgnored private weak var controller: NativeVideoPreviewController?
    @ObservationIgnored private weak var player: AVPlayer?
    @ObservationIgnored private weak var label: UILabel?
    @ObservationIgnored private var timeObserver: Any?

    func attach(_ controller: NativeVideoPreviewController, player: AVPlayer) {
        self.controller = controller
        self.player = player
        let label = UILabel()
        label.font = .monospacedSystemFont(ofSize: 7, weight: .regular)
        label.textColor = .white
        label.backgroundColor = .black
        label.numberOfLines = 2
        label.accessibilityIdentifier = "video-runtime-report"
        label.translatesAutoresizingMaskIntoConstraints = false
        if let overlay = controller.playerViewController.contentOverlayView {
            overlay.addSubview(label)
            NSLayoutConstraint.activate([
                label.leadingAnchor.constraint(equalTo: overlay.leadingAnchor, constant: 8),
                label.trailingAnchor.constraint(equalTo: overlay.trailingAnchor, constant: -8),
                label.topAnchor.constraint(equalTo: overlay.topAnchor, constant: 8)
            ])
        }
        self.label = label
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.1, preferredTimescale: 600), queue: .main) {
            [weak self] _ in Task { @MainActor in self?.capture() }
        }
    }

    func capture() {
        let seconds = player?.currentTime().seconds ?? -1
        let snapshot: [String: Any] = [
            "phase": controller.map { String(describing: $0.phase) } ?? "released",
            "itemPresent": player?.currentItem != nil,
            "itemID": player?.currentItem.map { String(describing: ObjectIdentifier($0)) } ?? "none",
            "time": seconds.isFinite ? seconds : -1,
            "error": (player?.currentItem?.error ?? player?.error)?.localizedDescription ?? ""
        ]
        do {
            report = String(decoding: try JSONSerialization.data(withJSONObject: snapshot, options: [.sortedKeys]), as: UTF8.self)
            label?.text = report
        } catch { report = "playback-report-error: \(error)" }
    }

    func stopPlaybackObservation() {
        if let timeObserver { player?.removeTimeObserver(timeObserver) }
        timeObserver = nil
    }
}

private enum VideoInteractionMovie {
    @MainActor static func make(rotated: Bool) async throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("video-playback-fixture.mp4")
        if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 320, AVVideoHeightKey: 180
        ])
        if rotated { input.transform = CGAffineTransform(rotationAngle: .pi / 2) }
        let attributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: 320, kCVPixelBufferHeightKey as String: 180
        ]
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: attributes)
        guard writer.canAdd(input) else { throw failure("无法添加视频轨") }
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? failure("无法启动视频写入") }
        writer.startSession(atSourceTime: .zero)
        var buffer: CVPixelBuffer?
        guard CVPixelBufferCreate(kCFAllocatorDefault, 320, 180, kCVPixelFormatType_32BGRA,
                                  attributes as CFDictionary, &buffer) == kCVReturnSuccess, let buffer else {
            throw failure("无法分配视频帧")
        }
        CVPixelBufferLockBaseAddress(buffer, [])
        guard let bytes = CVPixelBufferGetBaseAddress(buffer) else { throw failure("视频帧无像素数据") }
        bytes.initializeMemory(as: UInt8.self, repeating: 40, count: CVPixelBufferGetDataSize(buffer))
        CVPixelBufferUnlockBaseAddress(buffer, [])
        for seconds in [0.0, 30.0] {
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while !input.isReadyForMoreMediaData, writer.status == .writing, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            guard input.isReadyForMoreMediaData,
                  adaptor.append(buffer, withPresentationTime: CMTime(seconds: seconds, preferredTimescale: 600)) else {
                throw writer.error ?? failure("视频帧写入失败")
            }
        }
        input.markAsFinished()
        await withCheckedContinuation { continuation in writer.finishWriting { continuation.resume() } }
        guard writer.status == .completed else { throw writer.error ?? failure("视频合成未完成") }
        return url
    }

    private static func failure(_ message: String) -> NSError {
        NSError(domain: "VideoInteractionMovie", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}
#endif
