import SwiftUI

/// 共享方向仲裁和展开身份；未传 onOpen 的来源卡保留自己的子导航。
struct SubtitleSwipeDeleteRow<Content: View>: View {
    let id: String
    @Binding private var openID: String?
    let enabled: Bool
    let accessibilityLabel: String
    let onDelete: () -> Void
    let onOpen: (() -> Void)?
    private let content: Content
    @Environment(\.isEnabled) private var isEnabled
    @State private var dragStartOffset: CGFloat?
    @State private var dragTranslation: CGFloat = 0

    init(id: String, openID: Binding<String?>, enabled: Bool = true,
         accessibilityLabel: String, onDelete: @escaping () -> Void,
         onOpen: (() -> Void)? = nil,
         @ViewBuilder content: () -> Content) {
        self.id = id
        _openID = openID
        self.enabled = enabled
        self.accessibilityLabel = accessibilityLabel
        self.onDelete = onDelete
        self.onOpen = onOpen
        self.content = content()
    }

    private var isSwipeOpen: Bool { enabled && openID == id }

    private var cardOffset: CGFloat {
        let origin = dragStartOffset ?? TimelineSwipeLayout.cardOffset(isOpen: isSwipeOpen)
        return min(0, max(TimelineSwipeLayout.cardOffset(isOpen: true), origin + dragTranslation))
    }

    private var revealProgress: Double {
        Double(cardOffset / TimelineSwipeLayout.cardOffset(isOpen: true))
    }

    private var tapDecision: RowInteractionDecision {
        RowInteractionDecision.resolveTap(
            isSwipeOpen: isSwipeOpen,
            isOtherSwipeOpen: openID != nil && openID != id)
    }

    var body: some View {
        ZStack(alignment: .trailing) {
            deletionControls
            content
                .allowsHitTesting(onOpen == nil && tapDecision == .navigate)
                .accessibilityHidden(tapDecision != .navigate)
                .overlay {
                    if tapDecision != .navigate { closeOverlay }
                }
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("subtitle.swipe.\(id)")
                .accessibilityActions {
                    if enabled {
                        Button(accessibilityLabel, action: requestDelete)
                    }
                }
                .background {
                    SubtitleRowInteractionView(isEnabled: isEnabled, canSwipe: enabled,
                                               canSwipeRight: isSwipeOpen,
                                               handlesTap: onOpen != nil || tapDecision != .navigate,
                                               onTap: handleTap, onSwipeChanged: updateSwipe,
                                               onSwipeEnded: finishSwipe)
                        .accessibilityHidden(true)
                }
                .offset(x: cardOffset)
        }
        .clipped()
        .contentShape(Rectangle())
        .onChange(of: enabled, initial: true) { _, enabled in
            if !enabled {
                if openID == id { closeSwipe() }
                dragStartOffset = nil
                dragTranslation = 0
            }
        }
        .onDisappear {
            dragStartOffset = nil
            dragTranslation = 0
            if openID == id { openID = nil }
        }
    }

    private var deletionControls: some View {
        HStack(spacing: 0) {
            HStack(spacing: 2) {
                Circle().frame(width: 2, height: 2)
                Circle().frame(width: 2, height: 2)
            }
            .foregroundStyle(NeiroTheme.textTertiary)
            .frame(width: TimelineSwipeLayout.buttonGap,
                   height: TimelineSwipeLayout.buttonWidth)
            .opacity(revealProgress)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            deleteButton
        }
    }

    private var deleteButton: some View {
        let hitDecision = DeleteHitDecision.resolve(isSwipeOpen: isSwipeOpen && dragStartOffset == nil)
        return Button {
            guard DeleteHitDecision.resolve(isSwipeOpen: isSwipeOpen && dragStartOffset == nil).shouldFireDelete else { return }
            requestDelete()
        } label: {
            Image(systemName: "trash")
                .font(.system(size: 14.5, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 36, height: 36)
                .background(NeiroTheme.destructiveAccent,
                            in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .frame(width: TimelineSwipeLayout.buttonWidth, height: 42)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityIdentifier("subtitle.delete.\(id)")
        .accessibilityHidden(!hitDecision.allowsHitTesting)
        .opacity(revealProgress)
        .allowsHitTesting(hitDecision.allowsHitTesting)
    }

    private func handleTap() {
        guard isEnabled else { return }
        switch tapDecision {
        case .navigate: onOpen?()
        case .closeSelf, .closeOther: closeSwipe()
        default: break
        }
    }

    private var closeOverlay: some View {
        Button(action: closeSwipe) { Color.clear.contentShape(Rectangle()) }
            .buttonStyle(.plain)
            .accessibilityLabel("收起删除操作")
            .accessibilityHint("再次轻点可打开内容")
    }

    private func updateSwipe(_ translation: CGFloat) {
        guard enabled else { return }
        if dragStartOffset == nil {
            dragStartOffset = TimelineSwipeLayout.cardOffset(isOpen: isSwipeOpen)
            if openID != id { openID = nil }
        }
        dragTranslation = translation
    }

    private func finishSwipe(_ translation: CGFloat, cancelled: Bool) {
        guard let origin = dragStartOffset else { return }
        let decision = cancelled ? RowInteractionDecision.none
            : RowInteractionDecision.resolveDrag(translationWidth: translation, translationHeight: 0)
        withAnimation(.easeInOut(duration: 0.2)) {
            switch decision {
            case .open: openID = enabled ? id : nil
            case .close: openID = nil
            default: openID = enabled && origin < 0 ? id : nil
            }
            dragTranslation = 0
            dragStartOffset = nil
        }
    }

    private func requestDelete() {
        guard enabled else { return }
        closeSwipe()
        onDelete()
    }

    private func closeSwipe() {
        withAnimation(.easeInOut(duration: 0.2)) { openID = nil }
    }
}
