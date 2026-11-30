#if DEBUG && NEIRO_INTERACTION_HARNESS
import SwiftUI
import UIKit
import Observation

@MainActor
struct RefreshInteractionFixture: View {
    @State private var paged = false
    @State private var showsSheet = false

    var body: some View {
        VStack(spacing: 8) {
            HStack {
                Button("普通") { paged = false }.accessibilityIdentifier("refresh-mode-plain")
                Button("分页") { paged = true }.accessibilityIdentifier("refresh-mode-paged")
                Button("弹窗") { showsSheet = true }.accessibilityIdentifier("refresh-mode-sheet")
            }
            RefreshTouchPage(paged: paged, title: paged ? "分页刷新验证" : "普通刷新验证")
                .id(paged)
                .accessibilityHidden(showsSheet)
        }
        .sheet(isPresented: $showsSheet) {
            RefreshTouchPage(paged: false, title: "弹窗刷新验证")
                .environment(\.transparentHeaderContext, .sheet)
                .presentationDetents([.large])
        }
    }
}

@MainActor
private struct RefreshTouchPage: View {
    let paged: Bool
    let title: String
    @State private var request = RefreshFixtureRequest()
    @State private var probe = RefreshNativeProbe()

    var body: some View {
        VStack(spacing: 6) {
            HStack {
                Button("读取控件") { probe.capture() }.accessibilityIdentifier("refresh-capture")
                Button("完成请求") { request.finish() }.accessibilityIdentifier("refresh-finish")
                Button("取消请求") { request.cancel() }.accessibilityIdentifier("refresh-cancel")
            }
            Text("\(request.started)|\(request.completed)|\(request.cancelled)|\(request.active)|\(request.overlapping)")
                .font(.caption.monospacedDigit())
                .accessibilityIdentifier("refresh-counts")
            Text(probe.snapshot).font(.caption2).lineLimit(1)
                .accessibilityIdentifier("refresh-native-state")
            Group {
                if paged {
                    PagedScrollView(page: 1) { rows }
                } else {
                    ScrollView { rows }
                }
            }
            .accessibilityIdentifier("refresh-scroll")
            .neiroRefreshable { await request.perform() }
            .transparentHeader(.secondary, title)
            .background {
                RefreshNativeProbeAnchor(probe: probe)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .onDisappear { request.cancel() }
    }

    private var rows: some View {
        VStack(spacing: 0) {
            Color.clear.frame(height: TransparentHeaderStyle.secondary.slotHeight)
            ForEach(0..<32) { index in
                Text("刷新内容 \(index)")
                    .frame(maxWidth: .infinity, minHeight: 64)
                    .accessibilityIdentifier("refresh-row-\(index)")
            }
        }
    }
}

/// 手动完成的异步请求让触摸测试稳定观察原生刷新中状态，不使用网络或计时模拟。
@MainActor @Observable
private final class RefreshFixtureRequest {
    private(set) var started = 0
    private(set) var completed = 0
    private(set) var cancelled = 0
    private(set) var active = 0
    private(set) var overlapping = 0
    @ObservationIgnored private var pending: [UUID: CheckedContinuation<Void, Error>] = [:]

    func perform() async {
        let id = UUID()
        started += 1
        if active > 0 { overlapping += 1 }
        do {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    guard !Task.isCancelled else {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    pending[id] = continuation
                    active = pending.count
                }
            } onCancel: {
                Task { @MainActor [weak self] in self?.cancel(id: id) }
            }
            completed += 1
        } catch is CancellationError {
            cancelled += 1
        } catch {
            preconditionFailure("Unexpected fixture request error: \(error)")
        }
    }

    func finish() {
        let requests = Array(pending.values)
        pending.removeAll()
        active = 0
        requests.forEach { $0.resume() }
    }

    func cancel() {
        for id in Array(pending.keys) { cancel(id: id) }
    }

    private func cancel(id: UUID) {
        guard let continuation = pending.removeValue(forKey: id) else { return }
        active = pending.count
        continuation.resume(throwing: CancellationError())
    }
}

/// 读取当前页面的原生控件；不发送刷新事件、不更改颜色或滚动位置。
@MainActor @Observable
private final class RefreshNativeProbe {
    @ObservationIgnored weak var anchor: UIView?
    private var revision = 0
    var snapshot = "未读取"

    func capture() {
        revision += 1
        guard let anchor, let window = anchor.window, let root = owningController(of: anchor)?.viewIfLoaded else {
            snapshot = "\(revision)|error:missing-host"
            return
        }
        let viewport = anchor.convert(anchor.bounds, to: window).insetBy(dx: -1, dy: -1)
        let candidates = scrollViews(in: root).filter {
            $0.window === window && $0.refreshControl != nil
                && viewport.intersects($0.convert($0.bounds, to: window))
        }
        guard candidates.count == 1, let scroll = candidates.first, let control = scroll.refreshControl else {
            snapshot = "\(revision)|error:control-count-\(candidates.count)"
            return
        }
        let frame = scroll.convert(scroll.bounds, to: window)
        let alpha = control.tintColor?.cgColor.alpha ?? -1
        snapshot = "\(revision)|\(control.isRefreshing ? 1 : 0)|\(alpha)|\(scroll.contentOffset.y)|\(frame.minX)|\(frame.minY)|\(frame.width)|\(frame.height)"
    }

    private func owningController(of view: UIView) -> UIViewController? {
        var responder = view.next
        while let current = responder {
            if let controller = current as? UIViewController { return controller }
            responder = current.next
        }
        return nil
    }

    private func scrollViews(in view: UIView) -> [UIScrollView] {
        ((view as? UIScrollView).map { [$0] } ?? []) + view.subviews.flatMap { scrollViews(in: $0) }
    }
}

private struct RefreshNativeProbeAnchor: UIViewRepresentable {
    let probe: RefreshNativeProbe
    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        probe.anchor = view
        return view
    }
    func updateUIView(_ view: UIView, context: Context) { probe.anchor = view }
}
#endif
