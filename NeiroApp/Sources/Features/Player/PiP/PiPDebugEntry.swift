#if DEBUG
import SwiftUI

// MARK: - PiP 调试入口

/// 仅调试构建可用的画中画入口，使用独立字幕存储与管理器。
/// 无字幕时禁用启动，不接入正式视图。
struct PiPDebugButton: View {

    @State private var manager = LyricsPiPManager()
    @State private var lyricsStore = LyricsStore()
    private let player = AudioPlayerService.shared

    var body: some View {
        Button(action: handleTap) {
            Label {
                Text(labelText)
            } icon: {
                Image(systemName: iconName)
            }
            .neiroSelection(isSelected: manager.state == .active, compact: true)
            .frame(minHeight: 44)
        }
        .disabled(isDisabled)
        .accessibilityLabel(labelText)
        .accessibilityHint(accessibilityHint)
        .task(id: player.currentTrack?.id) {
            await syncConfigure()
        }
        .onChange(of: player.currentTrack?.id) { _, _ in
            Task { await syncConfigure() }
        }
    }

    // MARK: - 状态派生

    private var labelText: String {
        switch manager.state {
        case .inactive: return manager.lyricsAvailable ? "PiP 歌词" : "PiP 歌词（无字幕）"
        case .starting: return "PiP 启动中…"
        case .active: return "停止 PiP"
        case .stopping: return "PiP 停止中…"
        case .unavailable: return "PiP 不可用"
        case .failed: return "PiP 重试"
        }
    }

    private var iconName: String {
        switch manager.state {
        case .active: return "pip.exit"
        case .starting, .stopping: return "pip"
        default: return "pip"
        }
    }

    private var isDisabled: Bool {
        switch manager.state {
        case .active: return false
        case .starting, .stopping: return true
        default: return !manager.canStart
        }
    }

    private var accessibilityHint: String {
        switch manager.state {
        case .inactive: return "启动悬浮歌词 PiP"
        case .active: return "停止悬浮歌词 PiP"
        case .failed: return "重试启动悬浮歌词 PiP"
        default: return ""
        }
    }

    // MARK: - 交互

    private func handleTap() {
        switch manager.state {
        case .active, .starting:
            manager.disableFloatingLyrics()
        case .inactive, .failed, .unavailable:
            manager.start()
        case .stopping:
            break
        }
    }

    /// 加载当前轨道字幕并配置管理器，无轨道或字幕时清空配置。
    private func syncConfigure() async {
        guard let track = player.currentTrack else {
            manager.configure(document: nil, track: nil)
            return
        }
        guard let lyricURL = track.lyricUrl, !lyricURL.isEmpty else {
            manager.configure(document: nil, track: track)
            return
        }
        let key = LyricsStore.makeKey(trackId: track.id, url: lyricURL)
        await lyricsStore.ensureLoaded(key: key, url: lyricURL)
        let st = lyricsStore.state(for: key)
        if case .loaded(let doc) = st {
            manager.configure(document: doc, track: track)
        } else {
            manager.configure(document: nil, track: track)
        }
    }
}

// MARK: - 预览（DEBUG-only）

#Preview("PiP Debug Button") {
    PiPDebugButton()
        .padding()
}
#endif
