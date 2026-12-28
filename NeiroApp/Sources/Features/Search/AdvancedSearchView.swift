import SwiftUI

/// 可视化搜索条件编辑器，在同一面板内选择类型、匹配方式与候选值。
/// 条件通过统一搜索表达式模型追加或提交，关闭面板不自动提交草稿。
@MainActor
struct AdvancedSearchView: View {
    let searchVM: SearchViewModel
    let allowedNamespaces: [AdvancedNamespace]
    let allowsExclusion: Bool
    @Environment(FloatingPanelCoordinator.self) private var floatingPanel
    @Environment(\.verticalSizeClass) private var vSize

    init(
        searchVM: SearchViewModel,
        allowedNamespaces: [AdvancedNamespace] = AdvancedNamespace.allCases,
        allowsExclusion: Bool = true
    ) {
        self.searchVM = searchVM
        self.allowedNamespaces = allowedNamespaces.isEmpty ? [.plain] : allowedNamespaces
        self.allowsExclusion = allowsExclusion
    }

    @State private var selectedNamespace: AdvancedNamespace? = nil
    @State private var negated: Bool = false
    @State private var valueDraft: String = ""

    @State private var entitySelection = AdvancedSearchEntitySelection()
    @State private var workingTokens: [SearchToken] = []
    @State private var restoredPlainToken: SearchToken? = nil
    @State private var didInitializeState = false
    @State private var isSubmitting = false

    var body: some View {
        ScrollView {
            stageContent
                .padding(.horizontal, 20)
                .padding(.top, 10)
                .padding(.bottom, 24)
                .disabled(isSubmitting)
                .transaction {
                    $0.disablesAnimations = true
                    $0.animation = nil
                }
        }
        .scrollBounceBehavior(.basedOnSize)
        .scrollIndicators(.hidden)
        .background(NeiroTheme.background)
        .neiroSheetHeader(
            title: NeiroLocalization.string("高级搜索"),
            trailing: {
                Button(NeiroLocalization.string(isSubmitting ? "搜索中…" : "搜索")) {
                    commit(dismissAfterSearch: true)
                }
                .buttonStyle(NeiroTextActionStyle())
                .disabled(isSubmitting || !canStartNewSearch)
            }
        )
        .onAppear {
            restoreInitialStateIfNeeded()
        }
        .onChange(of: searchVM.candidateIndex.tagsState) { _, state in
            if case .loaded = state {
                upgradeRestoredEntitiesIfNeeded(for: .tag)
            }
        }
        .onChange(of: searchVM.candidateIndex.vasState) { _, state in
            if case .loaded = state {
                upgradeRestoredEntitiesIfNeeded(for: .va)
            }
        }
        .onChange(of: searchVM.candidateIndex.circlesState) { _, state in
            if case .loaded = state {
                upgradeRestoredEntitiesIfNeeded(for: .circle)
            }
        }
    }

    // MARK: - 条件内容

    @ViewBuilder
    private var stageContent: some View {
        VStack(spacing: 16) {
            typeGrid
            if !workingTokens.isEmpty {
                activeTokensSection
            }
            if let ns = selectedNamespace {
                Divider().frame(height: 0.5)
                inlineEditor(ns)
            }
        }
    }

    // MARK: - 类型选择

    private var typeGrid: some View {
        let columnCount = typeGridColumnCount
        return VStack(alignment: .leading, spacing: 10) {
            Text("选择类型")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(FloatingPanelTheme.primaryText)
            VStack(spacing: 8) {
                ForEach(Array(typeGridRows.enumerated()), id: \.offset) { _, row in
                    HStack(spacing: 8) {
                        ForEach(row) { ns in
                            namespaceCell(ns)
                        }
                        if row.count < columnCount {
                            ForEach(0..<(columnCount - row.count), id: \.self) { _ in
                                Color.clear
                                    .frame(maxWidth: .infinity, minHeight: 1, maxHeight: 1)
                                    .accessibilityHidden(true)
                            }
                        }
                    }
                }
            }
            .transaction {
                $0.disablesAnimations = true
                $0.animation = nil
            }
        }
    }

    private var typeGridColumnCount: Int {
        (vSize == .compact) ? 4 : 5
    }

    private var typeGridRows: [[AdvancedNamespace]] {
        let items = allowedNamespaces
        let cols = typeGridColumnCount
        return stride(from: 0, to: items.count, by: cols).map { start in
            Array(items[start..<min(start + cols, items.count)])
        }
    }

    private func namespaceCell(_ ns: AdvancedNamespace) -> some View {
        let isSelected = selectedNamespace == ns
        let hasActiveTokens = !isSelected && hasWorkingTokens(for: ns)
        return Button {
            selectNamespace(ns)
        } label: {
            VStack(spacing: 6) {
                Image(systemName: ns.icon)
                    .symbolVariant(.none)
                    .font(.system(size: 16, weight: .semibold))
                    .frame(height: 20)
                Text(ns.displayName)
                    .font(.system(size: 11, weight: .semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                    .allowsTightening(true)
            }
            .foregroundStyle(isSelected ? Color.white : NeiroTheme.textPrimary)
            .padding(.horizontal, 4)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, minHeight: 54)
            .background(
                RoundedRectangle(cornerRadius: NeiroLayout.controlCornerRadius, style: .continuous)
                    .fill(isSelected ? NeiroTheme.accentCrimson : NeiroTheme.surface)
            )
            .overlay(
                RoundedRectangle(cornerRadius: NeiroLayout.controlCornerRadius, style: .continuous)
                    .strokeBorder(
                        isSelected ? NeiroTheme.accentCrimson : (hasActiveTokens ? NeiroTheme.accentCrimson.opacity(0.45) : NeiroTheme.hairline),
                        lineWidth: 1
                    )
            )
            .overlay(alignment: .topTrailing) {
                if hasActiveTokens {
                    Circle()
                        .fill(NeiroTheme.accentCrimson)
                        .frame(width: 6, height: 6)
                        .padding(6)
                }
            }
            .compositingGroup()
        }
        .buttonStyle(.plain)
        .transaction {
            $0.disablesAnimations = true
            $0.animation = nil
        }
        .accessibilityLabel(Text(ns.displayName))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var activeTokensSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("已选择")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(FloatingPanelTheme.secondaryText)
                Spacer(minLength: 8)
                Button("清空") {
                    workingTokens.removeAll()
                    restoredPlainToken = nil
                    valueDraft = ""
                    negated = false
                    entitySelection.removeAll()
                }
                .font(.caption)
                .foregroundStyle(NeiroTheme.accentText)
            }
            FlowLayout(spacing: 6) {
                ForEach(workingTokens, id: \.self) { token in
                    activeTokenChip(token)
                }
            }
        }
    }

    private func activeTokenChip(_ token: SearchToken) -> some View {
        HStack(spacing: 5) {
            Button {
                focusNamespace(for: token)
            } label: {
                Text(tokenDisplayText(token))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(NeiroTheme.textPrimary)
                    .lineLimit(1)
            }
            .buttonStyle(.plain)

            Button {
                removeWorkingToken(token)
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(NeiroTheme.textSecondary)
                    .frame(width: 18, height: 18)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("移除筛选")
        }
        .padding(.leading, 10)
        .padding(.trailing, 6)
        .frame(minHeight: 30)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(NeiroTheme.surface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(NeiroTheme.hairline, lineWidth: 1)
        )
    }

    // MARK: - 条件编辑

    @ViewBuilder
    private func inlineEditor(_ ns: AdvancedNamespace) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                Image(systemName: ns.icon).font(.subheadline)
                Text(ns.displayName).font(.subheadline.weight(.semibold))
                Spacer(minLength: 0)
                Button("取消") {
                    closeInlineEditor()
                }
                .buttonStyle(NeiroTextActionStyle(font: .footnote.weight(.medium)))
                .accessibilityLabel("取消选择")
            }
            .foregroundStyle(FloatingPanelTheme.primaryText)

            matchModePicker
            valueSection(ns)
            actionBar
                .padding(.top, 4)
        }
    }

    // MARK: - 值输入区

    @ViewBuilder
    private func valueSection(_ ns: AdvancedNamespace) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            switch ns.kind {
            case .plain:
                plainValueField
            case .entity(let kind):
                entityValueSection(kind: kind)
            case .fixed:
                fixedValueList(ns)
            }
        }
    }

    @ViewBuilder
    private var matchModePicker: some View {
        // rate、price、sell 以及未声明排除检索能力的服务端不提供排除选项。
        if let ns = selectedNamespace, ns.supportsNegation && allowsExclusion {
            HStack {
                Text("匹配方式")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(FloatingPanelTheme.primaryText)
                Spacer()
                HStack(spacing: 8) {
                    matchModeButton("包含", isNegated: false)
                    matchModeButton("排除", isNegated: true)
                }
            }
        }
    }

    /// `title` 用 `LocalizedStringKey`：`Text(String)` 是原样显示的重载，不会查语言表。
    private func matchModeButton(_ title: LocalizedStringKey, isNegated: Bool) -> some View {
        let isSelected = negated == isNegated
        return Button { switchPolarity(to: isNegated) } label: {
            Text(title)
                .font(.subheadline.weight(isSelected ? .bold : .semibold))
                .foregroundStyle(isSelected ? Color.white : NeiroTheme.textPrimary)
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .background(
                    RoundedRectangle(cornerRadius: NeiroLayout.controlCornerRadius, style: .continuous)
                        .fill(isSelected ? NeiroTheme.accentCrimson : NeiroTheme.surface)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: NeiroLayout.controlCornerRadius, style: .continuous)
                        .strokeBorder(isSelected ? NeiroTheme.accentCrimson : NeiroTheme.hairline, lineWidth: 1)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var plainValueField: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("关键词")
                .font(.caption)
                .foregroundStyle(FloatingPanelTheme.secondaryText)
            TextField("输入关键词", text: $valueDraft)
                .font(.subheadline)
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(NeiroTheme.surface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(NeiroTheme.hairline, lineWidth: 1)
                )
                .submitLabel(.done)

        }
    }

    @ViewBuilder
    private func entityValueSection(kind: SearchCandidateIndex.Kind) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("搜索\(kind.displayName.neiroLocalized)")
                .font(.caption)
                .foregroundStyle(FloatingPanelTheme.secondaryText)
            TextField("输入名称筛选", text: $valueDraft)
                .font(.subheadline)
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(NeiroTheme.surface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(NeiroTheme.hairline, lineWidth: 1)
                )
                .submitLabel(.done)

            if !entitySelection.entities.isEmpty {
                HStack {
                    Text("已选 \(entitySelection.entities.count) 项")
                        .font(.caption.weight(.semibold))
                    Spacer(minLength: 8)
                    Button("清空选择") {
                        entitySelection.removeAll()
                        syncCurrentEditorToWorkingTokens()
                    }
                        .font(.caption)
                        .foregroundStyle(NeiroTheme.accentText)
                }
                FlowLayout(spacing: 6) {
                    ForEach(entitySelection.entities) { entity in
                        entityChip(entity)
                    }
                }
            }

            let loadState = searchVM.candidateIndex.state(for: kind)
            if case .loading = loadState {
                HStack(spacing: 6) {
                    ProgressView().scaleEffect(0.7)
                    Text("加载\(kind.displayName.neiroLocalized)索引…")
                        .font(.caption)
                        .foregroundStyle(FloatingPanelTheme.secondaryText)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
            } else if case .error = loadState {
                HStack(spacing: 6) {
                    Image(systemName: "wifi.exclamationmark").font(.caption)
                    Text("\(kind.displayName.neiroLocalized)索引加载失败").font(.caption).lineLimit(1)
                    Spacer(minLength: 4)
                    Button("重试") { Task { await searchVM.candidateIndex.retry(kind) } }
                        .buttonStyle(NeiroTextActionStyle())
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(RoundedRectangle(cornerRadius: 8).fill(NeiroTheme.controlFill))
            } else {
                let candidates = searchVM.candidateIndex.filter(
                    kind, query: valueDraft, limit: 80 + entitySelection.entities.count)
                let entities = Array(candidates.filter { !entitySelection.contains($0) }.prefix(80))
                if entities.isEmpty {
                    Text(candidates.isEmpty ? "无匹配候选" : "已选中所有匹配项")
                        .font(.caption)
                        .foregroundStyle(FloatingPanelTheme.tertiaryText)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                } else {
                    // 候选沿用正文滚动容器，避免嵌套滚动争夺手势。
                    FlowLayout(spacing: 6) {
                        ForEach(entities) { e in
                            entityChip(e)
                        }
                    }
                }
            }
        }
        .task(id: kind) {
            await searchVM.candidateIndex.ensureLoaded(kind)
        }
    }

    private func entityChip(_ e: SearchEntity) -> some View {
        let isSelected = entitySelection.contains(e)
        return HStack(spacing: 5) {
            Text(e.name)
                .font(.caption.weight(isSelected ? .bold : .semibold))
                .foregroundStyle(isSelected ? Color.white : NeiroTheme.textPrimary)
                .lineLimit(1)
            if e.count > 0 {
                Text("\(e.count)")
                    .font(.caption2.weight(.medium))
                    .monospacedDigit()
                    .foregroundStyle(isSelected ? Color.white.opacity(0.86) : NeiroTheme.textTertiary)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .frame(minHeight: 34)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(isSelected ? NeiroTheme.accentCrimson : NeiroTheme.surface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(isSelected ? NeiroTheme.accentCrimson : NeiroTheme.hairline, lineWidth: 1)
        )
        .contentShape(Rectangle())
        .accessibilityLabel("\(e.name)，\(e.count) 部作品")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .blockContextMenu(target: BlockTarget.entity(e, namespace: selectedNamespace?.searchNamespace),
                          onOpen: {
            entitySelection.toggle(e)
            syncCurrentEditorToWorkingTokens()
        })
    }

    /// 展示友好标签，提交时保留接口候选原值。
    @ViewBuilder
    private func fixedValueList(_ ns: AdvancedNamespace) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("选择值")
                .font(.caption)
                .foregroundStyle(FloatingPanelTheme.secondaryText)
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 3), spacing: 8) {
                ForEach(ns.fixedOptions) { opt in
                    fixedValueCell(opt)
                }
            }
        }
    }

    private func fixedValueCell(_ opt: FixedOption) -> some View {
        let isSelected = valueDraft == opt.value
        return Button {
            valueDraft = isSelected ? "" : opt.value
            syncCurrentEditorToWorkingTokens()
        } label: {
            Text(NeiroLocalization.string(opt.label))
                .font(.subheadline.weight(isSelected ? .bold : .medium).monospacedDigit())
                .foregroundStyle(isSelected ? Color.white : NeiroTheme.textPrimary)
                .frame(maxWidth: .infinity, minHeight: 40)
                .background(
                    RoundedRectangle(cornerRadius: NeiroLayout.controlCornerRadius, style: .continuous)
                        .fill(isSelected ? NeiroTheme.accentCrimson : NeiroTheme.surface)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: NeiroLayout.controlCornerRadius, style: .continuous)
                        .strokeBorder(isSelected ? NeiroTheme.accentCrimson : NeiroTheme.hairline, lineWidth: 1)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(opt.label)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    // MARK: - 操作栏

    private var canCommit: Bool {
        !buildTokens().isEmpty
    }

    private var canStartNewSearch: Bool {
        !finalWorkingTokens().isEmpty || !searchVM.tokens.isEmpty
    }

    private var actionBar: some View {
        HStack(spacing: 10) {
            Button {
                commit(dismissAfterSearch: false)
            } label: {
                Text(entitySelection.entities.isEmpty ? "添加条件" : "添加 \(entitySelection.entities.count) 项")
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(CompactSecondaryActionStyle())
            .disabled(isSubmitting || !canCommit)
            Button {
                commit(dismissAfterSearch: true)
            } label: {
                Text(isSubmitting ? "搜索中…" : "开始新搜索")
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(CompactPrimaryActionStyle())
            .disabled(isSubmitting || !canStartNewSearch)
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: - Token 构造、状态恢复与提交

    private func restoreInitialStateIfNeeded() {
        guard !didInitializeState else { return }
        didInitializeState = true
        workingTokens = deduplicatedTokens(searchVM.tokens)
        guard let targetToken = workingTokens.last,
              let ns = advancedNamespace(for: targetToken) else {
            return
        }
        selectedNamespace = ns
        resetDraftFields()
        hydrateInlineEditor(for: ns, preferredNegated: tokenNegated(targetToken))
    }

    private func selectNamespace(_ ns: AdvancedNamespace) {
        guard selectedNamespace != ns else { return }
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            if let oldNs = selectedNamespace {
                workingTokens = buildSyncedTokens(editing: oldNs, into: workingTokens)
            }
            selectedNamespace = ns
            resetDraftFields()
            hydrateInlineEditor(for: ns)
        }
    }

    private func closeInlineEditor() {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            if let oldNs = selectedNamespace {
                workingTokens = buildSyncedTokens(editing: oldNs, into: workingTokens)
            }
            resetDraftFields()
            selectedNamespace = nil
        }
    }

    private func switchPolarity(to newNeg: Bool) {
        guard negated != newNeg, let ns = selectedNamespace else { return }
        let oldNeg = negated
        negated = newNeg
        handlePolarityChange(for: ns, from: oldNeg, to: newNeg)
    }

    private func resetDraftFields() {
        valueDraft = ""
        negated = false
        entitySelection.removeAll()
        restoredPlainToken = nil
    }

    private func hydrateInlineEditor(for ns: AdvancedNamespace, preferredNegated: Bool? = nil) {
        switch ns.kind {
        case .plain:
            if let existing = workingTokens.last(where: {
                switch $0 {
                case .plainText, .excludeText: return true
                case .structured: return false
                }
            }) {
                restoredPlainToken = existing
                switch existing {
                case .plainText(let text):
                    valueDraft = text
                    negated = false
                case .excludeText(let text):
                    valueDraft = text
                    negated = true
                case .structured:
                    break
                }
            }
        case .fixed:
            guard let searchNs = ns.searchNamespace,
                  let existing = workingTokens.last(where: {
                      if case .structured(let tNs, _, _) = $0 { return tNs == searchNs }
                      return false
                  }),
                  case .structured(_, let val, let isNeg) = existing else { return }
            valueDraft = val
            negated = ns.supportsNegation ? isNeg : false
        case .entity(let kind):
            guard let searchNs = ns.searchNamespace else { return }
            let matching = workingTokens.compactMap { token -> (String, Bool)? in
                if case .structured(let tNs, let val, let isNeg) = token, tNs == searchNs {
                    return (val, isNeg)
                }
                return nil
            }
            guard !matching.isEmpty else { return }
            let targetNeg = preferredNegated ?? matching.last?.1 ?? false
            negated = ns.supportsNegation ? targetNeg : false
            for (val, isNeg) in matching where isNeg == targetNeg {
                let entity = searchVM.candidateIndex.findEntity(kind, matchingExpressionValue: val)
                    ?? SearchEntity(id: "token:\(val)", name: val, count: 0)
                if !entitySelection.contains(entity) {
                    entitySelection.toggle(entity)
                }
            }
        }
    }

    private func handlePolarityChange(for ns: AdvancedNamespace, from oldNeg: Bool, to newNeg: Bool) {
        switch ns.kind {
        case .entity(let kind):
            // 切到新极性前先保留旧极性已选列表，再载入目标极性的已选条件。
            workingTokens = buildSyncedTokens(editing: ns, negatedPolarity: oldNeg, into: workingTokens)
            entitySelection.removeAll()
            guard let searchNs = ns.searchNamespace else { return }
            for token in workingTokens {
                if case .structured(let tNs, let val, let isNeg) = token, tNs == searchNs, isNeg == newNeg {
                    let entity = searchVM.candidateIndex.findEntity(kind, matchingExpressionValue: val)
                        ?? SearchEntity(id: "token:\(val)", name: val, count: 0)
                    if !entitySelection.contains(entity) {
                        entitySelection.toggle(entity)
                    }
                }
            }
        case .fixed:
            workingTokens = buildSyncedTokens(editing: ns, negatedPolarity: newNeg, into: workingTokens)
        case .plain:
            workingTokens = buildSyncedTokens(editing: ns, negatedPolarity: newNeg, into: workingTokens)
            let trimmed = valueDraft.trimmingCharacters(in: .whitespacesAndNewlines)
            restoredPlainToken = trimmed.isEmpty ? nil : (newNeg ? .excludeText(trimmed) : .plainText(trimmed))
        }
    }

    private func upgradeRestoredEntitiesIfNeeded(for kind: SearchCandidateIndex.Kind) {
        guard let ns = selectedNamespace, case .entity(let activeKind) = ns.kind, activeKind == kind else {
            return
        }
        let currentEntities = entitySelection.entities
        guard currentEntities.contains(where: { $0.id.hasPrefix("token:") }) else { return }
        var upgraded = AdvancedSearchEntitySelection()
        for existing in currentEntities {
            if existing.id.hasPrefix("token:"),
               let resolved = searchVM.candidateIndex.findEntity(kind, matchingExpressionValue: existing.expressionValue) {
                upgraded.toggle(resolved)
            } else {
                upgraded.toggle(existing)
            }
        }
        entitySelection = upgraded
    }

    private func syncCurrentEditorToWorkingTokens() {
        guard let ns = selectedNamespace else { return }
        workingTokens = buildSyncedTokens(editing: ns, negatedPolarity: negated, into: workingTokens)
    }

    private func finalWorkingTokens() -> [SearchToken] {
        guard let ns = selectedNamespace else { return workingTokens }
        return buildSyncedTokens(editing: ns, negatedPolarity: negated, into: workingTokens)
    }

    private func buildSyncedTokens(
        editing ns: AdvancedNamespace,
        negatedPolarity: Bool? = nil,
        into base: [SearchToken]
    ) -> [SearchToken] {
        let effectiveNegated = (negatedPolarity ?? negated) && ns.supportsNegation && allowsExclusion
        var updated = base
        switch ns.kind {
        case .plain:
            let trimmed = valueDraft.trimmingCharacters(in: .whitespacesAndNewlines)
            let replacement = trimmed.isEmpty ? nil : (effectiveNegated ? SearchToken.excludeText(trimmed) : .plainText(trimmed))
            if let oldPlain = restoredPlainToken, let idx = updated.firstIndex(of: oldPlain) {
                if let replacement {
                    updated[idx] = replacement
                } else {
                    updated.remove(at: idx)
                }
            } else if let replacement, !updated.contains(replacement) {
                updated.append(replacement)
            }
            return deduplicatedTokens(updated)
        case .fixed:
            guard let searchNs = ns.searchNamespace else { return updated }
            updated.removeAll { token in
                if case .structured(let tNs, _, _) = token { return tNs == searchNs }
                return false
            }
            let trimmed = valueDraft.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                updated.append(.structured(namespace: searchNs, value: trimmed, negated: effectiveNegated))
            }
            return deduplicatedTokens(updated)
        case .entity:
            guard let searchNs = ns.searchNamespace else { return updated }
            let selectedValues = Set(entitySelection.entities.map { $0.expressionValue.lowercased() })
            // 替换当前类型+极性的全部选择，同时清理与新选值互斥的反极性同名项。
            updated.removeAll { token in
                if case .structured(let tNs, let val, let isNeg) = token, tNs == searchNs {
                    return isNeg == effectiveNegated || selectedValues.contains(val.lowercased())
                }
                return false
            }
            let appended = entitySelection.tokens(namespace: searchNs, negated: effectiveNegated)
            updated.append(contentsOf: appended)
            return deduplicatedTokens(updated)
        }
    }

    private func deduplicatedTokens(_ tokens: [SearchToken]) -> [SearchToken] {
        var result: [SearchToken] = []
        for token in tokens where !result.contains(token) {
            result.append(token)
        }
        return result
    }

    private func focusNamespace(for token: SearchToken) {
        guard let ns = advancedNamespace(for: token) else { return }
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            if let oldNs = selectedNamespace, oldNs != ns {
                workingTokens = buildSyncedTokens(editing: oldNs, into: workingTokens)
            }
            selectedNamespace = ns
            resetDraftFields()
            hydrateInlineEditor(for: ns, preferredNegated: tokenNegated(token))
            if case .plainText(let t) = token {
                restoredPlainToken = token
                valueDraft = t
                negated = false
            } else if case .excludeText(let t) = token {
                restoredPlainToken = token
                valueDraft = t
                negated = true
            }
        }
    }

    private func removeWorkingToken(_ token: SearchToken) {
        workingTokens.removeAll { $0 == token }
        if restoredPlainToken == token {
            restoredPlainToken = nil
            if selectedNamespace == .plain {
                valueDraft = ""
            }
        }
        guard let ns = selectedNamespace, advancedNamespace(for: token) == ns else { return }
        switch ns.kind {
        case .plain:
            if token == .plainText(valueDraft.trimmingCharacters(in: .whitespacesAndNewlines))
                || token == .excludeText(valueDraft.trimmingCharacters(in: .whitespacesAndNewlines)) {
                valueDraft = ""
            }
        case .fixed:
            if case .structured(_, let val, _) = token, valueDraft == val {
                valueDraft = ""
            }
        case .entity:
            if case .structured(_, let val, let isNeg) = token, isNeg == negated,
               let match = entitySelection.entities.first(where: { $0.expressionValue.caseInsensitiveCompare(val) == .orderedSame }) {
                entitySelection.toggle(match)
            }
        }
    }

    private func hasWorkingTokens(for ns: AdvancedNamespace) -> Bool {
        workingTokens.contains { advancedNamespace(for: $0) == ns }
    }

    private func advancedNamespace(for token: SearchToken) -> AdvancedNamespace? {
        switch token {
        case .plainText, .excludeText:
            return .plain
        case .structured(let searchNs, _, _):
            return AdvancedNamespace.allCases.first { $0.searchNamespace == searchNs }
        }
    }

    private func tokenNegated(_ token: SearchToken) -> Bool {
        switch token {
        case .plainText:                    return false
        case .excludeText:                  return true
        case .structured(_, _, let neg):    return neg
        }
    }

    private func tokenDisplayText(_ token: SearchToken) -> String {
        switch token {
        case .plainText(let text):
            return text
        case .excludeText(let text):
            return "-\(text)"
        case .structured(let searchNs, let value, let isNegated):
            let nsLabel = NeiroLocalization.string(searchNs.displayName)
            let optionLabel: String
            if let advNs = AdvancedNamespace.allCases.first(where: { $0.searchNamespace == searchNs }),
               let matched = advNs.fixedOptions.first(where: { $0.value == value }) {
                optionLabel = NeiroLocalization.string(matched.label)
            } else {
                optionLabel = value
            }
            return "\(isNegated ? "-" : "")\(nsLabel)：\(optionLabel)"
        }
    }

    /// 实体批次只来自已选候选，筛选文本不会生成未经选择的条件。
    private func buildTokens() -> [SearchToken] {
        guard let ns = selectedNamespace else { return [] }
        let effectiveNegated = negated && ns.supportsNegation
        let trimmed = valueDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        switch ns.kind {
        case .plain:
            guard !trimmed.isEmpty else { return [] }
            return [effectiveNegated ? .excludeText(trimmed) : .plainText(trimmed)]
        case .entity:
            guard let searchNs = ns.searchNamespace else { return [] }
            return entitySelection.tokens(namespace: searchNs, negated: effectiveNegated)
        case .fixed:
            guard !trimmed.isEmpty, let searchNs = ns.searchNamespace else { return [] }
            return [.structured(namespace: searchNs, value: trimmed, negated: effectiveNegated)]
        }
    }

    /// 统一同步当前编辑草稿后提交搜索；`添加条件`保留工作副本供继续补充其他条件。
    private func commit(dismissAfterSearch: Bool) {
        guard !isSubmitting else { return }
        let updatedTokens = finalWorkingTokens()
        guard !updatedTokens.isEmpty || (dismissAfterSearch && !searchVM.tokens.isEmpty) else { return }
        guard let presentationID = floatingPanel.currentPresentationID else { return }
        workingTokens = updatedTokens
        isSubmitting = true
        Task {
            guard floatingPanel.currentPresentationID == presentationID else { return }
            await searchVM.replaceTokensAndSearch(updatedTokens)
            guard floatingPanel.currentPresentationID == presentationID else { return }
            isSubmitting = false
            if dismissAfterSearch {
                floatingPanel.dismiss(ifCurrent: presentationID)
            } else {
                resetDraftFields()
                selectedNamespace = nil
            }
        }
    }
}

// MARK: - DEBUG 自检

#if DEBUG
/// 验证排除能力与显示值分离，避免生成接口不支持的条件。
enum AdvancedNamespaceSelfCheck {
    static func assertAll() {
        assert(!AdvancedNamespace.rate.supportsNegation, "rate 不应支持排除")
        assert(!AdvancedNamespace.price.supportsNegation, "price 不应支持排除")
        assert(!AdvancedNamespace.sell.supportsNegation, "sell 不应支持排除")
        for ns in [AdvancedNamespace.tag, .tagw, .circle, .va, .age, .duration] {
            assert(ns.supportsNegation, "\(ns) 应支持排除")
        }
        for ns in AdvancedNamespace.allCases {
            guard case .fixed = ns.kind else { continue }
            let opts = ns.fixedOptions.map { $0.value }
            let cands = ns.fixedCandidates
            assert(opts == cands, "\(ns) fixedOptions.value 与 fixedCandidates 不一致")
        }
        for opt in AdvancedNamespace.age.fixedOptions {
            assert(!opt.value.contains { !$0.isASCII }, "age value 含非 ASCII：\(opt.value)")
        }
        for opt in AdvancedNamespace.duration.fixedOptions {
            assert(!opt.value.contains { !$0.isASCII }, "duration value 含非 ASCII：\(opt.value)")
        }
    }
}
#endif


// MARK: - 高级搜索命名空间

/// 高级搜索条件的命名空间、候选值与服务端语义。
enum AdvancedNamespace: String, CaseIterable, Identifiable {
    case plain, tag, tagw, circle, va, rate, price, sell, age, duration

    var id: String { rawValue }

    /// 界面文案：`Text` 只有拿到 `LocalizedStringKey` 才会查 `Localizable.strings`。
    var displayName: LocalizedStringKey {
        switch self {
        case .plain:    return "纯文字"
        case .tag:      return "标签"
        case .tagw:     return "低愿力"
        case .circle:   return "社团"
        case .va:       return "声优"
        case .rate:     return "评分大于"
        case .price:    return "价格大于"
        case .sell:     return "销量大于"
        case .age:      return "年龄分级"
        case .duration: return "时长大于"
        }
    }

    var icon: String {
        switch self {
        case .plain:    return "text.magnifyingglass"
        case .tag:      return "tag"
        case .tagw:     return "tag.slash"
        case .circle:   return "person.3"
        case .va:       return "mic"
        case .rate:     return "star"
        case .price:    return "yensign"
        case .sell:     return "cart"
        case .age:      return "18.circle"
        case .duration: return "clock"
        }
    }

    /// 纯文本不生成结构化命名空间。
    var searchNamespace: SearchNamespace? {
        switch self {
        case .plain:    return nil
        case .tag:      return .tag
        case .tagw:     return .tagw
        case .circle:   return .circle
        case .va:       return .va
        case .rate:     return .rate
        case .price:    return .price
        case .sell:     return .sell
        case .age:      return .age
        case .duration: return .duration
        }
    }

    enum Kind {
        case plain
        case entity(SearchCandidateIndex.Kind)
        case fixed
    }

    var kind: Kind {
        switch self {
        case .plain:                return .plain
        case .tag, .tagw:           return .entity(.tag)
        case .va:                   return .entity(.va)
        case .circle:               return .entity(.circle)
        case .rate, .price, .sell, .age, .duration: return .fixed
        }
    }

    var fixedCandidates: [String] {
        searchNamespace?.fixedCandidates ?? []
    }

    /// 生产前端仅支持排除 tag/tagw/circle/va/age/duration；
    /// rate/price/sell 不支持排除（`$-rate:` 等无生产语义）。
    var supportsNegation: Bool {
        switch self {
        case .plain, .tag, .tagw, .circle, .va, .age, .duration:
            return true
        case .rate, .price, .sell:
            return false
        }
    }

    /// 将显示标签与接口原值分离，避免本地化文案写入搜索条件。
    var fixedOptions: [FixedOption] {
        switch self {
        case .age:
            return [
                FixedOption(value: "general", label: "全年龄"),
                FixedOption(value: "r15", label: "R15"),
                FixedOption(value: "adult", label: "R18"),
            ]
        case .duration:
            return [
                FixedOption(value: "20m", label: "20分钟"),
                FixedOption(value: "30m", label: "30分钟"),
                FixedOption(value: "40m", label: "40分钟"),
                FixedOption(value: "50m", label: "50分钟"),
                FixedOption(value: "1h", label: "1小时"),
                FixedOption(value: "1.2h", label: "1.2小时"),
            ]
        case .price:
            return fixedCandidates.map { FixedOption(value: $0, label: "\($0) JPY") }
        case .rate, .sell:
            return fixedCandidates.map { FixedOption(value: $0, label: $0) }
        default:
            return []
        }
    }
}

/// 固定候选的接口原值与本地化显示标签。
struct FixedOption: Identifiable, Hashable {
    let value: String
    let label: String
    var id: String { value }
}
