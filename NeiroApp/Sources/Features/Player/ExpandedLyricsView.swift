import SwiftUI

/// 歌词正文遮罩度量：顶部渐隐高度与控制区预留高度。
struct LyricsBodyMaskLayout: Equatable {
    static let fadeHeight: CGFloat = 52
    static let topFadeHeight: CGFloat = 24
    let clearHeight: CGFloat

    init(controlBarHeight: CGFloat) {
        clearHeight = max(0, controlBarHeight)
    }
}

/// 全屏字幕视图，使用显式安全区与底部渐隐控制栏。
/// 安全区由根视图传入，避免忽略安全区后的测量归零；歌词前景整体滑入，仅通过返回按钮退出。
struct ExpandedLyricsView: View {
    let surfaceColor: Color
    let topSafeArea: CGFloat
    let bottomSafeArea: CGFloat
    let title: String
    let subtitle: String?
    let store: LyricsStore
    let request: SubtitlePlaybackRequest
    let onManage: () -> Void

    @Environment(PlayerPresentationCoordinator.self) private var coordinator
    @Environment(\.colorScheme) private var colorScheme
    private let player = AudioPlayerService.shared
    @State private var controlBarHeight: CGFloat = 0
    @State private var showRawText = false
    @State private var scrubbingPreviewRatio: Double?

    private var bodyMaskLayout: LyricsBodyMaskLayout {
        LyricsBodyMaskLayout(controlBarHeight: controlBarHeight)
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            surfaceColor
                .ignoresSafeArea()

            VStack(spacing: 0) {
                topBar
                lyricsArea
            }

            // 底部控制区顶部采用渐隐过渡，避免滚动歌词被生硬截断。
            bottomBar
                .background(
                    LinearGradient(
                        colors: [
                            surfaceColor.opacity(0),
                            surfaceColor.opacity(0.85),
                            surfaceColor,
                            surfaceColor
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    .padding(.top, -28)
                    .ignoresSafeArea(edges: .bottom)
                )
                .background(
                    GeometryReader { geo in
                        Color.clear.preference(key: LyricsControlBarHeightKey.self,
                                               value: geo.size.height)
                    }
                )
        }
        .onPreferenceChange(LyricsControlBarHeightKey.self) { controlBarHeight = $0 }
        .onAppear {
            ScreenIdleTimerController.shared.surfaceAppeared(isPlaying: player.isPlaying)
        }
        .onDisappear {
            ScreenIdleTimerController.shared.surfaceDisappeared()
        }
        .onChange(of: player.isPlaying) { _, isPlaying in
            ScreenIdleTimerController.shared.updatePlaybackState(isPlaying: isPlaying)
        }
        .task(id: lyricKey) {
            guard let source = request.source else { return }
            await store.ensureLoaded(key: lyricKey, source: source)
        }
    }

    // MARK: - 顶部栏

    private var topBar: some View {
        HStack(spacing: 12) {
            Button { coordinator.closeLyrics() } label: {
                Image(systemName: "chevron.down")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(NeiroTheme.mediaPrimary)
                    .frame(width: 44, height: 44)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("返回播放器")

            VStack(alignment: .leading, spacing: 8) {
                // 标题可能是曲名（数据）也可能是「未在播放」；后者需要查表，前者幂等。
                Text(title.neiroLocalized)
                    .font(.headline)
                    .foregroundStyle(NeiroTheme.mediaPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.subheadline)
                        .foregroundStyle(NeiroTheme.mediaSecondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }

            Spacer()
            NeiroCompactMenu {
                NeiroMenuButton("选择字幕", systemImage: "captions.bubble", action: onManage)
                NeiroMenuButton(showRawText ? LocalizedStringKey("查看同步字幕") : LocalizedStringKey("查看原文"),
                                systemImage: showRawText ? "text.bubble" : "doc.text") {
                    showRawText.toggle()
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(NeiroTheme.mediaPrimary)
                    .frame(width: 44, height: 44)
            }
            .accessibilityLabel("字幕选项")
            .accessibilityIdentifier("subtitles.options")
        }
        .padding(.horizontal, 12)
        .frame(minHeight: 64)
        .padding(.top, topSafeArea + 2)
    }

    // MARK: - 歌词区

    @ViewBuilder private var lyricsArea: some View {
        if request.source != nil {
            switch store.state(for: lyricKey) {
            case .idle, .loading:
                loadingView
            case .loaded(let loaded):
                let doc = loaded.applyingUserOffset(request.offset)
                VStack(spacing: 8) {
                    SubtitleDiagnosticsView(diagnostics: doc.diagnostics, foreground: NeiroTheme.mediaSecondary)
                        .padding(.horizontal, 24)
                if showRawText || !doc.isSynchronized {
                    rawTextView(doc.rawText)
                } else if doc.entries.isEmpty {
                    emptyView
                } else {
                    SynchronizedLyricsView(
                        document: doc,
                        currentSize: 19, currentWeight: .bold,
                        otherSize: 19, otherWeight: .medium,
                        spacing: 16,
                        topPadding: 8,
                        bottomPadding: controlBarHeight + 145
                    )
                    .id(request.presentationKey)
                    // 歌词滚动区顶部柔和渐隐，顶部信息栏与底部控制栏保持独立不透明。
                    .mask(
                        VStack(spacing: 0) {
                            LinearGradient(
                                colors: [.clear, .white],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                            .frame(height: LyricsBodyMaskLayout.topFadeHeight)

                            Color.white
                        }
                    )
                }
                }
            case .failed(let msg):
                errorView(msg)
            }
        } else {
            emptyView
        }
    }

    // MARK: - 状态视图

    private var loadingView: some View {
        VStack(spacing: 12) {
            ProgressView()
                .controlSize(.large)
                .tint(NeiroTheme.mediaSecondary)
            Text("加载字幕…")
                .font(.subheadline)
                .foregroundStyle(NeiroTheme.mediaSecondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var emptyView: some View {
        VStack(spacing: 12) {
            Image(systemName: "captions.bubble")
                .font(.system(size: 32))
                .foregroundStyle(NeiroTheme.mediaSecondary)
            Text("暂无字幕内容")
                .font(.subheadline)
                .foregroundStyle(NeiroTheme.mediaSecondary)
            if let diagnostic = request.diagnostic {
                Text(diagnostic)
                    .font(.caption)
                    .foregroundStyle(NeiroTheme.mediaSecondary)
                    .multilineTextAlignment(.center)
            }
            Button("选择字幕", action: onManage)
                .foregroundStyle(NeiroTheme.mediaPrimary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func errorView(_ msg: String) -> some View {
        VStack(spacing: 12) {
            Image(systemName: "wifi.exclamationmark")
                .font(.system(size: 28))
                .foregroundStyle(NeiroTheme.mediaSecondary)
            Text(msg)
                .font(.subheadline)
                .foregroundStyle(NeiroTheme.mediaSecondary)
            Button {
                if let source = request.source {
                    Task { await store.ensureLoaded(key: lyricKey, source: source) }
                }
            } label: {
                Text("重试")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(NeiroTheme.mediaPrimary)
                    .frame(minWidth: 44, minHeight: 44)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - 底部控制区

    private func rawTextView(_ text: String) -> some View {
        ScrollView {
            Text(text)
                .font(.body)
                .foregroundStyle(NeiroTheme.mediaPrimary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 24)
                .padding(.top, 12)
                .padding(.bottom, controlBarHeight + 145)
        }
        .scrollIndicators(.hidden)
    }

    private var bottomBar: some View {
        VStack(spacing: 10) {
            VStack(spacing: 6) {
                PlayerProgressBar(progress: progressRatio,
                                  bufferedProgress: player.bufferedProgress,
                                  tint: NeiroTheme.mediaPrimary,
                                  playedPalette: .empty,
                                  onPreviewProgress: { ratio in
                                      scrubbingPreviewRatio = ratio
                                  }) { ratio in
                    player.seek(to: ratio * player.duration)
                }
                HStack {
                    Text(formatTime(displayedPosition))
                    Spacer()
                    Text("-" + formatTime(displayedRemaining))
                }
                .font(.caption2.monospacedDigit())
                .foregroundStyle(scrubbingPreviewRatio != nil ? NeiroTheme.mediaPrimary : NeiroTheme.mediaSecondary)
            }

            HStack(spacing: 48) {
                Button { player.playPrevious() } label: {
                    Image(systemName: "backward.fill")
                        .font(.system(size: 26, weight: .semibold))
                        .foregroundStyle(NeiroTheme.mediaPrimary)
                        .frame(width: 52, height: 52)
                }
                .buttonStyle(.plain)

                Button { player.togglePlayPause() } label: {
                    Circle()
                        .fill(.white)
                        .frame(width: 64, height: 64)
                        .overlay {
                            Image(systemName: player.showsPauseControl ? "pause.fill" : "play.fill")
                                .font(.system(size: 28, weight: .bold))
                                .foregroundStyle(.black)
                        }
                }
                .buttonStyle(.plain)

                Button { player.playNext() } label: {
                    Image(systemName: "forward.fill")
                        .font(.system(size: 26, weight: .semibold))
                        .foregroundStyle(NeiroTheme.mediaPrimary)
                        .frame(width: 52, height: 52)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 28)
        .padding(.top, 12)
        .padding(.bottom, bottomSafeArea + 12)
    }

    // MARK: - 辅助

    private var lyricKey: String {
        request.key
    }

    private var progressRatio: Double {
        guard player.duration > 0 else { return 0 }
        return min(max(0, player.position / player.duration), 1)
    }

    private var remaining: Double {
        max(0, player.duration - player.position)
    }

    private var displayedPosition: Double {
        if let scrubbingPreviewRatio, player.duration > 0 {
            return scrubbingPreviewRatio * player.duration
        }
        return player.position
    }

    private var displayedRemaining: Double {
        max(0, player.duration - displayedPosition)
    }

    private func formatTime(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "0:00" }
        let total = Int(seconds)
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}

// MARK: - 控制区高度

/// 记录底部控制栏高度，供歌词尾部留白使用。
private struct LyricsControlBarHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}
