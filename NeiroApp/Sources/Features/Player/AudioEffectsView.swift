import SwiftUI

/// 页面身份使用稳定的 ASCII rawValue，显示文案单独提供，便于后续接入其它语言。
enum AudioEffectsPage: String, CaseIterable {
    case basic
    case dynamics
    case scene
    case equalizer

    /// 原始文案；测试断言它的字面值，因此保持 `String`。
    var displayName: String {
        switch self {
        case .basic: return "基础调节"
        case .dynamics: return "音量阈值"
        case .scene: return "场景效果"
        case .equalizer: return "均衡调节"
        }
    }

    /// 查表用的键。`Text(displayName)` 走 `String` 重载，不会翻译。
    var localizedKey: LocalizedStringKey {
        switch self {
        case .basic: return "基础调节"
        case .dynamics: return "音量阈值"
        case .scene: return "场景效果"
        case .equalizer: return "均衡调节"
        }
    }
}

/// 音效调节面板，导航与编辑状态由视图持有，音效配置与增益确认由 AudioEffectGraph 管理。
@MainActor
struct AudioEffectsView: View {
    private let player: AudioPlayerService
    private let defaults = AudioEffectSettings()
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var page: AudioEffectsPage
    @State private var selectedBand = 0
    @State private var showsResetConfirmation = false
    @State private var showsSavePreset = false
    @State private var floatingPanel = FloatingPanelCoordinator()

    init(player: AudioPlayerService? = nil, initialPage: AudioEffectsPage = .basic) {
        self.player = player ?? .shared
        _page = State(initialValue: initialPage)
    }

    private var effects: AudioEffectGraph { player.audioEffects }

    var body: some View {
        NavigationStack {
            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: 18) {
                    pagePicker
                    statusCard
                    if let error = configurationWarning {
                        AudioEffectFooter(text: LocalizedStringKey(error))
                            .accessibilityLabel("音效提示：\(error)")
                    }
                    Group {
                        switch page {
                        case .basic:
                            presetCard
                            speedCard
                            gainCard
                        case .dynamics:
                            thresholdCard
                        case .scene:
                            channelCard
                            stereoCard
                            sceneCard
                        case .equalizer:
                            equalizerCard
                            detailCard
                        }
                    }
                    .opacity(effects.settings.isEnabled ? 1.0 : 0.48)
                    .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: effects.settings.isEnabled)
                }
                .padding(.horizontal, 20)
                .padding(.top, 8)
                .padding(.bottom, NeiroLayout.pageBottomSpacing)
                .frame(maxWidth: 620)
                .frame(maxWidth: .infinity)
            }
            .scrollIndicators(.hidden)
            .scrollBounceBehavior(.basedOnSize)
            .background(NeiroTheme.background)
            .navigationTitle("音效调节")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.hidden, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { resetButton }
                    .neiroToolbarActionBackground()
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                        .buttonStyle(NeiroTextActionStyle())
                        .accessibilityLabel("完成音效调节")
                }
                .neiroToolbarActionBackground()
            }
        }
        .allowsHitTesting(!floatingPanel.isPresented)
        .accessibilityHidden(floatingPanel.isPresented)
        .floatingConfirmation(NeiroLocalization.string("重置音效设置？"), isPresented: $showsResetConfirmation,
                              message: "恢复各项音效默认值\n保留音效开关、播放速度与音调模式",
                              confirmTitle: "重置", onConfirm: effects.resetEffects)
        // sheet 内的确认框必须使用本层宿主，避免落到呈现页面后方。
        .overlay { FloatingPanelHost() }
        .environment(floatingPanel)
        .interactiveDismissDisabled(floatingPanel.isPresented)
        .tint(NeiroTheme.accentCrimson)
        .neiroSheetSurface()
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .accessibilityAction(.escape) {
            if floatingPanel.isPresented { showsResetConfirmation = false }
            else { dismiss() }
        }
        // 呈现保存预设命名面板。
        .onChange(of: showsSavePreset, initial: true) { _, visible in
            guard visible else { return }
            floatingPanel.present(
                EffectPresetNamePanel(initialName: suggestedPresetName) { name in
                    effects.saveCurrentAsPreset(named: name)
                })
            showsSavePreset = false
        }
    }

    /// 根据当前选中的出厂预设生成推荐预设名称。
    private var suggestedPresetName: String {
        guard let preset = effects.selectedFactoryPreset else { return "" }
        return preset.localizedName + " " + NeiroLocalization.string("自定义")
    }

    private var pagePicker: some View {
        HStack(spacing: 6) {
            ForEach(AudioEffectsPage.allCases, id: \.self) { candidate in
                pageButton(candidate)
            }
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("音效分类")
    }

    private func pageButton(_ candidate: AudioEffectsPage) -> some View {
        Button {
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.15)) { page = candidate }
        } label: {
            Text(candidate.localizedKey)
                .font(.system(size: 12.5, weight: page == candidate ? .semibold : .medium))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, minHeight: 20)
                .neiroSelection(isSelected: page == candidate, compact: true)
                .frame(minHeight: 30)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(page == candidate ? .isSelected : [])
    }

    private var statusCard: some View {
        AudioEffectCard(footer: statusDetail) {
            Toggle("启用音效", isOn: Binding(get: { effects.settings.isEnabled }, set: player.setAudioEffectsEnabled))
                .font(.headline)
                .accessibilityHint("关闭后保留设置，播放速度不受影响")
            switch player.externalEffectsPreparation {
            case .preparing(let progress):
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text(progress.totalSegments == 0 ? "读取音频清单" : "正在缓存整段音频")
                        Spacer(minLength: 8)
                        Text("\(Int((progress.fraction * 100).rounded()))%")
                            .monospacedDigit()
                    }
                    ProgressView(value: progress.fraction)
                        .accessibilityLabel("音效缓存进度")
                    HStack {
                        Text(ByteCountFormatter.string(fromByteCount: progress.downloadedBytes, countStyle: .file))
                            .foregroundStyle(NeiroTheme.textSecondary)
                        Spacer(minLength: 8)
                        Button("取消准备") { player.setAudioEffectsEnabled(false) }
                            .buttonStyle(NeiroTextActionStyle())
                    }
                }
                .font(.subheadline)
            case .installing:
                HStack(spacing: 10) {
                    ProgressView()
                    Text("缓存完成，正在准备音效")
                        .font(.subheadline)
                    Spacer(minLength: 8)
                    Button("取消准备") { player.setAudioEffectsEnabled(false) }
                        .buttonStyle(NeiroTextActionStyle())
                }
            case .failed:
                Button("重试准备音效", action: player.retryExternalAudioEffectsPreparation)
                    .buttonStyle(NeiroTextActionStyle())
            case .idle:
                EmptyView()
            }
        }
    }

    /// 运行时错误文本来自别处，包一层让它按原样显示。
    private var statusDetail: LocalizedStringKey? {
        if player.isPreparingExternalAudioEffects {
            return "准备期间暂停播放；取消后关闭音效，并保留当前位置与播放状态。"
        }
        if player.canPrepareExternalAudioEffects, !effects.settings.isEnabled {
            return "开启音效时会先缓存整段音频；关闭音效时即时播放。"
        }
        switch effects.availability {
        case .unsupported(let reason): return LocalizedStringKey(reason)
        case .failed(let reason): return LocalizedStringKey(reason)
        case .preparing, .attached: return "正在准备音效"
        default: return nil
        }
    }

    private var configurationWarning: String? {
        if case .failed = effects.availability { return nil }
        return effects.lastError
    }

    private var speedCard: some View {
        AudioEffectCard(title: "播放速度") {
            AudioPlaybackSpeedSlider(
                speed: Binding(get: { player.speed }, set: player.setSpeed),
                speeds: AudioPlayerService.availableSpeeds
            )
            HStack(spacing: 6) {
                ForEach(PlaybackPitchMode.allCases, id: \.self) { mode in
                    AudioEffectChoice(title: mode.title, selected: player.playbackPitchMode == mode) {
                        player.setPlaybackPitchMode(mode)
                    }
                }
            }
        }
    }

    private var channelCard: some View {
        AudioEffectCard(title: "声道模式") {
            VStack(spacing: 5) {
                HStack(spacing: 5) {
                    channelChoice(.normal)
                    channelChoice(.swap)
                    channelChoice(.mono)
                }
                HStack(spacing: 5) {
                    channelChoice(.leftOnly)
                    channelChoice(.rightOnly)
                }
            }
            Divider()
            AudioEffectAdjustment(
                title: "左右平衡", showsTitle: false,
                value: Binding(get: { effects.settings.balance }, set: { effects.setBalance($0) }),
                range: -1...1, step: 0.01,
                valueLabel: AudioEffectsFormatting.balance(effects.settings.balance),
                lowerLabel: "左", upperLabel: "右", detents: [-1, -0.5, defaults.balance, 0.5, 1],
                onValueChanged: { value, persist in effects.setBalance(value, persist: persist) }
            )
        }
    }

    private func channelChoice(_ mode: ChannelMode) -> some View {
        AudioEffectChoice(
            title: AudioEffectsFormatting.channelTitle(mode),
            selected: effects.settings.channelMode == mode
        ) { effects.setChannelMode(mode) }
        .accessibilityHint(AudioEffectsFormatting.channelDetail(mode))
    }

    private var gainCard: some View {
        AudioEffectCard(title: "应用增益",
                        footer: effects.pendingPositiveGainConfirmation ? "请先调低设备音量 重启后需重新确认" : nil) {
            AudioEffectAdjustment(
                title: "增益", showsTitle: false,
                value: Binding(get: { effects.settings.gainDB }, set: { _ = effects.setGainDB($0) }),
                range: -24...12, step: 0.5,
                valueLabel: AudioEffectsFormatting.decibels(effects.settings.gainDB),
                lowerLabel: "−24 dB", upperLabel: "+12 dB", detents: [-24, -12, -6, defaults.gainDB, 6, 12],
                onValueChanged: { value, persist in _ = effects.setGainDB(value, persist: persist) }
            )
            if effects.pendingPositiveGainConfirmation {
                Divider()
                gainConfirmation
            }
        }
    }

    private var gainConfirmation: some View {
        VStack(alignment: .center, spacing: 12) {
            Label("应用音量提升", systemImage: "speaker.badge.exclamationmark")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(NeiroTheme.accentText)
                .accessibilityAddTraits(.isHeader)
            Text("当前 \(AudioEffectsFormatting.decibels(effects.effectiveGainDB)) → \(AudioEffectsFormatting.decibels(effects.pendingGainDB ?? effects.settings.gainDB))")
                .font(.subheadline.weight(.medium).monospacedDigit())
                .multilineTextAlignment(.center)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) { gainConfirmationButtons }
                    .fixedSize(horizontal: true, vertical: false)
                VStack(spacing: 10) { gainConfirmationButtons }
            }
        }
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder
    private var gainConfirmationButtons: some View {
        Button("取消") { effects.cancelPendingGain() }
            .buttonStyle(NeiroTextActionStyle())
        Button("确认") { effects.confirmPendingGain() }
            .buttonStyle(AudioEffectConfirmButtonStyle())
    }

    /// 音效预设卡片，展示出厂预设网格与自定义预设列表。
    private var presetCard: some View {
        AudioEffectCard(title: "音效预设") {
            LazyVGrid(columns: channelColumns, spacing: 6) {
                ForEach(AudioEffectFactoryPreset.allCases) { preset in
                    AudioEffectChoice(title: preset.title,
                                      selected: effects.selectedFactoryPreset == preset) {
                        applyFactoryPreset(preset)
                    }
                    .accessibilityHint(preset.detail)
                }
            }
            if effects.userPresets.isEmpty {
                Text("还没有自定义预设")
                    .font(.subheadline)
                    .foregroundStyle(NeiroTheme.textSecondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                Divider()
                Text("自定义预设")
                    .font(.caption)
                    .foregroundStyle(NeiroTheme.textSecondary)
                ForEach(effects.userPresets) { preset in
                    // 选中项文字与描边应用强调色。
                    let isSelected = currentUserPresetName == preset.name
                    SwipeDeleteRow(
                        deleteButtonSize: 44,
                        deleteButtonVisualSize: 36,
                        accessibilityLabel: String(format: NeiroLocalization.string("删除预设 %@"), preset.name),
                        onDelete: { effects.deletePreset(named: preset.name) },
                        onOpen: { applyUserPreset(preset) }
                    ) {
                        HStack(spacing: 8) {
                            // 预设名称作为用户自定义字符串展示。
                            Text(verbatim: preset.name)
                                .font(.subheadline.weight(isSelected ? .bold : .semibold))
                                .lineLimit(1)
                                .foregroundStyle(isSelected ? NeiroTheme.accentText : NeiroTheme.textPrimary)
                            Spacer(minLength: 8)
                            if isSelected {
                                Image(systemName: "checkmark")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(NeiroTheme.accentText)
                            }
                        }
                        // 预设列表项布局。
                        .padding(.horizontal, 12)
                        .frame(maxWidth: .infinity, minHeight: 40, alignment: .leading)
                        .background(NeiroTheme.controlFill,
                                    in: RoundedRectangle(cornerRadius: NeiroLayout.controlCornerRadius,
                                                         style: .continuous))
                        .overlay {
                            // 选中边框描边。
                            RoundedRectangle(cornerRadius: NeiroLayout.controlCornerRadius,
                                             style: .continuous)
                                .strokeBorder(NeiroTheme.accentText, lineWidth: isSelected ? 1.5 : 0)
                        }
                        .accessibilityElement(children: .combine)
                        .accessibilityLabel(preset.name)
                        .accessibilityAddTraits(isSelected ? .isSelected : [])
                        .accessibilityHint("轻点应用，左滑可删除")
                    }
                }
            }
            // 底部居中保存预设按钮。
            HStack {
                Spacer(minLength: 0)
                Button { showsSavePreset = true } label: {
                    Text("保存为预设")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 20)
                        .frame(minHeight: 36)
                        .background(NeiroTheme.accentCrimson,
                                    in: RoundedRectangle(cornerRadius: NeiroLayout.controlCornerRadius,
                                                         style: .continuous))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityHint("把当前全部音效设置保存成一个新预设")
                Spacer(minLength: 0)
            }
        }
    }

    /// 选中出厂预设时说明它对听感做了什么；已改动过参数则退回通用说明。
    private var presetFooter: LocalizedStringKey {
        effects.selectedFactoryPreset?.detail ?? "预设保存当前全部音效设置 切换后仍可继续微调"
    }

    /// 当前设置完全匹配的用户预设名称，用于高亮选中项。
    private var currentUserPresetName: String? {
        effects.selectedUserPreset?.name
    }

    /// 预设变更总开关状态时先经播放器同步，保证外部 HLS 音轨重载并应用音效。
    private func applyFactoryPreset(_ preset: AudioEffectFactoryPreset) {
        let targetEnabled = preset.snapshot().isEnabled
        if targetEnabled != effects.settings.isEnabled {
            player.setAudioEffectsEnabled(targetEnabled)
        }
        effects.applyFactoryPreset(preset)
    }

    private func applyUserPreset(_ preset: AudioEffectPreset) {
        let targetEnabled = preset.snapshot.isEnabled
        if targetEnabled != effects.settings.isEnabled {
            player.setAudioEffectsEnabled(targetEnabled)
        }
        effects.applyPreset(preset)
    }


    private var equalizerCard: some View {
        AudioEffectCard(title: "十段均衡器",
                        footer: effects.isEQBandAvailable(selectedBand) ? nil : "此音源不支持该频段 设置已保留") {
            Toggle("启用均衡器", isOn: Binding(get: { effects.settings.eqEnabled }, set: effects.setEQEnabled))
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(NeiroTheme.textPrimary)
                .accessibilityHint("关闭后保留各频段设置")
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 5), count: 5), spacing: 5) {
                ForEach(AudioEQBand.frequencies.indices, id: \.self) { index in
                    AudioEQBandChoice(
                        frequency: AudioEffectsFormatting.frequency(AudioEQBand.frequencies[index]),
                        gainDB: effects.settings.eqGains[index],
                        selected: selectedBand == index, available: effects.isEQBandAvailable(index)
                    ) { selectedBand = index }
                }
            }
            Divider()
            AudioEffectAdjustment(
                title: String(format: NeiroLocalization.string("%@ 频段"),
                              AudioEffectsFormatting.frequency(AudioEQBand.frequencies[selectedBand])),
                value: Binding(
                    get: { effects.settings.eqGains[selectedBand] },
                    set: { effects.setEQBand(index: selectedBand, gainDB: $0) }
                ),
                range: -12...12, step: 0.5,
                valueLabel: AudioEffectsFormatting.decibels(effects.settings.eqGains[selectedBand]),
                lowerLabel: "−12 dB", upperLabel: "+12 dB", detents: [-12, -6, defaults.eqGains[selectedBand], 6, 12],
                onValueChanged: { value, persist in
                    effects.setEQBand(index: selectedBand, gainDB: value, persist: persist)
                }
            )
            .id(selectedBand)
        }
    }

    /// 细节处理卡片（包含低切滤波与消齿音开关）。
    private var detailCard: some View {
        AudioEffectCard(title: "细节处理") {
            Toggle("低切滤波", isOn: Binding(get: { effects.settings.lowCutEnabled }, set: effects.setLowCutEnabled))
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(NeiroTheme.textPrimary)
                .accessibilityHint("滤除 45 赫兹以下的次声与直流漂移 不受均衡器开关影响")
            Toggle("消齿音", isOn: Binding(get: { effects.settings.deEsserEnabled }, set: effects.setDeEsserEnabled))
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(NeiroTheme.textPrimary)
                .accessibilityHint("只压低刺耳的齿音与气声 元音音色保持不变")
        }
    }

    private var thresholdCard: some View {
        AudioEffectCard(title: "音量阈值") {
            Toggle("自动调节音量", isOn: Binding(
                get: { effects.settings.volumeThresholdEnabled }, set: effects.setVolumeThresholdEnabled
            ))
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(NeiroTheme.textPrimary)
            HStack(spacing: 6) {
                ForEach(VolumeThresholdMode.allCases, id: \.self) { mode in
                    AudioEffectChoice(title: mode.title, selected: effects.settings.volumeThresholdMode == mode) {
                        effects.setVolumeThresholdMode(mode)
                    }
                }
            }
            if effects.settings.volumeThresholdMode == .range {
                AudioEffectAdjustment(
                    title: "音量下限",
                    value: Binding(get: { effects.settings.volumeLowerDB }, set: { effects.setVolumeThresholdLowerDB($0) }),
                    range: -60...min(-6, effects.settings.volumeUpperDB), step: 1,
                    valueLabel: AudioEffectsFormatting.decibels(effects.settings.volumeLowerDB),
                    lowerLabel: "−60 dB", upperLabel: AudioEffectsFormatting.decibels(min(-6, effects.settings.volumeUpperDB)),
                    detents: [-60, -48, -36, defaults.volumeLowerDB, -12, -6],
                    onValueChanged: { value, persist in effects.setVolumeThresholdLowerDB(value, persist: persist) }
                )
                AudioEffectAdjustment(
                    title: "音量上限",
                    value: Binding(get: { effects.settings.volumeUpperDB }, set: { effects.setVolumeThresholdUpperDB($0) }),
                    range: max(-24, effects.settings.volumeLowerDB)...0, step: 1,
                    valueLabel: AudioEffectsFormatting.decibels(effects.settings.volumeUpperDB),
                    lowerLabel: AudioEffectsFormatting.decibels(max(-24, effects.settings.volumeLowerDB)), upperLabel: "0 dB",
                    detents: [-24, -18, -12, defaults.volumeUpperDB, 0],
                    onValueChanged: { value, persist in effects.setVolumeThresholdUpperDB(value, persist: persist) }
                )
            } else {
                AudioEffectAdjustment(
                    title: "目标平均音量",
                    value: Binding(get: { effects.settings.volumeTargetDB }, set: { effects.setVolumeThresholdTargetDB($0) }),
                    range: -36 ... -6, step: 1,
                    valueLabel: AudioEffectsFormatting.decibels(effects.settings.volumeTargetDB),
                    lowerLabel: "−36 dB", upperLabel: "−6 dB", detents: [-36, -30, -24, defaults.volumeTargetDB, -12, -6],
                    onValueChanged: { value, persist in effects.setVolumeThresholdTargetDB(value, persist: persist) }
                )
            }
            Divider()
            AudioEffectAdjustment(
                title: "最大提升",
                value: Binding(get: { effects.settings.volumeMaxBoostDB }, set: { effects.setVolumeThresholdMaxBoostDB($0) }),
                range: 0...12, step: 0.5,
                valueLabel: AudioEffectsFormatting.decibels(effects.settings.volumeMaxBoostDB),
                lowerLabel: "不提升", upperLabel: "+12 dB", detents: [0, 3, defaults.volumeMaxBoostDB, 9, 12],
                onValueChanged: { value, persist in effects.setVolumeThresholdMaxBoostDB(value, persist: persist) }
            )
            Divider()
            Toggle("峰值限制器", isOn: Binding(get: { effects.settings.limiterEnabled },
                                            set: effects.setLimiterEnabled))
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(NeiroTheme.textPrimary)
                .accessibilityHint("把超出天花板的瞬态压回 避免爆音 有 5 毫秒前瞻")
            Divider()
            Toggle("底噪门", isOn: Binding(get: { effects.settings.expanderEnabled },
                                          set: effects.setExpanderEnabled))
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(NeiroTheme.textPrimary)
                .accessibilityHint("人声停顿处再压低底噪 带迟滞平滑 不会忽有忽无")
        }
    }

    private var sceneCard: some View {
        AudioEffectCard(title: "场景效果") {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 4), spacing: 6) {
                ForEach(AudioSceneMode.allCases, id: \.self) { mode in
                    AudioEffectChoice(title: mode.title, selected: effects.settings.sceneMode == mode) {
                        effects.setSceneMode(mode)
                    }
                }
            }
            if effects.settings.sceneMode != .off {
                AudioEffectAdjustment(
                    title: "效果强度",
                    value: Binding(get: { effects.settings.sceneMix }, set: { effects.setSceneMix($0) }),
                    range: 0...1, step: 0.01,
                    valueLabel: "\(Int((effects.settings.sceneMix * 100).rounded()))%",
                    lowerLabel: "原声", upperLabel: "全效果", detents: [0, 0.25, defaults.sceneMix, 0.75, 1],
                    onValueChanged: { value, persist in effects.setSceneMix(value, persist: persist) }
                )
            }
        }
    }

    /// 场景说明是界面文案，用 `LocalizedStringKey` 才会查语言表。
    private var sceneDescription: LocalizedStringKey {
        switch effects.settings.sceneMode {
        case .off: return "保留原始声场"
        case .bathroom: return "短促回声 营造浴室空间感"
        case .underBlanket: return "柔化高频 营造近距离听感"
        case .telephone: return "收窄频段 模拟电话听感"
        }
    }

    private var stereoCard: some View {
        AudioEffectCard(title: "立体声") {
            if showsSoundstageJoystick {
                SoundstageJoystickView(effects: effects)
                Divider()
            }
            AudioEffectAdjustment(
                title: "声场宽度",
                value: Binding(get: { effects.settings.stereoWidth }, set: { effects.setStereoWidth($0) }),
                range: 0...2, step: 0.01,
                valueLabel: effects.settings.stereoWidth == 1
                    ? NeiroLocalization.string("原始宽度")
                    : "\(Int((effects.settings.stereoWidth * 100).rounded()))%",
                lowerLabel: "单声道", upperLabel: "200%", detents: [0, 0.5, defaults.stereoWidth, 1.5, 2],
                onValueChanged: { value, persist in effects.setStereoWidth(value, persist: persist) }
            )
            Divider()
            Toggle("自动左右移动", isOn: Binding(get: { effects.settings.orbitEnabled }, set: effects.setOrbitEnabled))
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(NeiroTheme.textPrimary)
            if effects.settings.orbitEnabled {
                AudioEffectAdjustment(
                    title: "移动速度",
                    value: Binding(get: { effects.settings.orbitSpeed }, set: { effects.setOrbitSpeed($0) }),
                    range: 0...90, step: 1,
                    valueLabel: effects.settings.orbitSpeed == 0
                        ? NeiroLocalization.string("静止")
                        : String(format: NeiroLocalization.string("%lld°/秒"),
                                 Int(effects.settings.orbitSpeed.rounded())),
                    lowerLabel: "静止", upperLabel: "90°/秒", detents: [0, 15, defaults.orbitSpeed, 45, 60, 90],
                    onValueChanged: { value, persist in effects.setOrbitSpeed(value, persist: persist) }
                )
                AudioEffectAdjustment(
                    title: "移动幅度",
                    value: Binding(get: { effects.settings.orbitDepth }, set: { effects.setOrbitDepth($0) }),
                    range: 0...1, step: 0.01,
                    valueLabel: "\(Int((effects.settings.orbitDepth * 100).rounded()))%",
                    lowerLabel: "不移动", upperLabel: "100%", detents: [0, 0.25, 0.5, defaults.orbitDepth, 0.75, 1],
                    onValueChanged: { value, persist in effects.setOrbitDepth(value, persist: persist) }
                )
            }
            Divider()
            Toggle("交叉馈送", isOn: Binding(get: { effects.settings.crossfeedEnabled },
                                            set: effects.setCrossfeedEnabled))
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(NeiroTheme.textPrimary)
                .accessibilityHint("把对侧低频轻微混入本侧 减轻长时间戴耳机的疲劳 仅耳机有效")
        }
    }

    private var resetButton: some View {
        Button("重置") { showsResetConfirmation = true }
            .buttonStyle(NeiroTextActionStyle())
            .accessibilityLabel("还原音效设置")
            .accessibilityHint("恢复音效默认值，播放速度不变")
    }

    /// 主站门禁：外部源音轨隐藏声像摇杆。
    private var showsSoundstageJoystick: Bool {
        guard let track = player.currentTrack else { return true }
        return !track.mediaRoute.isExternal && track.sourceMount == nil
    }

    private var choiceColumns: [GridItem] {
        Array(repeating: GridItem(.flexible(), spacing: 8), count: dynamicTypeSize.isAccessibilitySize ? 2 : 3)
    }

    private var channelColumns: [GridItem] {
        dynamicTypeSize.isAccessibilitySize
            ? [GridItem(.flexible())]
            : [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)]
    }
}

#if DEBUG
/// 预览使用内存配置，并禁用系统音频会话集成。
@MainActor
private struct AudioEffectsPreview: View {
    @State private var player: AudioPlayerService
    let page: AudioEffectsPage

    init(page: AudioEffectsPage = .basic, pendingGain: Bool = false, unsupported: Bool = false) {
        let graph = AudioEffectGraph()
        graph.setEnabled(true)
        if page == .equalizer { graph.setEQPreset(.vocalEnhance) }
        if pendingGain { graph.setGainDB(6) }
        if unsupported { graph.markUnsupported("此音源使用不支持音效的播放格式。") }
        _player = State(initialValue: AudioPlayerService(systemIntegrationEnabled: false, audioEffects: graph))
        self.page = page
    }

    var body: some View {
        AudioEffectsView(player: player, initialPage: page)
    }
}

#Preview("基础调节") {
    AudioEffectsPreview()
}

#Preview("均衡器 · 深色") {
    AudioEffectsPreview(page: .equalizer)
        .preferredColorScheme(.dark)
}

#Preview("正增益确认") {
    AudioEffectsPreview(pendingGain: true)
}

#Preview("窄屏 · 辅助大字", traits: .fixedLayout(width: 320, height: 700)) {
    AudioEffectsPreview(page: .equalizer, unsupported: true)
        .environment(\.dynamicTypeSize, .accessibility5)
}
#endif
