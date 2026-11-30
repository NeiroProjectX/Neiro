import SwiftUI

/// 可视化搜索条件编辑器，在同一面板内选择类型、匹配方式与候选值。
/// 条件通过统一搜索表达式模型追加或提交，关闭面板不自动提交草稿。
@MainActor
struct AdvancedSearchView: View {
    let searchVM: SearchViewModel
    @Environment(FloatingPanelCoordinator.self) private var floatingPanel
    @Environment(\.verticalSizeClass) private var vSize

    @State private var selectedNamespace: AdvancedNamespace? = nil
    @State private var negated: Bool = false
    @State private var valueDraft: String = ""

    @State private var entitySelection = AdvancedSearchEntitySelection()
    @State private var isSubmitting = false

    var body: some View {
        AdvancedSearchPanel(
            title: "高级搜索",
            onClose: { floatingPanel.dismiss() }
        ) {
            stageContent
                .disabled(isSubmitting)
                .transaction {
                    $0.disablesAnimations = true
                    $0.animation = nil
                }
        } footer: {
            actionBar
        }
        // 不同类型的实体 ID 可能相同，切换类型时清除未提交选择。
        .onChange(of: selectedNamespace) { _, _ in
            valueDraft = ""
            negated = false
            entitySelection.removeAll()
        }
    }

    // MARK: - 条件内容

    @ViewBuilder
    private var stageContent: some View {
        VStack(spacing: 14) {
            currentConditionsSummary
            typeGrid
            if let ns = selectedNamespace {
                Divider().frame(height: 0.5)
                inlineEditor(ns)
            } else {
                emptyHint
            }
        }
    }

    // MARK: - 当前条件摘要

    @ViewBuilder
    private var currentConditionsSummary: some View {
        if !searchVM.tokens.isEmpty {
            HStack(spacing: 8) {
                Image(systemName: "list.bullet.rectangle.portrait")
                    .font(.caption)
                    .foregroundStyle(FloatingPanelTheme.secondaryText)
                Text("当前 \(searchVM.tokens.count) 个条件")
                    .font(.caption)
                    .foregroundStyle(FloatingPanelTheme.secondaryText)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(FloatingPanelTheme.secondaryButtonFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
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
        let items = AdvancedNamespace.allCases
        let cols = typeGridColumnCount
        return stride(from: 0, to: items.count, by: cols).map { start in
            Array(items[start..<min(start + cols, items.count)])
        }
    }

    private func namespaceCell(_ ns: AdvancedNamespace) -> some View {
        let isSelected = selectedNamespace == ns
        return Button {
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                selectedNamespace = ns
            }
        } label: {
            VStack(spacing: 6) {
                Image(systemName: ns.icon)
                    .font(.system(size: 16, weight: .semibold))
                    .frame(height: 20)
                Text(ns.displayName)
                    .font(.system(size: 11, weight: .semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                    .allowsTightening(true)
            }
            .foregroundStyle(NeiroTheme.selectionForeground(isSelected))
            .padding(.horizontal, 4)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, minHeight: 54)
            .background(
                NeiroTheme.selectionFill(isSelected),
                in: RoundedRectangle(cornerRadius: NeiroLayout.controlCornerRadius, style: .continuous)
            )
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

    // MARK: - 选择提示

    @ViewBuilder
    private var emptyHint: some View {
        Text("点击上方类型以添加条件")
            .font(.caption)
            .foregroundStyle(FloatingPanelTheme.tertiaryText)
            .frame(maxWidth: .infinity, alignment: .center)
            .padding(.vertical, 6)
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
                    var transaction = Transaction()
                    transaction.disablesAnimations = true
                    withTransaction(transaction) {
                        selectedNamespace = nil
                    }
                }
                .buttonStyle(NeiroTextActionStyle(font: .footnote.weight(.medium)))
                .accessibilityLabel("取消选择")
            }
            .foregroundStyle(FloatingPanelTheme.primaryText)

            matchModePicker
            valueSection(ns)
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
        // rate、price、sell 没有排除语义，不提供排除选项。
        if let ns = selectedNamespace, ns.supportsNegation {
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
        Button { negated = isNegated } label: {
            Text(title)
                .neiroSelection(isSelected: negated == isNegated)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(negated == isNegated ? .isSelected : [])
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
                .background(FloatingPanelTheme.secondaryButtonFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .stroke(NeiroTheme.hairline, lineWidth: 0.5)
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
                .background(FloatingPanelTheme.secondaryButtonFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .stroke(NeiroTheme.hairline, lineWidth: 0.5)
                )
                .submitLabel(.done)

            if !entitySelection.entities.isEmpty {
                HStack {
                    Text("已选 \(entitySelection.entities.count) 项")
                        .font(.caption.weight(.semibold))
                    Spacer(minLength: 8)
                    Button("清空选择") { entitySelection.removeAll() }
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
        return HStack(spacing: 4) {
            if isSelected {
                Image(systemName: "checkmark")
                    .font(.caption2.weight(.semibold))
            }
            Text(e.name).lineLimit(1)
            Text("·\(e.count)").font(.caption2.weight(.semibold))
        }
        .neiroSelection(isSelected: isSelected, compact: true)
        .frame(minHeight: 34)
        .contentShape(Rectangle())
        .accessibilityLabel("\(e.name)，\(e.count) 部作品")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .blockContextMenu(target: BlockTarget.entity(e, namespace: selectedNamespace?.searchNamespace),
                          onOpen: { entitySelection.toggle(e) })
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
            valueDraft = opt.value
        } label: {
            Text(opt.label)
                .frame(maxWidth: .infinity)
                .neiroSelection(isSelected: isSelected)
                .frame(minHeight: 44)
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
        canCommit || !searchVM.tokens.isEmpty
    }

    private var actionBar: some View {
        HStack(spacing: 12) {
            Button(entitySelection.entities.isEmpty ? "添加条件" : "添加 \(entitySelection.entities.count) 项") {
                commit(dismissAfterSearch: false)
            }
                .buttonStyle(CompactSecondaryActionStyle())
                .disabled(isSubmitting || !canCommit)
            Button(isSubmitting ? "搜索中…" : "开始新搜索") { commit(dismissAfterSearch: true) }
                .buttonStyle(CompactPrimaryActionStyle())
                .disabled(isSubmitting || !canStartNewSearch)
        }
        .frame(maxWidth: .infinity, alignment: .center)
    }

    // MARK: - Token 构造与提交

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

    /// 每批只发起一次搜索；请求期间锁定草稿，完成后只更新原面板。
    private func commit(dismissAfterSearch: Bool) {
        guard !isSubmitting else { return }
        let tokens = buildTokens()
        guard !tokens.isEmpty || (dismissAfterSearch && !searchVM.tokens.isEmpty) else { return }
        guard let presentationID = floatingPanel.currentPresentationID else { return }
        isSubmitting = true
        Task {
            guard floatingPanel.currentPresentationID == presentationID else { return }
            if tokens.isEmpty {
                await searchVM.submit()
            } else {
                await searchVM.addTokensToActiveSearch(tokens)
            }
            guard floatingPanel.currentPresentationID == presentationID else { return }
            isSubmitting = false
            if dismissAfterSearch {
                floatingPanel.dismiss(ifCurrent: presentationID)
            } else {
                valueDraft = ""
                negated = false
                entitySelection.removeAll()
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
        case .va:       return "person.crop.circle"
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
