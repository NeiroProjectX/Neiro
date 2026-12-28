import Observation
import SwiftUI

/// 滚动作品列表右下角的 32pt 圆形液态玻璃双箭头按钮（回顶部 / 直达底部），仅主动滑动时显现。
struct NeiroScrollQuickButtonsOverlay: View {
    let isVisible: Bool
    var showsScrollToBottom: Bool = true
    let onScrollToTop: () -> Void
    let onScrollToBottom: () -> Void
    @Environment(\.miniPlayerContentInset) private var miniPlayerInset
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 2) {
            quickButton(systemImage: "chevron.left.2", label: NeiroLocalization.string("返回顶部"), action: onScrollToTop)
            if showsScrollToBottom {
                quickButton(systemImage: "chevron.right.2", label: NeiroLocalization.string("直达底部"), action: onScrollToBottom)
            }
        }
        .padding(.trailing, 8)
        .padding(.bottom, max(miniPlayerInset, 16) + (showsScrollToBottom ? 28 : 8))
        .opacity(isVisible ? 1 : 0)
        .scaleEffect(isVisible ? 1 : 0.84)
        .offset(x: isVisible ? 0 : 12)
        .allowsHitTesting(isVisible)
        .animation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.84), value: isVisible)
        .animation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.84), value: showsScrollToBottom)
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

/// 以引用语义隔离滚动偏移节流与自动隐藏任务，避免滚动更新触发外层视图树重算。
@MainActor
private final class PagedScrollRuntimeState {
    var throttledOffset: CGFloat = 0
    var hideButtonsTask: Task<Void, Never>?
}

@Observable @MainActor
private final class PagedScrollQuickButtonState {
    var isVisible = false
    var showsScrollToBottom = true
}

/// 仅由底部快捷箭头消费显隐态，防止显示/隐藏切换时联动重绘整个滚动内容。
private struct PagedScrollQuickButtonsHost: View {
    let state: PagedScrollQuickButtonState
    let onScrollToTop: () -> Void
    let onScrollToBottom: () -> Void

    var body: some View {
        NeiroScrollQuickButtonsOverlay(
            isVisible: state.isVisible,
            showsScrollToBottom: state.showsScrollToBottom,
            onScrollToTop: onScrollToTop,
            onScrollToBottom: onScrollToBottom
        )
    }
}

/// 分页滚动视图，页码变化时无动画瞬间重置视口到顶部，支持滚动偏移回调、防顶部拉空及右下角快速定位。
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
    @State private var runtimeState = PagedScrollRuntimeState()
    @State private var quickButtonState = PagedScrollQuickButtonState()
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
                    PagedScrollQuickButtonsHost(
                        state: quickButtonState,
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
                runtimeState.hideButtonsTask?.cancel()
                runtimeState.hideButtonsTask = nil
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
        if abs(newOffset - runtimeState.throttledOffset) > 1.5 || (newOffset <= 2 && runtimeState.throttledOffset > 2) {
            runtimeState.throttledOffset = newOffset
            onScrollOffsetChange?(newOffset)
        }
        guard showsQuickScrollButtons else { return }
        let canScrollBottom = viewportController.distanceToBottom > 110
        if quickButtonState.showsScrollToBottom != canScrollBottom {
            quickButtonState.showsScrollToBottom = canScrollBottom
        }
        if newOffset > 68 {
            if !quickButtonState.isVisible { quickButtonState.isVisible = true }
            runtimeState.hideButtonsTask?.cancel()
            runtimeState.hideButtonsTask = Task {
                try? await Task.sleep(nanoseconds: 1_800_000_000)
                guard !Task.isCancelled else { return }
                quickButtonState.isVisible = false
            }
        } else {
            runtimeState.hideButtonsTask?.cancel()
            if quickButtonState.isVisible { quickButtonState.isVisible = false }
        }
    }

    // 翻页或切源后先同步清零滚动追踪器，再无动画归零视口并在下一轮布局后二次校准，
    // 防止高页跳到短页时内容先按旧 contentOffset 落入不可见区或顶部紧凑吸顶栏残留。
    private func resetToTop(_ proxy: ScrollViewProxy) {
        runtimeState.hideButtonsTask?.cancel()
        quickButtonState.isVisible = false
        quickButtonState.showsScrollToBottom = false
        if runtimeState.throttledOffset != 0 {
            runtimeState.throttledOffset = 0
            onScrollOffsetChange?(0)
        }
        scrollTracker?.offset = 0
        if !viewportController.scrollToTop(animated: false) {
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) { proxy.scrollTo(topAnchor, anchor: .top) }
        }
        Task { @MainActor in
            await Task.yield()
            _ = viewportController.scrollToTop(animated: false)
            scrollTracker?.offset = 0
        }
    }
}
