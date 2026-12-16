import SwiftUI

// MARK: - 功能页定义

/// 播放器主画布右侧的切页枚举。
enum PlayerPage: String, CaseIterable, Identifiable {
    case marker

    var id: String { rawValue }

    var titleKey: String {
        switch self {
        case .marker: "音频拾忆"
        }
    }

    var title: LocalizedStringKey { LocalizedStringKey(titleKey) }

    var icon: String {
        switch self {
        case .marker: "bookmark"
        }
    }
}

/// 翻页容器的页面描述项。
struct PlayerPageDescriptor: Identifiable, Equatable {
    let page: PlayerPage

    var id: String { page.id }
    var titleKey: String { page.titleKey }
    var title: LocalizedStringKey { page.title }
    var icon: String { page.icon }
}

// MARK: - 画布手势归属

/// 主画布只承载纵向收起：横向切页已由边缘按钮与返回按钮的点击切换取代。
enum PlayerCanvasDragOwner: Equatable {
    case idle
    case vertical
}

// MARK: - 阈值与吸附度量

/// 切页交互死区、位移映射与吸附阈值。
enum PlayerPagingMetrics {
    static let deadZone: CGFloat = 12
    static let snapRatio: CGFloat = 0.35
    static let predictedSnapRatio: CGFloat = 0.55

    /// 扣除死区后的有效位移。
    static func effectiveTranslation(_ width: CGFloat) -> CGFloat {
        guard width.isFinite else { return 0 }
        if width > 0 { return max(0, width - deadZone) }
        return min(0, width + deadZone)
    }

    /// 计算当前位移对应的归一化跟手进度。
    static func progress(translationWidth: CGFloat,
                         pageIndex: Int,
                         pageCount: Int,
                         pageWidth: CGFloat) -> CGFloat {
        let index = clampedIndex(pageIndex, pageCount: pageCount)
        guard pageCount > 1, pageWidth.isFinite, pageWidth > 0 else { return CGFloat(index) }
        let raw = CGFloat(index) - effectiveTranslation(translationWidth) / pageWidth
        let lower = max(0, CGFloat(index) - 1)
        let upper = min(CGFloat(pageCount - 1), CGFloat(index) + 1)
        return min(max(raw, lower), upper)
    }

    /// 释放时根据实时位移与预测速度判定吸附目标页。
    static func targetIndex(translationWidth: CGFloat,
                            predictedWidth: CGFloat,
                            pageIndex: Int,
                            pageCount: Int,
                            pageWidth: CGFloat) -> Int {
        let index = clampedIndex(pageIndex, pageCount: pageCount)
        guard pageCount > 1, pageWidth.isFinite, pageWidth > 0 else { return index }
        let now = effectiveTranslation(translationWidth)
        let predicted = effectiveTranslation(predictedWidth)
        let reached = abs(now) >= snapRatio * pageWidth
            || abs(predicted) >= predictedSnapRatio * pageWidth
        guard reached else { return index }
        let direction = now != 0 ? now : predicted
        return clampedIndex(index + (direction < 0 ? 1 : -1), pageCount: pageCount)
    }

    private static func clampedIndex(_ index: Int, pageCount: Int) -> Int {
        guard pageCount > 0 else { return 0 }
        return min(max(index, 0), pageCount - 1)
    }
}

// MARK: - 翻页容器

/// 承载主画布与功能子页的横向分屏与手势调度容器。
struct PlayerPagingContainer<Main: View, PageContent: View>: View {
    let pageSize: CGSize
    let pages: [PlayerPageDescriptor]
    var isInteractionEnabled: Bool = true
    var verticalDismissDistance: CGFloat = 0

    private let main: Main
    private let pageContent: (PlayerPageDescriptor) -> PageContent

    @Environment(PlayerPresentationCoordinator.self) private var coordinator
    @Environment(\.scenePhase) private var scenePhase
    @State private var dragOwner: PlayerCanvasDragOwner = .idle
    @GestureState private var dragGestureActive = false
    @State private var gestureGeneration: UInt64 = 0
    @State private var dragSettledDown = false
    @State private var verticalVelocityTracker = PlayerDragVelocityTracker()

    init(pageSize: CGSize,
         pages: [PlayerPageDescriptor],
         isInteractionEnabled: Bool = true,
         verticalDismissDistance: CGFloat = 0,
         @ViewBuilder main: () -> Main,
         @ViewBuilder pageContent: @escaping (PlayerPageDescriptor) -> PageContent) {
        self.pageSize = pageSize
        self.pages = pages
        self.isInteractionEnabled = isInteractionEnabled
        self.verticalDismissDistance = verticalDismissDistance
        self.main = main()
        self.pageContent = pageContent
    }

    private var canPage: Bool {
        !pages.isEmpty && pageSize.width > 0 && pageSize.height > 0
    }

    private var pageCount: Int { pages.count + 1 }

    var body: some View {
        let shouldRenderSubpages = canPage && (coordinator.currentPageIndex > 0 || coordinator.pagingProgress > 0)
        // 前后半段互补淡入淡出，前半段主画布归零，后半段功能页显现。
        let fade = min(1, max(0, coordinator.pagingProgress))
        let outgoingOpacity = max(0, 1 - fade * 2)
        let incomingOpacity = max(0, fade * 2 - 1)
        // 仅允许当前半区归属页保留不透明度，避免相邻页在切页边界残留可见度。
        let mainIsCurrent = isDisplayedPage(0)
        ZStack(alignment: .topLeading) {
            main
                .frame(width: pageSize.width, height: pageSize.height, alignment: .top)
                .opacity(Double(mainIsCurrent ? outgoingOpacity : 0))
                .allowsHitTesting(mainIsCurrent)

            if shouldRenderSubpages {
                ForEach(Array(pages.enumerated()), id: \.element.id) { offset, descriptor in
                    let pageIsCurrent = isDisplayedPage(offset + 1)
                    pageContent(descriptor)
                        .frame(width: pageSize.width, height: pageSize.height, alignment: .top)
                        .opacity(Double(pageIsCurrent ? incomingOpacity : 0))
                        .accessibilityHidden(!pageIsCurrent)
                        .allowsHitTesting(coordinator.currentPageIndex == offset + 1 && !coordinator.isPaging)
                }
            }
        }
        .frame(width: pageSize.width, height: pageSize.height, alignment: .topLeading)
        .contentShape(Rectangle())
        // 全屏纵向收起手势与子视图并发处理，由 serveVerticalPan 约束滑动方向。
        .simultaneousGesture(canvasGesture)
        .onChange(of: dragGestureActive) { wasActive, isActive in
            if isActive {
                dragSettledDown = false
            } else if wasActive && !dragSettledDown {
                scheduleCancelledDragRecovery()
            }
        }
        .onChange(of: coordinator.phase) { _, phase in
            if phase != .expanded {
                if dragOwner != .idle { dragOwner = .idle }
                if !dragSettledDown { dragSettledDown = true }
            }
        }
        .onChange(of: isInteractionEnabled) { _, enabled in
            if !enabled {
                if dragOwner != .idle { dragOwner = .idle }
                if !dragSettledDown { dragSettledDown = true }
                coordinator.cancelBounceForNewDrag()
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active {
                dragOwner = .idle
                dragSettledDown = true
                coordinator.cancelInteractiveGestureAndRestoreExpanded(animated: false)
            }
        }
    }

    private func isDisplayedPage(_ index: Int) -> Bool {
        Int(coordinator.pagingProgress.rounded()) == index
    }

    private var canvasGesture: some Gesture {
        DragGesture(minimumDistance: PlayerPagingMetrics.deadZone, coordinateSpace: .global)
            .updating($dragGestureActive) { _, active, _ in active = true }
            .onChanged { value in
                gestureGeneration &+= 1
                serveVerticalPan(value)
            }
            .onEnded { value in
                gestureGeneration &+= 1
                dragSettledDown = true
                // 同步复位手势归属，避免异步取消逻辑与收起动画竞争。
                defer { dragOwner = .idle }

                switch dragOwner {
                case .vertical:
                    let releaseVelocity = max(max(0, value.velocity.height), verticalVelocityTracker.velocity())
                    verticalVelocityTracker.reset()
                    coordinator.endVerticalDrag(
                        effectiveY: PlayerVerticalDragMetrics.effectiveDisplacement(value.translation.height),
                        screenHeight: verticalDismissDistance,
                        effectivePredictedY: PlayerVerticalDragMetrics.effectiveDisplacement(
                            value.predictedEndTranslation.height),
                        velocityY: releaseVelocity
                    )
                case .idle:
                    verticalVelocityTracker.reset()
                    // 手势未认领任何方向：只有正处于未完成的翻页中才需要归位。
                    if coordinator.isPaging
                        || coordinator.pagingProgress != CGFloat(coordinator.currentPageIndex) {
                        coordinator.cancelInteractiveGestureAndRestoreExpanded(animated: true)
                    }
                }
            }
    }

    /// 仅处理纵向下滑收起手势。
    private func serveVerticalPan(_ value: DragGesture.Value) {
        guard isInteractionEnabled, coordinator.phase == .expanded,
              !coordinator.isLyricsPresented,
              !AudioPlayerService.shared.abLoopUserScrubbing,
              (dragOwner == .vertical || coordinator.cardProgress >= 0.95),
              coordinator.horizontalProgress <= 0 else { return }

        // 新拖动开始时取消进行中的回弹动画。
        coordinator.cancelBounceForNewDrag()

        guard PlayerVerticalDragMetrics.effectiveDisplacement(value.translation.height) > 0,
              value.translation.height >= abs(value.translation.width) * 1.5 else { return }

        dragOwner = .vertical
        verticalVelocityTracker.record(value.translation.height, time: value.time.timeIntervalSinceReferenceDate)
        var transaction = Transaction()
        transaction.animation = nil
        withTransaction(transaction) {
            coordinator.updateVerticalDrag(
                effectiveY: PlayerVerticalDragMetrics.effectiveDisplacement(value.translation.height),
                screenHeight: verticalDismissDistance
            )
        }
    }

    private func scheduleCancelledDragRecovery() {
        let generation = gestureGeneration
        DispatchQueue.main.async { [self] in
            guard gestureGeneration == generation else { return }
            if dragOwner != .idle || coordinator.isPaging
                || (coordinator.phase == .expanded && !dragSettledDown) {
                dragOwner = .idle
                dragSettledDown = true
                coordinator.cancelInteractiveGestureAndRestoreExpanded(animated: true)
            }
        }
    }
}

// MARK: - 功能页切换入口
/// 主画布右缘切页入口按钮，视觉尺寸与触控热区独立配置。
struct PlayerEdgeChevronBadge: View {
    let systemName: String
    let accessibilityKey: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(NeiroTheme.textTertiary.opacity(0.68))
                .frame(width: 14, height: 28)
                .contentShape(Rectangle())
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(NeiroLocalization.string(accessibilityKey))
    }
}

// MARK: - 功能页占位

/// 供无实体视图或测试时使用的占位组件。
struct PlayerFeaturePagePlaceholder: View {
    let descriptor: PlayerPageDescriptor
    var tint: Color = NeiroTheme.mediaSecondary

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: descriptor.icon)
                .font(.system(size: 34, weight: .regular))
                .accessibilityHidden(true)
            Text(descriptor.title)
                .font(.headline)
            Text("功能页尚未接入")
                .font(.footnote)
        }
        .foregroundStyle(tint)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(descriptor.title)
    }
}

// MARK: - 偏好设置存取

enum PlayerPreferencesKeys {
    static let pagingEnabled = "playerPagingEnabled"
    static let halfSheetPanelEnabled = "playerHalfSheetEnabled"
    static let pageOrder = "playerPageOrder"
    static let disabledPages = "playerDisabledPages"
    static let seekStepSeconds = "neiro.audioPreferences.seekStepSeconds"
    static let sleepFadeOutEnabled = "neiro.audioPreferences.sleepFadeOutEnabled"
    static let rewindOnInterruption = "neiro.audioPreferences.rewindOnInterruption"
    static let systemVolumeEnabled = "neiro.audioPreferences.systemVolumeEnabled"
    static let blockSpeakerPlayback = "neiro.audioPreferences.blockSpeakerPlayback"

    static let supportedSeekSteps: [Int] = [5, 15, 30]

    static func normalizedSeekStep(_ value: Int) -> Int {
        supportedSeekSteps.contains(value) ? value : 15
    }
}

enum PlayerPagePreferences {
    static let defaultPageOrder: [PlayerPage] = PlayerPage.allCases

    static func orderedPages(from orderString: String?) -> [PlayerPage] {
        guard let orderString, !orderString.isEmpty else { return defaultPageOrder }
        let ids = orderString.split(separator: ",").map(String.init)
        var result: [PlayerPage] = []
        for id in ids {
            if let page = PlayerPage(rawValue: id), !result.contains(page) {
                result.append(page)
            }
        }
        for page in PlayerPage.allCases where !result.contains(page) {
            result.append(page)
        }
        return result
    }

    static func disabledPages(from disabledString: String?) -> Set<PlayerPage> {
        guard let disabledString, !disabledString.isEmpty else { return [] }
        let ids = disabledString.split(separator: ",").map(String.init)
        return Set(ids.compactMap { PlayerPage(rawValue: $0) })
    }

    static func activeDescriptors(orderString: String?,
                                  disabledString: String?,
                                  isPagingEnabled: Bool) -> [PlayerPageDescriptor] {
        guard isPagingEnabled else { return [] }
        let order = orderedPages(from: orderString)
        let disabled = disabledPages(from: disabledString)
        return order.filter { !disabled.contains($0) }.map { PlayerPageDescriptor(page: $0) }
    }
}
