import SwiftUI

/// 滚动作品列表右下角的 32pt 圆形液态玻璃双箭头按钮（回顶部 / 直达底部），仅主动滑动时显现。
struct NeiroScrollQuickButtonsOverlay: View {
    let isVisible: Bool
    let onScrollToTop: () -> Void
    let onScrollToBottom: () -> Void
    @Environment(\.miniPlayerContentInset) private var miniPlayerInset
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 2) {
            quickButton(systemImage: "chevron.left.2", label: NeiroLocalization.string("返回顶部"), action: onScrollToTop)
            quickButton(systemImage: "chevron.right.2", label: NeiroLocalization.string("直达底部"), action: onScrollToBottom)
        }
        .padding(.trailing, 8)
        .padding(.bottom, max(miniPlayerInset, 16) + 28)
        .opacity(isVisible ? 1 : 0)
        .scaleEffect(isVisible ? 1 : 0.84)
        .offset(x: isVisible ? 0 : 12)
        .allowsHitTesting(isVisible)
        .animation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.84), value: isVisible)
    }

    private func quickButton(systemImage: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .rotationEffect(.degrees(90))
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(NeiroTheme.textPrimary)
                .frame(width: 32, height: 32)
                .neiroGlassSurface(in: Circle(), interactive: false)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}

/// 分页滚动视图，页码变化时即时重置视口到顶部，支持滚动偏移回调、防顶部拉空及右下角快速定位。
struct PagedScrollView<Page: Equatable, Content: View>: View {
    let page: Page
    var showsQuickScrollButtons: Bool = false
    var topOverscrollPolicy: NeiroTopOverscrollPolicy = .bounded(maxDistance: 52)
    var scrollToTopTrigger: Int = 0
    var scrollTracker: NeiroScrollOffsetTracker? = nil
    var onScrollOffsetChange: ((CGFloat) -> Void)? = nil
    @ViewBuilder var content: () -> Content

    @State private var topAnchor = UUID()
    @State private var bottomAnchor = UUID()
    @State private var scrollOffset: CGFloat = 0
    @State private var showsButtons = false
    @State private var hideButtonsTask: Task<Void, Never>?
    @State private var viewportController = NeiroScrollViewportController()

    var body: some View {
        ScrollViewReader { proxy in
            ZStack(alignment: .bottomTrailing) {
                ScrollView {
                    VStack(spacing: 0) {
                        Color.clear
                            .frame(height: 1)
                            .id(topAnchor)
                        content()
                        Color.clear
                            .frame(height: 1)
                            .id(bottomAnchor)
                    }
                }
                .scrollIndicators(.hidden)
                .neiroScrollViewport(
                    topOverscrollPolicy: topOverscrollPolicy,
                    controller: viewportController
                ) { offset in
                    handleOffsetUpdate(offset)
                }

                if showsQuickScrollButtons {
                    // 放在 ScrollView 外部上层 ZStack，避免 UIScrollView 惯性减速阶段拦截首击触控。
                    NeiroScrollQuickButtonsOverlay(
                        isVisible: showsButtons,
                        onScrollToTop: { scrollToTop(proxy) },
                        onScrollToBottom: { scrollToBottom(proxy) }
                    )
                }
            }
            .onChange(of: page) { _, _ in resetToTop(proxy) }
            .onChange(of: scrollToTopTrigger) { _, _ in
                scrollToTop(proxy)
            }
            .onDisappear {
                hideButtonsTask?.cancel()
                hideButtonsTask = nil
            }
        }
    }

    private func scrollToTop(_ proxy: ScrollViewProxy) {
        if !viewportController.scrollToTop(animated: true) {
            withAnimation(.easeInOut(duration: 0.28)) {
                proxy.scrollTo(topAnchor, anchor: .top)
            }
        }
    }

    private func scrollToBottom(_ proxy: ScrollViewProxy) {
        if !viewportController.scrollToBottom(animated: true) {
            withAnimation(.easeInOut(duration: 0.28)) {
                proxy.scrollTo(bottomAnchor, anchor: .bottom)
            }
        }
    }

    private func handleOffsetUpdate(_ newOffset: CGFloat) {
        if let scrollTracker {
            scrollTracker.offset = newOffset
        }
        if abs(newOffset - scrollOffset) > 1.5 || (newOffset <= 2 && scrollOffset > 2) {
            scrollOffset = newOffset
            onScrollOffsetChange?(newOffset)
        }
        guard showsQuickScrollButtons else { return }
        if newOffset > 68 {
            if !showsButtons { showsButtons = true }
            hideButtonsTask?.cancel()
            hideButtonsTask = Task {
                try? await Task.sleep(nanoseconds: 1_800_000_000)
                guard !Task.isCancelled else { return }
                showsButtons = false
            }
        } else {
            hideButtonsTask?.cancel()
            if showsButtons { showsButtons = false }
        }
    }

    /// 翻页后先打断在途惯性再把视口无动画归零，避免减速回调覆盖重置。
    private func resetToTop(_ proxy: ScrollViewProxy) {
        if viewportController.scrollToTop(animated: false) { return }
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) { proxy.scrollTo(topAnchor, anchor: .top) }
    }
}
