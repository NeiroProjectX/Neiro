import SwiftUI

/// 分页滚动视图，页码变化时即时重置视口到顶部，避免不必要的过渡动画。
struct PagedScrollView<Page: Equatable, Content: View>: View {
    let page: Page
    @ViewBuilder var content: () -> Content
    @State private var topAnchor = UUID()

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(spacing: 0) {
                    Color.clear.frame(height: 0).id(topAnchor)
                    content()
                }
            }
            .onChange(of: page) { _, _ in resetToTop(proxy) }
        }
    }

    /// 翻页后把视口归零：无动画，因此看不到滚动过程，也不会闪。
    private func resetToTop(_ proxy: ScrollViewProxy) {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) { proxy.scrollTo(topAnchor, anchor: .top) }
    }
}
