import SwiftUI
import Observation
import UIKit


// MARK: - 协调器

/// 协调当前呈现层的悬浮卡片与关闭回调，按呈现代次隔离延迟清理。
@MainActor @Observable
final class FloatingPanelCoordinator {
    private(set) var isPresented: Bool = false
    private(set) var content: AnyView? = nil
    private(set) var dismissOnOutsideTap: Bool = false
    /// 呈现代次使旧弹层的延迟清理失效，避免清除随后打开的内容。
    private var presentationGeneration: Int = 0

    func present<C: View>(_ content: C, dismissOnOutsideTap: Bool = true) {
        presentationGeneration &+= 1
        self.dismissOnOutsideTap = dismissOnOutsideTap
        self.content = AnyView(content)
        withAnimation(.easeOut(duration: 0.22)) {
            isPresented = true
        }
    }

    var currentPresentationID: Int? { isPresented ? presentationGeneration : nil }

    func dismiss(ifCurrent expectedID: Int) {
        guard currentPresentationID == expectedID else { return }
        dismiss()
    }

    func dismiss() {
        dismiss(onDismiss: nil)
    }

    func dismissFromOutsideTap(ifCurrent expectedID: Int? = nil, onCancel: (() -> Void)? = nil) {
        guard let currentID = currentPresentationID, dismissOnOutsideTap,
              expectedID == nil || expectedID == currentID else { return }
        if let onCancel {
            onCancel()
        } else {
            dismiss()
        }
    }

    func dismiss(onDismiss: (() -> Void)?) {
        let gen = presentationGeneration
        withAnimation(.easeOut(duration: 0.18)) {
            isPresented = false
        }
        // 等消失动画结束再释放内容；期间重新呈现时保留新内容。
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard let self else { return }
            guard self.presentationGeneration == gen, !self.isPresented else { return }
            self.content = nil
            self.dismissOnOutsideTap = false
            onDismiss?()
        }
    }
}


/// 当前卡片的取消入口由卡片提供，宿主背景复用同一动作，不持有跨呈现的回调。
struct FloatingPanelCancellationKey: PreferenceKey {
    static var defaultValue: (() -> Void)? { nil }

    static func reduce(value: inout (() -> Void)?, nextValue: () -> (() -> Void)?) {
        value = nextValue() ?? value
    }
}

/// 外部点击与 VoiceOver 退出共用取消策略，保留嵌套卡片的返回动作。
struct FloatingPanelCancellationModifier: ViewModifier {
    var onCancel: (() -> Void)? = nil
    @Environment(FloatingPanelCoordinator.self) private var coordinator

    func body(content: Content) -> some View {
        let presentationID = coordinator.currentPresentationID
        content
            .preference(key: FloatingPanelCancellationKey.self, value: onCancel)
            .accessibilityAction(.escape) {
                guard let presentationID else { return }
                coordinator.dismissFromOutsideTap(ifCurrent: presentationID, onCancel: onCancel)
            }
    }
}


/// 悬浮弹层的背景、文字与状态配色。
enum FloatingPanelTheme {
    static let secondaryButtonFill = NeiroTheme.controlFill
    static let primaryText = NeiroTheme.textPrimary
    static let secondaryText = NeiroTheme.textSecondary
    static let tertiaryText = NeiroTheme.textTertiary
    static let separator = NeiroTheme.hairline
    @MainActor static var accent: Color { NeiroTheme.accentText }
}


/// 悬浮卡片的共享宽度与圆角约束。
enum NativePanelMetrics {
    static let maxCardWidth: CGFloat = 348
    static let cardCornerRadius: CGFloat = 12
    static let menuCornerRadius: CGFloat = 8
    static let pickerListMaxHeightRatio: CGFloat = 0.68
}


extension View {
    /// 复用共享玻璃表面，避免叠加多层材质采样。
    func neiroPanelSurface(cornerRadius: CGFloat) -> some View {
        neiroGlassSurface(cornerRadius: cornerRadius, interactive: true)
    }
}

@ViewBuilder
private func panelHeader(title: String,
                         leadingAccessory: AnyView? = nil,
                         accessory: AnyView? = nil) -> some View {
    ZStack {
        // 标题是 String（调用方常需拼串），在边界统一解析；对已解析文本幂等。
        Text(title.neiroLocalized)
            .font(.title3.weight(.semibold))
            .foregroundStyle(FloatingPanelTheme.primaryText)
            .multilineTextAlignment(.center)
            .lineLimit(2)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, leadingAccessory == nil && accessory == nil ? 0 : 44)
            .frame(maxWidth: .infinity)
        HStack(spacing: 8) {
            if let leadingAccessory { leadingAccessory }
            Spacer(minLength: 0)
            if let accessory { accessory }
        }
    }
    .frame(minHeight: 44)
    .padding(.horizontal, 12)
    .padding(.top, 12)
    .padding(.bottom, 12)
}


/// 在悬浮层中展示按内容尺寸收缩的动作列表。
struct NativeActionMenu<Content: View>: View {
    var width: CGFloat = .infinity
    var minimumWidth: CGFloat = NeiroMenuMetrics.minimumWidth
    @ViewBuilder let content: Content
    @Environment(\.panelAvailableWidth) private var availableWidth
    @Environment(\.panelVisibleHeight) private var visibleHeight

    var body: some View {
        let w = min(max(0, availableWidth - 32), width)
        NeiroCompactMenuContent(maximumWidth: w, maximumHeight: visibleHeight - 32,
                                minimumWidth: minimumWidth) {
            content
        }
        .neiroPanelSurface(cornerRadius: NativePanelMetrics.menuCornerRadius)
        .modifier(FloatingPanelCancellationModifier())
        .transition(.opacity)
    }
}


/// 三段内容始终挂在同一宿主；调整可见高度时不切换输入控件所在的视图分支。
struct FittingPanelSections<Header: View, Content: View, Footer: View>: UIViewControllerRepresentable {
    let width: CGFloat
    let maximumHeight: CGFloat
    var maximumContentHeight: CGFloat = .infinity
    @ViewBuilder let header: Header
    @ViewBuilder let content: Content
    @ViewBuilder let footer: Footer

    func makeUIViewController(context: Context) -> FittingPanelSectionsController {
        let controller = FittingPanelSectionsController()
        updateUIViewController(controller, context: context)
        return controller
    }

    func updateUIViewController(_ controller: FittingPanelSectionsController, context: Context) {
        let environment = context.environment
        controller.overrideUserInterfaceStyle = environment.colorScheme == .dark ? .dark : .light
        controller.update(
            width: width, maximumHeight: maximumHeight, maximumContentHeight: maximumContentHeight,
            header: AnyView(VStack(spacing: 0) { header }.environment(\.self, environment)),
            content: AnyView(VStack(spacing: 0) { content }.environment(\.self, environment)),
            footer: AnyView(VStack(spacing: 0) { footer }.environment(\.self, environment))
        )
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiViewController: FittingPanelSectionsController,
                     context: Context) -> CGSize? {
        uiViewController.fittingSize(for: proposal.width)
    }
}

/// 带标题与页脚的悬浮表单，复用固定输入树以保持键盘焦点。
struct CompactFormPanel<Content: View>: View {
    var title: String
    var onClose: (() -> Void)? = nil
    var leadingAccessory: AnyView? = nil
    var footer: AnyView? = nil
    @ViewBuilder let content: Content
    @Environment(\.horizontalSizeClass) private var hSize
    @Environment(\.verticalSizeClass) private var vSize
    @Environment(\.panelAvailableWidth) private var availableWidth
    @Environment(\.panelVisibleHeight) private var visibleHeight

    init(title: String, onClose: (() -> Void)? = nil, leadingAccessory: AnyView? = nil,
         footer: AnyView? = nil, @ViewBuilder content: () -> Content) {
        self.title = title
        self.onClose = onClose
        self.leadingAccessory = leadingAccessory
        self.footer = footer
        self.content = content()
    }

    var body: some View {
        let cardW = PanelSizing.compactWidth(h: hSize, v: vSize, available: availableWidth)
        FittingPanelSections(width: cardW, maximumHeight: visibleHeight) {
            panelHeader(title: title, leadingAccessory: leadingAccessory)
        } content: {
            content
                .padding(.horizontal, 20)
                .padding(.bottom, footer == nil ? 20 : 16)
        } footer: {
            if let footer {
                footer.padding(.horizontal, 20).padding(.bottom, 20)
            }
        }
        .frame(width: cardW)
        .neiroPanelSurface(cornerRadius: NativePanelMetrics.cardCornerRadius)
        .modifier(FloatingPanelCancellationModifier(onCancel: onClose))
        .transition(.opacity)
    }
}


/// 按可见高度展示选择内容；头尾无法容纳时允许整卡滚动。
struct ScrollablePickerPanel<Fixed: View, Content: View>: View {
    var title: String
    var onClose: (() -> Void)? = nil
    var headerAccessory: AnyView? = nil
    var footer: AnyView? = nil
    /// 内容高度上限；头尾占用空间和键盘遮挡仍由共享宿主扣除。
    var listMaxHeight: CGFloat? = nil
    @ViewBuilder let fixed: Fixed
    @ViewBuilder let content: Content
    @Environment(\.panelVisibleHeight) private var visibleHeight
    @Environment(\.panelAvailableWidth) private var availableWidth

    init(title: String,
         onClose: (() -> Void)? = nil,
         headerAccessory: AnyView? = nil,
         footer: AnyView? = nil,
         listMaxHeight: CGFloat? = nil,
         @ViewBuilder fixed: () -> Fixed,
         @ViewBuilder content: () -> Content) {
        self.title = title
        self.onClose = onClose
        self.headerAccessory = headerAccessory
        self.footer = footer
        self.listMaxHeight = listMaxHeight
        self.fixed = fixed()
        self.content = content()
    }

    var body: some View {
        let cardW = min(max(0, availableWidth - 32), NativePanelMetrics.maxCardWidth)
        FittingPanelSections(width: cardW, maximumHeight: visibleHeight,
                             maximumContentHeight: listMaxHeight ?? 360) {
            panelHeader(title: title, accessory: headerAccessory)
            fixed
        } content: {
            content.padding(.bottom, footer == nil ? 16 : 0)
        } footer: {
            if let footer {
                FloatingPanelTheme.separator
                    .frame(height: 0.5)
                    .padding(.horizontal, 20)
                footer
                    .padding(.top, 12)
                    .padding(.bottom, 16)
            }
        }
        .frame(width: cardW)
        .neiroPanelSurface(cornerRadius: NativePanelMetrics.cardCornerRadius)
        .modifier(FloatingPanelCancellationModifier(onCancel: onClose))
        .transition(.opacity)
    }
}


/// 具有明确启用、按下与禁用状态的主要操作按钮样式。
struct CompactPrimaryActionStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    var width: CGFloat? = nil
    var cornerRadius: CGFloat = NeiroLayout.controlCornerRadius

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.body.weight(.bold))
            .foregroundStyle(isEnabled ? Color.white : FloatingPanelTheme.tertiaryText)
            .frame(width: width)
            .frame(minHeight: 44)
            .padding(.horizontal, width == nil ? 24 : 0)
            .background(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(isEnabled ? NeiroTheme.accentCrimson : FloatingPanelTheme.secondaryButtonFill)
            )
            .opacity(configuration.isPressed ? 0.85 : 1)
    }
}

/// 紧凑次要操作按钮样式，保持与主要操作一致的字号、字重与触控区域。
struct CompactSecondaryActionStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.body.weight(.bold))
            .foregroundStyle(isEnabled ? FloatingPanelTheme.secondaryText : FloatingPanelTheme.tertiaryText)
            .frame(minHeight: 44)
            .padding(.horizontal, 24)
            .background(FloatingPanelTheme.secondaryButtonFill,
                        in: RoundedRectangle(cornerRadius: NeiroLayout.controlCornerRadius, style: .continuous))
            .opacity(configuration.isPressed ? 0.72 : 1)
    }
}


/// 居中呈现卡片，背景与外部取消由宿主提供。
struct FloatingPanelCard<Content: View>: View {
    var maxWidth: CGFloat = NativePanelMetrics.maxCardWidth
    var onClose: (() -> Void)? = nil
    @ViewBuilder let content: Content
    @Environment(\.panelAvailableWidth) private var availableWidth
    @Environment(\.panelVisibleHeight) private var visibleHeight

    var body: some View {
        let cardW = min(max(0, availableWidth - 32), maxWidth)
        VStack(spacing: 0) {
            content
        }
        .padding(20)
        .frame(maxWidth: .infinity)
        .frame(width: cardW)
        .neiroPanelSurface(cornerRadius: NativePanelMetrics.cardCornerRadius)
        .modifier(FloatingPanelCancellationModifier(onCancel: onClose))
        .transition(.opacity)
    }
}


/// 承载当前层的悬浮卡片，统一隔离背景交互并处理键盘位置。
struct FloatingPanelHost: View {
    @Environment(FloatingPanelCoordinator.self) private var coordinator
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// 所属窗口转换后的宿主局部遮挡位置；nil 表示无交集。
    @State private var keyboardMinYLocal: CGFloat?
    var body: some View {
        GeometryReader { geo in
            let safeAreaTop = geo.safeAreaInsets.top
            let safeAreaBottom = geo.safeAreaInsets.bottom
            let placement = PanelPlacement.compute(
                keyboardMinYLocal: keyboardMinYLocal,
                hostHeight: geo.size.height,
                safeAreaTop: safeAreaTop,
                safeAreaBottom: safeAreaBottom
            )
            ZStack {
                if let presentationID = coordinator.currentPresentationID, let content = coordinator.content {
                    // 先测量卡片固有高度再居中移动，避免全屏容器扩张污染测量结果。
                    content
                        .id(presentationID)
                        .fixedSize(horizontal: false, vertical: true)
                        .background {
                            // 卡片内部留白吸收点击，只有卡片外背景执行取消。
                            Color.clear
                                .contentShape(Rectangle())
                                .onTapGesture { }
                                .accessibilityHidden(true)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                        .offset(y: placement.offset)
                        .transition(.opacity)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .backgroundPreferenceValue(FloatingPanelCancellationKey.self) { onCancel in
                if let presentationID = coordinator.currentPresentationID {
                    // 背景固定全屏，不跟随卡片的键盘位移或内容过渡。
                    Color.black.opacity(colorScheme == .dark ? 0.16 : 0.04)
                        .ignoresSafeArea()
                        .contentShape(Rectangle())
                        .onTapGesture {
                            coordinator.dismissFromOutsideTap(ifCurrent: presentationID, onCancel: onCancel)
                        }
                        .accessibilityHidden(true)
                        .transition(.opacity.animation(.easeInOut(duration: 0.22)))
                }
            }
            .environment(\.panelAvailableWidth, geo.size.width)
            .environment(\.panelVisibleHeight, placement.visibleHeight)
            .background {
                PanelKeyboardObserver { minY, animation in applyKeyboard(minY, animation: animation) }
            }
        }
        // 忽略 keyboard safe area，geo 尺寸稳定；卡片只靠 offset 移动（唯一位移所有者）。
        .ignoresSafeArea(.keyboard, edges: .bottom)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .allowsHitTesting(coordinator.isPresented)
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isModal)
        .accessibilityHidden(!coordinator.isPresented)
    }

    private func applyKeyboard(_ minY: CGFloat?, animation: Animation) {
        if reduceMotion {
            keyboardMinYLocal = minY
        } else {
            withAnimation(animation) { keyboardMinYLocal = minY }
        }
    }
}


/// 引导用户登录的悬浮确认卡。
struct LoginPromptFloatingCard: View {
    let message: String
    let onLogin: () -> Void
    let onCancel: () -> Void

    init(message: String = "此操作需要登录 ASMR.ONE 账户",
         onLogin: @escaping () -> Void, onCancel: @escaping () -> Void) {
        self.message = message
        self.onLogin = onLogin
        self.onCancel = onCancel
    }

    var body: some View {
        CompactFormPanel(title: NeiroLocalization.string("需要登录"), onClose: onCancel) {
            VStack(spacing: 14) {
                Text(message.neiroLocalized)
                    .font(.subheadline)
                    .foregroundStyle(FloatingPanelTheme.secondaryText)
                    .multilineTextAlignment(.center)
                Button { onLogin() } label: {
                    Text("去登录")
                }
                .buttonStyle(CompactPrimaryActionStyle())
            }
            .padding(.top, 4)
            .padding(.bottom, 4)
            .frame(maxWidth: .infinity)
        }
    }
}


/// 校验页码范围并回调跳转的紧凑表单。
struct JumpToPageFloatingCard: View {
    let totalPages: Int
    let onJump: (Int) -> Void
    let onClose: () -> Void

    @State private var jumpInput: String = ""
    @FocusState private var isFocused: Bool

    private var parsed: Int? {
        guard let n = Int(jumpInput), n >= 1, n <= totalPages else { return nil }
        return n
    }

    var body: some View {
        CompactFormPanel(title: NeiroLocalization.string("跳转到页码"), onClose: onClose) {
            VStack(spacing: 16) {
                Text("共 \(max(1, totalPages)) 页")
                    .font(.subheadline)
                    .foregroundStyle(FloatingPanelTheme.secondaryText)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity)
                TextField("输入页码", text: $jumpInput)
                    .keyboardType(.numberPad)
                    .multilineTextAlignment(.leading)
                    .font(.system(size: 18, weight: .medium))
                    .frame(height: 50)
                    .padding(.horizontal, 16)
                    .background(RoundedRectangle(cornerRadius: NeiroLayout.controlCornerRadius, style: .continuous)
                        .fill(FloatingPanelTheme.secondaryButtonFill))
                    .overlay(
                        RoundedRectangle(cornerRadius: NeiroLayout.controlCornerRadius, style: .continuous)
                            .stroke(isFocused ? NeiroTheme.accentText : FloatingPanelTheme.separator, lineWidth: 0.5)
                    )
                    .foregroundStyle(FloatingPanelTheme.primaryText)
                    .focused($isFocused)
                    .onAppear { isFocused = true }
                Text("请输入 1–\(max(1, totalPages)) 之间的页码")
                    .font(.caption)
                    .foregroundStyle(!jumpInput.isEmpty && parsed == nil ? FloatingPanelTheme.accent : FloatingPanelTheme.secondaryText)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity)
                // 在标签内部撑满等分槽位，使按钮背景与命中区域一致。
                HStack(spacing: 12) {
                    Button {
                        onClose()
                    } label: {
                        Text("取消")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(CompactSecondaryActionStyle())
                    .frame(maxWidth: .infinity)
                    Button {
                        if let n = parsed { onJump(n) }
                    } label: {
                        Text("跳转")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(CompactPrimaryActionStyle())
                    .disabled(parsed == nil)
                    .frame(maxWidth: .infinity)
                }
            }
            .padding(.top, 12)
            .padding(.bottom, 8)
            .frame(maxWidth: .infinity)
        }
    }
}


/// 高级搜索浮层，按实际头尾尺寸分配编辑区域。
struct AdvancedSearchPanel<Content: View, Footer: View>: View {
    var title: String
    var onClose: (() -> Void)? = nil
    /// 普通状态下的内容上限，键盘限制由共享分段布局按真实头尾高度计算。
    var scrollMaxHeight: CGFloat = 360
    @ViewBuilder let content: Content
    @ViewBuilder let footer: Footer
    @Environment(\.horizontalSizeClass) private var hSize
    @Environment(\.verticalSizeClass) private var vSize
    @Environment(\.panelAvailableWidth) private var availableWidth
    @Environment(\.panelVisibleHeight) private var visibleHeight

    init(title: String,
         onClose: (() -> Void)? = nil,
         scrollMaxHeight: CGFloat = 360,
         @ViewBuilder content: () -> Content,
         @ViewBuilder footer: () -> Footer) {
        self.title = title
        self.onClose = onClose
        self.scrollMaxHeight = scrollMaxHeight
        self.content = content()
        self.footer = footer()
    }

    var body: some View {
        let cardW = PanelSizing.searchWidth(h: hSize, v: vSize, available: availableWidth)
        FittingPanelSections(width: cardW, maximumHeight: visibleHeight, maximumContentHeight: scrollMaxHeight) {
            panelHeader(title: title)
        } content: {
            content.padding(.horizontal, 20).padding(.vertical, 4)
        } footer: {
            FloatingPanelTheme.separator
                .frame(height: 0.5)
            footer
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
        }
        .frame(width: cardW)
        .neiroPanelSurface(cornerRadius: NativePanelMetrics.cardCornerRadius)
        .modifier(FloatingPanelCancellationModifier(onCancel: onClose))
        .transition(.opacity)
    }
}
