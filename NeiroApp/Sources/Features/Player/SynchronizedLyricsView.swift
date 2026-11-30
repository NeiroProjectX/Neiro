import SwiftUI

/// 自动跟随当前歌词，手动浏览结束后延时恢复。
/// 拖动开始时取消恢复计时，手势结束后重新计时，避免自动跟随中断手动滚动。
struct SynchronizedLyricsView: View {
    let document: SubtitleDocument
    var currentSize: CGFloat = 18
    var currentWeight: Font.Weight = .regular
    var otherSize: CGFloat = 18
    var otherWeight: Font.Weight = .regular
    var otherColor: Color = NeiroTheme.mediaSecondary
    var spacing: CGFloat = 14
    var topPadding: CGFloat = 24
    var bottomPadding: CGFloat = 40

    private let player = AudioPlayerService.shared

    @State private var manualBrowsing = false
    /// 上次自动滚动到的当前句 index，避免每 tick 重复 scrollTo。
    @State private var lastScrollIndex: Int? = nil
    @State private var isDragging = false
    /// 倒计时 armed 状态：仅松手时 arm，拖动中/主动返回时 disarm，保证倒计时只在松手后启动。
    @State private var countdownArmed = false
    @State private var resumeToken = 0

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: spacing) {
                    Color.clear.frame(height: topPadding)
                    ForEach(document.entries) { entry in
                        lyricRow(entry, isCurrent: isCurrent(entry))
                            .id(entry.id)
                            .onTapGesture {
                                player.seek(to: entry.start)
                                resumeAutoFollow(proxy: proxy, at: entry.start)
                            }
                    }
                    Color.clear.frame(height: bottomPadding)
                }
                .padding(.horizontal, 20)
            }
            .scrollIndicators(.hidden)
            .simultaneousGesture(
                DragGesture(minimumDistance: 12)
                    .onChanged { _ in
                        if !isDragging {
                            isDragging = true
                            manualBrowsing = true
                            countdownArmed = false
                            resumeToken += 1
                        }
                    }
                    .onEnded { _ in
                        isDragging = false
                        countdownArmed = true
                        resumeToken += 1
                    }
            )
            .onChange(of: player.position) { _, newPos in
                guard !manualBrowsing else { return }
                autoScroll(proxy: proxy, at: newPos)
            }
            .onAppear {
                autoScroll(proxy: proxy, at: player.position)
            }
            .task(id: resumeToken) {
                guard countdownArmed, manualBrowsing, !isDragging, !Task.isCancelled else { return }
                try? await Task.sleep(for: .seconds(4))
                // sleep 期间状态可能改变（再次拖动/主动返回），二次守卫
                guard countdownArmed, manualBrowsing, !isDragging, !Task.isCancelled else { return }
                countdownArmed = false
                manualBrowsing = false
                autoScroll(proxy: proxy, at: player.position)
            }
        }
    }

    private func lyricRow(_ entry: TimedSubtitle, isCurrent: Bool) -> some View {
        Text(entry.text)
            .font(.system(size: isCurrent ? currentSize : otherSize).weight(isCurrent ? currentWeight : otherWeight))
            .foregroundStyle(isCurrent ? NeiroTheme.mediaPrimary : otherColor)
            .scaleEffect(isCurrent ? 1.05 : 1.0, anchor: .leading)
            .opacity(isCurrent ? 1.0 : 0.42)
            .frame(maxWidth: .infinity, alignment: .leading)
            .multilineTextAlignment(.leading)
            .animation(.spring(response: 0.38, dampingFraction: 0.82), value: isCurrent)
    }

    // MARK: - 自动跟随

    private func autoScroll(proxy: ScrollViewProxy, at time: Double) {
        guard let idx = document.index(at: time),
              idx < document.entries.count else { return }
        // 仅在当前句变化时自动定位，避免周期更新覆盖手动滚动位置。
        guard idx != lastScrollIndex else { return }
        lastScrollIndex = idx
        let id = document.entries[idx].id
        withAnimation(.spring(response: 0.46, dampingFraction: 0.86)) {
            proxy.scrollTo(id, anchor: UnitPoint(x: 0.5, y: 0.42))
        }
    }

    /// 恢复自动跟随并定位当前句（点击任意句后调用）。
    private func resumeAutoFollow(proxy: ScrollViewProxy, at time: Double) {
        countdownArmed = false
        manualBrowsing = false
        lastScrollIndex = nil  // 重置以强制下一次 autoScroll 滚动
        resumeToken += 1
        autoScroll(proxy: proxy, at: time)
    }

    // MARK: - 辅助

    private func isCurrent(_ entry: TimedSubtitle) -> Bool {
        guard let idx = document.index(at: player.position) else { return false }
        return document.entries[idx].id == entry.id
    }
}
