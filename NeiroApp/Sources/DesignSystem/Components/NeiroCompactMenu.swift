import SwiftUI
import UIKit

enum NeiroMenuMetrics {
    static let minimumWidth: CGFloat = 140
    static let workMinimumWidth: CGFloat = 230
}

/// 按横竖屏约束紧凑锚定菜单的最大尺寸比例，避免长列表铺满画面导致误触。
struct NeiroMenuSizePolicy: Equatable {
    var portraitMaxWidth: CGFloat? = nil
    var portraitMaxWidthFraction: CGFloat? = nil
    var portraitMaxHeight: CGFloat? = nil
    var portraitMaxHeightFraction: CGFloat? = nil
    var landscapeMaxWidth: CGFloat? = nil
    var landscapeMaxWidthFraction: CGFloat? = nil
    var landscapeMaxHeight: CGFloat? = nil
    var landscapeMaxHeightFraction: CGFloat? = nil

    static let `default` = NeiroMenuSizePolicy()

    /// 全屏视频「选集」浮窗上限：竖屏约 70% 宽 × 42% 高（5~6 集），横屏约 38% 宽 × 68% 高（4~5 集）。
    static let fullscreenEpisodes = NeiroMenuSizePolicy(
        portraitMaxWidth: 260,
        portraitMaxWidthFraction: 0.70,
        portraitMaxHeight: 280,
        portraitMaxHeightFraction: 0.42,
        landscapeMaxWidth: 270,
        landscapeMaxWidthFraction: 0.38,
        landscapeMaxHeight: 220,
        landscapeMaxHeightFraction: 0.68
    )

    func resolveMaximumWidth(available: CGSize) -> CGFloat {
        let isLandscape = available.width > available.height
        let cap = isLandscape ? landscapeMaxWidth : portraitMaxWidth
        let fraction = isLandscape ? landscapeMaxWidthFraction : portraitMaxWidthFraction
        var limit = available.width
        if let cap { limit = min(limit, cap) }
        if let fraction { limit = min(limit, available.width * fraction) }
        return max(NeiroMenuMetrics.minimumWidth, min(available.width, limit))
    }

    func resolveMaximumHeight(available: CGSize, placementMaxHeight: CGFloat) -> CGFloat {
        let isLandscape = available.width > available.height
        let cap = isLandscape ? landscapeMaxHeight : portraitMaxHeight
        let fraction = isLandscape ? landscapeMaxHeightFraction : portraitMaxHeightFraction
        var limit = placementMaxHeight
        if let cap { limit = min(limit, cap) }
        if let fraction { limit = min(limit, available.height * fraction) }
        return max(44, min(placementMaxHeight, limit))
    }
}

/// 复制、屏蔽动作收紧内边距，所有动作组共用一块玻璃底板。
enum NeiroMenuAppearance: Equatable {
    case standard
    case compactActions
}

/// 待执行动作只属于一代菜单；取消、重新呈现和来源失效都会隔离旧回调。
struct NeiroMenuPresentationState {
    struct Completion {
        let isPresented: Bool
        let action: (() -> Void)?
    }

    private enum Phase { case idle, presented, dismissing }
    private var phase: Phase = .idle
    private var pendingAction: (() -> Void)?
    private(set) var generation: UInt64 = 0

    var isPresented: Bool { phase == .presented }
    var isDismissing: Bool { phase == .dismissing }

    @discardableResult
    mutating func present() -> Bool {
        guard phase != .dismissing else { return false }
        if phase == .idle {
            generation &+= 1
            phase = .presented
        }
        return true
    }

    @discardableResult
    mutating func dismiss(generation expected: UInt64, action: (() -> Void)? = nil) -> Bool {
        guard generation == expected, phase == .presented else { return false }
        pendingAction = action
        phase = .dismissing
        return true
    }

    mutating func complete(generation expected: UInt64, cancelled: Bool) -> Completion? {
        // 系统外部关闭可能先通知转场完成，再回写 SwiftUI Binding；两种顺序都有效。
        guard generation == expected, phase != .idle else { return nil }
        let action = pendingAction
        pendingAction = nil
        if cancelled {
            generation &+= 1
            phase = .presented
            return Completion(isPresented: true, action: nil)
        }
        phase = .idle
        return Completion(isPresented: false, action: action)
    }

    mutating func invalidate() {
        generation &+= 1
        pendingAction = nil
        phase = .idle
    }
}

/// 普通菜单由内容决定宽度；排序等选择菜单可显式加入 Divider。
struct NeiroCompactMenu<Label: View, Content: View>: View {
    private let minHitWidth: CGFloat
    private let minHitHeight: CGFloat
    private let sizePolicy: NeiroMenuSizePolicy
    private let initialScrollID: String?
    private let onPresentedChange: ((Bool) -> Void)?
    @ViewBuilder let content: Content
    @ViewBuilder let label: Label
    @State private var isPresented = false

    init(
        minHitWidth: CGFloat = 44,
        minHitHeight: CGFloat = 44,
        sizePolicy: NeiroMenuSizePolicy = .default,
        initialScrollID: String? = nil,
        onPresentedChange: ((Bool) -> Void)? = nil,
        @ViewBuilder content: () -> Content,
        @ViewBuilder label: () -> Label
    ) {
        self.minHitWidth = minHitWidth
        self.minHitHeight = minHitHeight
        self.sizePolicy = sizePolicy
        self.initialScrollID = initialScrollID
        self.onPresentedChange = onPresentedChange
        self.content = content()
        self.label = label()
    }

    var body: some View {
        Button { isPresented = true } label: {
            label
                .frame(minWidth: minHitWidth, minHeight: minHitHeight)
                .contentShape(Rectangle())
        }
            .buttonStyle(.plain)
            .neiroCompactPopover(isPresented: $isPresented, sizePolicy: sizePolicy,
                                 initialScrollID: initialScrollID) { content }
            .onChange(of: isPresented) { _, presented in
                onPresentedChange?(presented)
            }
            .onDisappear {
                if isPresented {
                    isPresented = false
                    onPresentedChange?(false)
                }
            }
    }
}

private struct NeiroMenuActionKey: EnvironmentKey {
    static let defaultValue: (@escaping () -> Void) -> Void = { $0() }
}

private struct NeiroMenuAppearanceKey: EnvironmentKey {
    static let defaultValue = NeiroMenuAppearance.standard
}

extension EnvironmentValues {
    var neiroMenuAppearance: NeiroMenuAppearance {
        get { self[NeiroMenuAppearanceKey.self] }
        set { self[NeiroMenuAppearanceKey.self] = newValue }
    }

    var neiroMenuAction: (@escaping () -> Void) -> Void {
        get { self[NeiroMenuActionKey.self] }
        set { self[NeiroMenuActionKey.self] = newValue }
    }
}

/// 紧凑弹出菜单项按钮，支持本地化键与非本地化纯文本标题。
struct NeiroMenuButton: View {
    /// 标题来源：本地化键，或原样显示的运行时文本。
    private enum Title {
        case key(LocalizedStringKey)
        case verbatim(String)
    }

    private let title: Title
    let systemImage: String?
    var isSelected: Bool? = nil
    var role: ButtonRole? = nil
    var isLoading = false
    var centersLabel = false
    var trailingImage = false
    var singleLineTruncated = false
    let action: () -> Void
    @Environment(\.neiroMenuAction) private var performAction
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.neiroMenuAppearance) private var appearance
    @ScaledMetric(relativeTo: .body) private var iconWidth = 22.0

    init(_ title: LocalizedStringKey, systemImage: String? = nil, isSelected: Bool? = nil,
         role: ButtonRole? = nil, isLoading: Bool = false, centersLabel: Bool = false, trailingImage: Bool = false,
         singleLineTruncated: Bool = false, action: @escaping () -> Void) {
        self.init(title: .key(title), systemImage: systemImage, isSelected: isSelected, role: role,
                  isLoading: isLoading, centersLabel: centersLabel, trailingImage: trailingImage,
                  singleLineTruncated: singleLineTruncated, action: action)
    }

    /// 原样显示标题文本，不进行本地化查表。
    init(verbatim title: String, systemImage: String? = nil, isSelected: Bool? = nil,
         role: ButtonRole? = nil, isLoading: Bool = false, centersLabel: Bool = false, trailingImage: Bool = false,
         singleLineTruncated: Bool = false, action: @escaping () -> Void) {
        self.init(title: .verbatim(title), systemImage: systemImage, isSelected: isSelected, role: role,
                  isLoading: isLoading, centersLabel: centersLabel, trailingImage: trailingImage,
                  singleLineTruncated: singleLineTruncated, action: action)
    }

    private init(title: Title, systemImage: String?, isSelected: Bool?, role: ButtonRole?,
                 isLoading: Bool, centersLabel: Bool, trailingImage: Bool, singleLineTruncated: Bool,
                 action: @escaping () -> Void) {
        self.title = title
        self.systemImage = systemImage
        self.isSelected = isSelected
        self.role = role
        self.isLoading = isLoading
        self.centersLabel = centersLabel
        self.trailingImage = trailingImage
        self.singleLineTruncated = singleLineTruncated
        self.action = action
    }

    /// 两种标题共用同一排版与无障碍文案，避免只改渲染却漏掉无障碍名称。
    private var titleText: Text {
        switch title {
        case .key(let key): return Text(key)
        case .verbatim(let value): return Text(verbatim: value)
        }
    }

    var body: some View {
        Button(role: role) { performAction(action) } label: {
            HStack(spacing: 10) {
                HStack(alignment: .center, spacing: 10) {
                    if let systemImage, !trailingImage {
                        Image(systemName: systemImage)
                            .frame(width: iconWidth, height: iconWidth)
                            .accessibilityHidden(true)
                    }
                    if singleLineTruncated {
                        titleText
                            .lineLimit(1)
                            .truncationMode(.middle)
                    } else {
                        titleText
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: centersLabel || isSelected == nil ? .infinity : nil,
                       alignment: centersLabel ? .center : .leading)
                if let systemImage, trailingImage {
                    Image(systemName: systemImage)
                        .frame(width: iconWidth, height: iconWidth)
                        .accessibilityHidden(true)
                }
                if !centersLabel, isSelected != nil { Spacer(minLength: 0) }
                if let isSelected {
                    Image(systemName: "checkmark")
                        .font(.body.weight(.semibold))
                        .frame(width: iconWidth, height: iconWidth)
                        .opacity(isSelected && !isLoading ? 1 : 0)
                        .overlay {
                            if isLoading { ProgressView() }
                        }
                        .accessibilityHidden(true)
                }
            }
            .font(.body)
            .symbolRenderingMode(.monochrome)
            .foregroundStyle(role == .destructive ? NeiroTheme.dangerText : Color.primary)
            .padding(.horizontal, 14)
            .modifier(NeiroMenuActionSurface(appearance: appearance))
            .contentShape(Rectangle())
            .opacity(isEnabled ? 1 : 0.4)
        }
        .buttonStyle(NeiroMenuPressStyle())
        .accessibilityLabel(titleText)
        .accessibilityValue(isSelected == true ? "已选中" : "")
        .accessibilityAddTraits(isSelected == true ? .isSelected : [])
    }
}

/// 只安排动作行的内容与触区，玻璃由整个动作组绘制。
struct NeiroMenuActionSurface: ViewModifier {
    let appearance: NeiroMenuAppearance

    func body(content: Content) -> some View {
        content
            .padding(.vertical, appearance == .compactActions ? 6 : 8)
            .frame(minHeight: 44)
    }
}

private struct NeiroMenuPressStyle: ButtonStyle {
    @Environment(\.neiroMenuAppearance) private var appearance

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(appearance == .compactActions && configuration.isPressed ? 0.72 : 1)
    }
}

/// 动作组只绘制一块玻璃，连续动作之间不出现独立圆角或透明缝隙。
struct NeiroMenuContainerSurface: ViewModifier {
    func body(content: Content) -> some View {
        content.neiroPanelSurface(cornerRadius: NativePanelMetrics.menuCornerRadius)
    }
}

/// 名称全文与操作共用排版，预览表面及可用高度由呈现器统一约束。
struct NeiroMenuNamePreview: View {
    let name: String

    init(_ name: String) { self.name = name }

    var body: some View {
        Text(name)
            .font(.subheadline)
            .foregroundStyle(.primary)
            .lineLimit(nil)
            .multilineTextAlignment(.leading)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .frame(minHeight: 44, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("neiro-menu-name-preview")
    }
}

private struct NeiroWorkTitleContextMenuModifier: ViewModifier {
    let title: String
    let sourceID: String?

    private var copyableSourceID: String? {
        guard let value = sourceID?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else { return nil }
        return value
    }

    func body(content: Content) -> some View {
        let sourceID = copyableSourceID
        content.neiroCompactContextMenu(appearance: .compactActions) {
            NeiroMenuButton("复制标题", systemImage: "doc.on.doc", centersLabel: true) {
                ClipboardFeedback.copy(title, message: "已复制标题")
            }
            let copyTitle = Work.isRealCatalogCode(sourceID) ? "复制 RJ 号" : "复制编号"
            let copiedMsg = Work.isRealCatalogCode(sourceID) ? "已复制 RJ 号" : "已复制编号"
            NeiroMenuButton(LocalizedStringKey(copyTitle), systemImage: "link.badge.plus", centersLabel: true) {
                if let sourceID { ClipboardFeedback.copy(sourceID, message: copiedMsg) }
            }
            .disabled(sourceID == nil)
        } preview: {
            NeiroMenuNamePreview(title)
        }
    }
}

/// 触摸可以覆盖整行，但预览仍应从被操作的文字区域展开。
private struct NeiroMenuSourceAnchorKey: PreferenceKey {
    static var defaultValue: Anchor<CGRect>? { nil }

    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        if let next = nextValue() { value = next }
    }
}

/// 按各项固有宽度统一行宽，并服从当前窗口的宽度约束。
private struct NeiroMenuLayout: Layout {
    let maximumWidth: CGFloat
    let minimumWidth: CGFloat

    private func width(for subviews: Subviews, proposal: ProposedViewSize) -> CGFloat {
        let natural = subviews.map { $0.sizeThatFits(.unspecified).width }.max() ?? 44
        let proposedWidth = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? maximumWidth
        let limit = max(44, min(maximumWidth, proposedWidth))
        return min(max(minimumWidth, natural), limit)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = width(for: subviews, proposal: proposal)
        let height = subviews.reduce(CGFloat.zero) {
            $0 + $1.sizeThatFits(ProposedViewSize(width: width, height: nil)).height
        }
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for subview in subviews {
            let proposal = ProposedViewSize(width: bounds.width, height: nil)
            let height = subview.sizeThatFits(proposal).height
            subview.place(at: CGPoint(x: bounds.minX, y: y), anchor: .topLeading, proposal: proposal)
            y += height
        }
    }
}

/// 按固有尺寸显示动作项，仅在可用高度不足时滚动。
struct NeiroCompactMenuContent<Content: View>: View {
    var maximumWidth: CGFloat = 320
    var maximumHeight: CGFloat = .infinity
    var minimumWidth: CGFloat = NeiroMenuMetrics.minimumWidth
    var verticalPadding: CGFloat = 6
    var initialScrollID: String? = nil
    @ViewBuilder let content: Content

    var body: some View {
        FittingViewportLayout(maximumWidth: maximumWidth, maximumHeight: maximumHeight,
                              minimumWidth: 44, minimumHeight: 44) {
            ViewThatFits(in: .vertical) {
                menuRows
                ScrollViewReader { proxy in
                    ScrollView(.vertical) {
                        menuRows
                    }
                    .scrollIndicators(.hidden)
                    .scrollBounceBehavior(.basedOnSize)
                    .task(id: initialScrollID) {
                        guard let targetID = initialScrollID else { return }
                        try? await Task.sleep(for: .milliseconds(16))
                        guard !Task.isCancelled else { return }
                        proxy.scrollTo(targetID, anchor: .center)
                    }
                }
            }
        }
    }

    private var menuRows: some View {
        NeiroMenuLayout(maximumWidth: maximumWidth, minimumWidth: minimumWidth) { content }
            .padding(.vertical, verticalPadding)
    }
}

/// 将点击菜单交给唯一的锚定呈现层，来源按钮保留原有交互和辅助信息。
private struct NeiroCompactPopoverModifier<MenuContent: View>: ViewModifier {
    @Binding var isPresented: Bool
    var preview: AnyView? = nil
    var presentationStyle = NeiroMenuPresentationStyle.anchored
    var appearance = NeiroMenuAppearance.standard
    var sizePolicy = NeiroMenuSizePolicy.default
    var initialScrollID: String? = nil
    @ViewBuilder let menuContent: MenuContent

    func body(content: Content) -> some View {
        content
            .backgroundPreferenceValue(NeiroMenuSourceAnchorKey.self) { anchor in
                GeometryReader { proxy in
                    let source = anchor.map { proxy[$0] } ?? CGRect(origin: .zero, size: proxy.size)
                    NeiroAnchoredMenuPresenter(isPresented: $isPresented, preview: preview,
                                               presentationStyle: presentationStyle, appearance: appearance,
                                               sizePolicy: sizePolicy, initialScrollID: initialScrollID) { menuContent }
                        .frame(width: source.width, height: source.height)
                        .position(x: source.midX, y: source.midY)
                }
                .allowsHitTesting(false)
            }
    }
}

/// 普通点按与长按共享互斥触发器，菜单关闭由同一锚定呈现桥处理。
private struct NeiroCompactContextMenuModifier<MenuContent: View>: ViewModifier {
    let onOpen: (() -> Void)?
    var preview: AnyView? = nil
    var appearance = NeiroMenuAppearance.standard
    @ViewBuilder let menuContent: MenuContent
    @State private var isPresented = false

    func body(content: Content) -> some View {
        let source = content.neiroContextActivation(onOpen: onOpen) { isPresented = true }
            .accessibilityElement(children: .combine)
        Group {
            if let onOpen {
                source.accessibilityAddTraits(.isButton).accessibilityAction(.default) { onOpen() }
            } else {
                source
            }
        }
        .accessibilityAction(named: Text("更多操作")) { isPresented = true }
        .neiroCompactPopover(isPresented: $isPresented, preview: preview, presentationStyle: .text,
                             appearance: appearance) { menuContent }
    }
}

extension View {
    func neiroWorkTitleContextMenu(title: String, sourceID: String?) -> some View {
        modifier(NeiroWorkTitleContextMenuModifier(title: title, sourceID: sourceID))
    }

    func neiroMenuSourceAnchor() -> some View {
        anchorPreference(key: NeiroMenuSourceAnchorKey.self, value: .bounds) { $0 }
    }

    func neiroCompactPopover<Content: View>(isPresented: Binding<Bool>,
                                           preview: AnyView? = nil,
                                           presentationStyle: NeiroMenuPresentationStyle = .anchored,
                                           appearance: NeiroMenuAppearance = .standard,
                                           sizePolicy: NeiroMenuSizePolicy = .default,
                                           initialScrollID: String? = nil,
                                           @ViewBuilder content: () -> Content) -> some View {
        modifier(NeiroCompactPopoverModifier(isPresented: isPresented, preview: preview,
                                             presentationStyle: presentationStyle, appearance: appearance,
                                             sizePolicy: sizePolicy, initialScrollID: initialScrollID,
                                             menuContent: content))
    }

    func neiroCompactContextMenu<Content: View>(onOpen: (() -> Void)? = nil,
                                               appearance: NeiroMenuAppearance = .standard,
                                               @ViewBuilder content: () -> Content) -> some View {
        modifier(NeiroCompactContextMenuModifier(onOpen: onOpen, appearance: appearance, menuContent: content))
    }

    func neiroCompactContextMenu<Content: View, Preview: View>(onOpen: (() -> Void)? = nil,
                                                               appearance: NeiroMenuAppearance = .standard,
                                                               @ViewBuilder content: () -> Content,
                                                               @ViewBuilder preview: () -> Preview) -> some View {
        modifier(NeiroCompactContextMenuModifier(onOpen: onOpen, preview: AnyView(preview()),
                                               appearance: appearance, menuContent: content))
    }
}
