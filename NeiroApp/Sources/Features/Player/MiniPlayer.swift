import SwiftUI
import UIKit

/// 底部迷你播放器，提供展开入口与独立播放控制。
/// 通过共享转场协调器展开，避免系统全屏呈现的遮罩闪烁。
struct MiniPlayer: View {
    /// 宿主用同一占高注入环境，页面通过共享尾距为覆盖层留白。
    static let visualHeight: CGFloat = 64
    static let bottomSpacing: CGFloat = 8
    static let occupiedHeight = visualHeight + bottomSpacing
    static let barShape = RoundedRectangle(cornerRadius: 18, style: .continuous)
    private let player: AudioPlayerService
    @Environment(PlayerPresentationCoordinator.self) private var coordinator
    /// 模态宿主在当前页面上方呈现播放器，根导航则直接使用共享转场协调器。
    var onActivate: (() -> Void)? = nil

    @MainActor
    init(player: AudioPlayerService? = nil, onActivate: (() -> Void)? = nil) {
        self.player = player ?? .shared
        self.onActivate = onActivate
    }

    var body: some View {
        if let track = player.currentTrack {
            ZStack(alignment: .bottomLeading) {
                HStack(spacing: 9) {
                    HStack(spacing: 9) {
                        miniArtwork(for: track)

                        VStack(alignment: .leading, spacing: 3) {
                            Text(TrackTitleFormatter.displayTitle(from: track.title))
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(NeiroTheme.textPrimary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                            if let rj = displaySourceId {
                                Text(rj)
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(NeiroTheme.textSecondary)
                                    .lineLimit(1)
                            }
                        }
                        .frame(maxHeight: .infinity, alignment: .center)

                        // 中间空白也属于交互命中区域
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                    .onTapGesture {
                        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder),
                                                        to: nil, from: nil, for: nil)
                        if let onActivate {
                            onActivate()
                        } else {
                            coordinator.expand()
                        }
                    }
                    .onLongPressGesture(minimumDuration: 0.5, maximumDistance: 24) {
                        guard !player.isPlaying else { return }
                        NeiroHaptics.impact(.medium)
                        withAnimation(.easeInOut(duration: 0.25)) {
                            player.clearCurrentTrack()
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    // 控制按钮保持独立命中区；窄屏优先压缩标题，避免误触相邻按钮。
                    HStack(spacing: 0) {
                        Button { player.playPrevious() } label: {
                            Image(systemName: "backward.fill")
                                .font(.system(size: 17, weight: .semibold))
                                .frame(width: 44, height: 44)
                        }
                        .accessibilityLabel(LocalizedStringKey("上一首"))
                        Button { player.togglePlayPause() } label: {
                            Image(systemName: player.showsPauseControl ? "pause.fill" : "play.fill")
                                .font(.system(size: 18, weight: .semibold))
                                .frame(width: 44, height: 44)
                        }
                        .accessibilityLabel(player.showsPauseControl ? LocalizedStringKey("暂停") : LocalizedStringKey("播放"))
                        Button { player.playNext() } label: {
                            Image(systemName: "forward.fill")
                                .font(.system(size: 17, weight: .semibold))
                                .frame(width: 44, height: 44)
                        }
                        .accessibilityLabel(LocalizedStringKey("下一首"))
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 12)
                .padding(.top, 4)
                .padding(.bottom, 10)

                ProgressLine(position: player.position, duration: player.duration)
                    .frame(height: 3)
                    .clipped()
                    .padding(.horizontal, 14)
                    .padding(.bottom, 4)
            }
            .frame(height: Self.visualHeight)
            .neiroGlassSurface(in: Self.barShape, interactive: false)
            .gesture(
                DragGesture(minimumDistance: 20)
                    .onEnded { value in
                        guard !player.isPlaying, value.translation.height > 30 else { return }
                        NeiroHaptics.impact(.light)
                        withAnimation(.easeInOut(duration: 0.25)) {
                            player.clearCurrentTrack()
                        }
                    }
            )
            // 保持根覆盖层常驻，避免曲目或呈现状态变化产生缩放残影。
        }
    }

    private func artworkURL(for track: AudioTrack) -> URL? {
        guard let s = track.artworkUrl, !s.isEmpty else { return nil }
        return URL(string: s)
    }

    @ViewBuilder
    private func miniArtwork(for track: AudioTrack) -> some View {
        Group {
            if let url = artworkURL(for: track) {
                RemoteImage(url: url, contentMode: .fill,
                            targetPointSize: CGSize(width: 184, height: 184),
                            fallbackImage: ExternalFallbackArtwork.image(for: track))
                    .environment(\.sourceRequestContext, track.liveImageRequestContext)
            } else if let logo = ExternalFallbackArtwork.image(for: track) {
                Image(uiImage: logo)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fill)
            } else {
                Image(systemName: "waveform")
                    .font(.system(size: 20, weight: .bold))
                    .foregroundStyle(NeiroTheme.accentCrimson.opacity(0.85))
            }
        }
        .frame(width: 46, height: 46)
        .clipped()
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(NeiroTheme.hairline, lineWidth: 0.5)
        )
        .shadow(color: .black.opacity(0.18), radius: 3, y: 1)
    }

    /// 格式化后的 RJ 号；仅匹配标准 RJ 编号格式时显示。
    private var displaySourceId: String? {
        guard let track = player.currentTrack else { return nil }
        guard let sid = track.sourceId?.trimmingCharacters(in: .whitespacesAndNewlines),
              !sid.isEmpty else { return nil }
        guard sid.range(of: #"^RJ\d{6,8}$"#,
                        options: [.regularExpression, .caseInsensitive]) != nil else {
            return nil
        }
        return sid.uppercased()
    }
}

// MARK: - 进度线

/// 在迷你播放器底部显示播放进度的细线。
private struct ProgressLine: View {
    let position: Double
    let duration: Double
    @State private var smoothedProgress: Double = 0

    var body: some View {
        GeometryReader { geo in
            let height = max(geo.size.height, 2)
            let fillWidth = PillProgressTrackGeometry.clampedWidth(
                rawWidth: max(0, geo.size.width * smoothedProgress),
                trackWidth: geo.size.width,
                trackHeight: height
            )
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: height / 2, style: .continuous)
                    .fill(NeiroTheme.textPrimary.opacity(0.18))
                if duration > 0, fillWidth > 0 {
                    RoundedRectangle(cornerRadius: height / 2, style: .continuous)
                        .fill(NeiroTheme.textPrimary)
                        .frame(width: fillWidth)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: height / 2, style: .continuous))
        }
        .onAppear {
            snapSmoothedProgress(to: progress)
        }
        .onChange(of: progress) { _, newValue in
            let clamped = min(max(0, newValue), 1)
            if PillProgressTrackGeometry.isSmallContinuousAdvance(
                from: smoothedProgress,
                to: clamped,
                duration: duration > 0 ? duration : nil
            ) {
                withAnimation(.linear(duration: 0.48)) {
                    smoothedProgress = clamped
                }
            } else {
                snapSmoothedProgress(to: clamped)
            }
        }
    }

    private func snapSmoothedProgress(to target: Double) {
        let clamped = min(max(0, target), 1)
        var transaction = Transaction()
        transaction.animation = nil
        withTransaction(transaction) {
            smoothedProgress = clamped
        }
    }

    private var progress: Double {
        guard duration > 0 else { return 0 }
        return min(max(0, position / duration), 1)
    }
}

#Preview {
    VStack {
        Spacer()
        MiniPlayer()
            .padding(.horizontal, 12)
            .padding(.bottom, 4)
    }
    .background(NeiroTheme.background)
    .environment(PlayerPresentationCoordinator())
}
