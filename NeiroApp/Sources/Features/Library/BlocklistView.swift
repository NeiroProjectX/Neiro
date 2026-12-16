import SwiftUI

struct BlocklistView: View {
    @Environment(BlocklistStore.self) private var blocklist
    @Environment(\.dismiss) private var dismiss
    @State private var selectedKind: BlockKind = .work
    @State private var input = ""
    @State private var openRuleID: UUID?
    @State private var pendingRemovalRule: BlockRule?
    @State private var errorMessage: String?

    private var isInputEmpty: Bool {
        input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Color.clear.frame(height: TransparentHeaderStyle.secondary.slotHeight)
                if let diagnostic = blocklist.diagnostic {
                    Text("屏蔽规则读取失败，原数据已保留，暂时无法修改。\n\(diagnostic)")
                        .font(.caption)
                        .foregroundStyle(NeiroTheme.accentText)
                        .fixedSize(horizontal: false, vertical: true)
                }

                manualSection
                    .disabled(blocklist.diagnostic != nil)

                ForEach(BlockKind.allCases) { kind in
                    ruleSection(kind)
                }

                Text("屏蔽仅影响浏览列表，保留收藏、下载与播放队列。规则保存在本机。")
                    .font(.caption)
                    .foregroundStyle(NeiroTheme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 4)
            }
            .padding(.horizontal, 20)
            .miniPlayerContentPadding()
        }
        .scrollIndicators(.hidden)
        .scrollBounceBehavior(.basedOnSize)
        .background(NeiroTheme.background, ignoresSafeAreaEdges: .bottom)
        .transparentHeader(.secondary, NeiroLocalization.string("屏蔽管理")) { dismiss() }
        .floatingConfirmation(
            pendingRemovalRule.map {
                String(format: NeiroLocalization.string("取消屏蔽%@"), $0.kind.localizedDisplayName)
            } ?? "",
            isPresented: Binding(
                get: { pendingRemovalRule != nil },
                set: { if !$0 { pendingRemovalRule = nil } }
            ),
            message: pendingRemovalRule.map {
                String(format: NeiroLocalization.string("确认取消屏蔽「%@」？"), confirmationSubject(for: $0))
            } ?? "",
            confirmTitle: NeiroLocalization.string("取消屏蔽"),
            cancelTitle: NeiroLocalization.string("保留")
        ) {
            confirmRemoveRule()
        }
        .floatingConfirmation(
            "无法修改屏蔽规则",
            isPresented: Binding(
                get: { errorMessage != nil },
                set: { if !$0 { errorMessage = nil } }
            ),
            message: errorMessage ?? "",
            confirmTitle: "好",
            cancelTitle: ""
        ) {}
    }

    private var manualSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionTitle("手动添加")
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 6) {
                    ForEach(BlockKind.allCases) { kind in
                        let isSelected = selectedKind == kind
                        Button {
                            selectedKind = kind
                            openRuleID = nil
                        } label: {
                            Text(kind.localizedKey)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(NeiroTheme.selectionForeground(isSelected))
                                .frame(maxWidth: .infinity)
                                .frame(height: 28)
                                .background(
                                    NeiroTheme.selectionFill(isSelected),
                                    in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                                )
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(isSelected ? .isSelected : [])
                    }
                }
                .accessibilityElement(children: .contain)
                .accessibilityLabel("屏蔽类型")

                HStack(spacing: 8) {
                    TextField(
                        selectedKind == .work
                            ? NeiroLocalization.string("RJ 番号或作品 ID")
                            : String(format: NeiroLocalization.string("输入完整%@名称"),
                                     selectedKind.localizedDisplayName),
                        text: $input
                    )
                    .font(.subheadline)
                    .foregroundStyle(NeiroTheme.textPrimary)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.done)
                    .onSubmit {
                        if !isInputEmpty { addRule() }
                    }
                    .padding(.horizontal, 12)
                    .frame(height: 36)
                    .neiroCardSurface(cornerRadius: 10)
                    .accessibilityLabel(
                        selectedKind == .work
                            ? NeiroLocalization.string("RJ 番号或作品 ID")
                            : String(format: NeiroLocalization.string("完整%@名称"),
                                     selectedKind.localizedDisplayName)
                    )

                    Button(action: addRule) {
                        Text("添加")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(isInputEmpty ? NeiroTheme.textTertiary : Color.white)
                            .padding(.horizontal, 12)
                            .frame(height: 30)
                            .background(
                                isInputEmpty ? NeiroTheme.controlFill : NeiroTheme.accentCrimson,
                                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                            )
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(isInputEmpty)
                }
            }
        }
        .onChange(of: selectedKind) { _, _ in input = "" }
    }

    private func ruleSection(_ kind: BlockKind) -> some View {
        let rules = blocklist.rules.filter { $0.kind == kind }
        return VStack(alignment: .leading, spacing: 8) {
            sectionTitle("\(kind.localizedDisplayName) · \(rules.count)")
            VStack(spacing: 0) {
                if rules.isEmpty {
                    Text(blocklist.diagnostic == nil ? "暂无屏蔽的\(kind.localizedDisplayName)" : "暂时无法读取")
                        .font(.subheadline)
                        .foregroundStyle(NeiroTheme.textTertiary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 14)
                        .frame(height: 40)
                } else {
                    ForEach(rules) { rule in
                        if rule.id != rules.first?.id {
                            Divider().padding(.horizontal, 14)
                        }
                        BlocklistSwipeRow(
                            rule: rule,
                            openRuleID: $openRuleID,
                            onRequestRemove: { pendingRemovalRule = rule }
                        ) {
                            ruleRowContent(rule)
                        }
                    }
                }
            }
            // 先裁切内部行再包裹外层卡片阴影与描边，避免圆角缝隙。
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .neiroCardSurface(cornerRadius: 12)
        }
    }

    /// `key` 用 `LocalizedStringKey`：`Text(String)` 是原样显示的重载，不会查语言表。
    private func sectionTitle(_ key: LocalizedStringKey) -> some View {
        Text(key)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(NeiroTheme.textSecondary)
            .padding(.horizontal, 4)
    }

    @ViewBuilder
    private func ruleRowContent(_ rule: BlockRule) -> some View {
        if rule.kind == .work, let rj = rule.sourceID {
            let trimmedTitle = rule.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
            let showsTitle = !trimmedTitle.isEmpty && trimmedTitle.uppercased() != rj
            HStack(spacing: 6) {
                Text(verbatim: rj)
                    .font(.caption.monospaced().weight(.semibold))
                    .foregroundStyle(NeiroTheme.accentText)
                if showsTitle {
                    Text(verbatim: "·")
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(NeiroTheme.textTertiary)
                    Text(trimmedTitle)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(NeiroTheme.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 14)
            .frame(height: 40)
        } else {
            Text(rule.displayName)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(NeiroTheme.textPrimary)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 14)
                .frame(height: 40)
        }
    }

    private func confirmationSubject(for rule: BlockRule) -> String {
        if rule.kind == .work, let rj = rule.sourceID {
            let title = rule.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
            if !title.isEmpty && title.uppercased() != rj {
                return "\(rj) · \(title)"
            }
            return rj
        }
        return rule.displayName
    }

    private func confirmRemoveRule() {
        guard let rule = pendingRemovalRule else { return }
        pendingRemovalRule = nil
        do {
            try blocklist.remove(rule.id)
        } catch {
            errorMessage = NetworkErrorText.message(for: error, fallback: "本地数据读写失败，请重试")
        }
    }

    private func addRule() {
        openRuleID = nil
        do {
            try blocklist.addManual(kind: selectedKind, text: input)
            input = ""
        } catch {
            errorMessage = NetworkErrorText.message(for: error, fallback: "本地数据读写失败，请重试")
        }
    }
}

/// 左滑露出紧凑垃圾桶按钮（尺寸与样式对齐收听记录单条删除），点击再弹出二次确认框。
private struct BlocklistSwipeRow<Content: View>: View {
    let rule: BlockRule
    @Binding var openRuleID: UUID?
    let onRequestRemove: () -> Void
    @ViewBuilder let content: Content

    @State private var dragStartOffset: CGFloat?
    @State private var dragTranslation: CGFloat = 0

    private var isSwipeOpen: Bool { openRuleID == rule.id }

    private var rowOffset: CGFloat {
        let origin = dragStartOffset ?? TimelineSwipeLayout.entryOffset(isOpen: isSwipeOpen)
        return TimelineSwipeLayout.clampedOffset(
            origin: origin,
            translation: dragTranslation,
            openOffset: TimelineSwipeLayout.entryOffset(isOpen: true)
        )
    }

    private var revealProgress: Double {
        TimelineSwipeLayout.revealProgress(
            offset: rowOffset,
            openOffset: TimelineSwipeLayout.entryOffset(isOpen: true)
        )
    }

    var body: some View {
        let hitDecision = DeleteHitDecision.resolve(isSwipeOpen: isSwipeOpen && dragStartOffset == nil)
        ZStack(alignment: .trailing) {
            Button {
                guard DeleteHitDecision.resolve(isSwipeOpen: isSwipeOpen && dragStartOffset == nil).shouldFireDelete else {
                    return
                }
                closeSwipe()
                onRequestRemove()
            } label: {
                Image(systemName: "trash.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 32, height: 32)
                    .background(
                        NeiroTheme.destructiveAccent,
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                    )
                    .frame(width: TimelineSwipeLayout.entryButtonWidth, height: 40, alignment: .center)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.trailing, 10)
            .accessibilityLabel(
                String(format: NeiroLocalization.string("取消屏蔽%@：%@"),
                       rule.kind.localizedDisplayName, rule.displayName)
            )
            .accessibilityHidden(!hitDecision.allowsHitTesting)
            .opacity(revealProgress)
            .allowsHitTesting(hitDecision.allowsHitTesting)

            content
                .background(NeiroTheme.surface)
                .background {
                    SubtitleRowInteractionView(
                        isEnabled: true,
                        canSwipe: true,
                        canSwipeRight: isSwipeOpen,
                        handlesTap: openRuleID != nil,
                        onTap: closeSwipe,
                        onSwipeChanged: updateSwipe,
                        onSwipeEnded: finishSwipe
                    )
                    .accessibilityHidden(true)
                }
                .offset(x: rowOffset)
        }
        .clipped()
        .contentShape(Rectangle())
        .accessibilityAction {
            onRequestRemove()
        }
        .onDisappear {
            dragStartOffset = nil
            dragTranslation = 0
            if openRuleID == rule.id { openRuleID = nil }
        }
    }

    private func updateSwipe(_ translation: CGFloat) {
        if dragStartOffset == nil {
            dragStartOffset = TimelineSwipeLayout.entryOffset(isOpen: isSwipeOpen)
            if openRuleID != rule.id { openRuleID = nil }
        }
        dragTranslation = translation
    }

    private func finishSwipe(_ translation: CGFloat, cancelled: Bool) {
        guard let origin = dragStartOffset else { return }
        let decision = cancelled ? RowInteractionDecision.none
            : RowInteractionDecision.resolveDrag(translationWidth: translation, translationHeight: 0)
        withAnimation(.easeOut(duration: 0.2)) {
            switch decision {
            case .open:
                openRuleID = rule.id
            case .close:
                openRuleID = nil
            default:
                openRuleID = origin < 0 ? rule.id : nil
            }
            dragTranslation = 0
            dragStartOffset = nil
        }
    }

    private func closeSwipe() {
        withAnimation(.easeOut(duration: 0.2)) {
            openRuleID = nil
        }
    }
}
