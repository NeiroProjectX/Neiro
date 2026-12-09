import SwiftUI

/// 应用偏好设置主页面，管理界面外观、语言、播放控制、浏览内容、关联推荐与网络安全选项。
struct PreferencesView: View {
    @Environment(ResumePromptSettings.self) private var resumeSettings
    @AppStorage("blurContentInAppSwitcher") private var blurContentInAppSwitcher = true
    @AppStorage("showRankingEntryOnHome") private var showRankingEntryOnHome = true
    @AppStorage("showBlindBoxEntryOnHome") private var showBlindBoxEntryOnHome = true
    @AppStorage("mergeWorkMultiEditions") private var mergeWorkMultiEditions = false
    @AppStorage(ClipboardWorkCoordinator.settingsKey) private var clipboardDetectionEnabled = true
    @AppStorage(FileBrowserPreferencesKeys.hideSubtitles) private var hideWorkSubtitles = false
    @Environment(EndpointSettingsStore.self) private var endpointSettings
    @Environment(RelatedWorksDisplaySettings.self) private var relatedDisplay
    @Environment(LanguagePreference.self) private var languagePreference
    @Environment(\.dismiss) private var dismiss

    @AppStorage(PlayerPreferencesKeys.pagingEnabled) private var playerPagingEnabled = true

    @State private var showEndpointSettings = false
    @State private var showStorageView = false
    @State private var showAudioTypePreferences = false
    @State private var showBlocklist = false
    @State private var showColorMode = false
    @State private var showDisguiseSettings = false
    @State private var updateService = NeiroUpdateService.shared

    var body: some View {
        // 在滚动内容内预留导航高度，避免重复顶部内边距。
        ScrollView {
            VStack(spacing: 0) {
                Color.clear.frame(height: TransparentHeaderStyle.secondary.slotHeight)
                Color.clear.frame(height: 16)
                interfaceSection
                Color.clear.frame(height: 16)
                playbackControlSection
                Color.clear.frame(height: 16)
                browsingContentSection
                Color.clear.frame(height: 16)
                recommendationSection
                Color.clear.frame(height: 16)
                networkSecuritySection
                Color.clear.frame(height: 16)
                applicationUpdateSection
            }
            .miniPlayerContentPadding()
        }
        .scrollIndicators(.hidden)
        .scrollBounceBehavior(.basedOnSize)
        .id(languagePreference.resolvedIdentifier)
        .transparentHeader(.secondary, NeiroLocalization.string("偏好设定")) { dismiss() }
        .background(NeiroTheme.background, ignoresSafeAreaEdges: .bottom)
        .navigationDestination(isPresented: $showEndpointSettings) {
            EndpointSettingsView()
        }
        .navigationDestination(isPresented: $showStorageView) {
            StorageView()
        }
        .navigationDestination(isPresented: $showAudioTypePreferences) {
            AudioTypePreferencesView()
        }
        .navigationDestination(isPresented: $showBlocklist) {
            BlocklistView()
        }
        .navigationDestination(isPresented: $showColorMode) {
            ColorModeView()
        }
        .navigationDestination(isPresented: $showDisguiseSettings) {
            DisguisePreferencesView()
        }
    }

    // MARK: - 界面与外观

    private var interfaceSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("界面与外观")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(NeiroTheme.textSecondary)
                .padding(.horizontal, 4)
            VStack(spacing: 0) {
                appearanceRow
                Divider().padding(.leading, 54)
                languageRow
            }
            .neiroCardSurface(cornerRadius: 12)
        }
        .padding(.horizontal, 20)
    }

    private var appearanceRow: some View {
        Button { showColorMode = true } label: {
            HStack(spacing: 12) {
                Image(systemName: SettingsSymbol.appearance.systemName)
                    .symbolVariant(.none)
                    .font(.system(size: 20))
                    .foregroundStyle(NeiroTheme.accentText)
                    .frame(width: 28)
                Text(SettingsSymbol.appearance.title)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(NeiroTheme.textPrimary)
                Spacer(minLength: 8)
                Image(systemName: "chevron.right")
                    .font(.system(size: 12))
                    .foregroundStyle(NeiroTheme.textTertiary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(SettingsSymbol.appearance.localizedTitle)
    }

    /// 界面语言：默认跟随系统，也可固定为指定语言。
    private var languageRow: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                Image(systemName: SettingsSymbol.language.systemName)
                    .font(.system(size: 20))
                    .foregroundStyle(NeiroTheme.accentText)
                    .frame(width: 28)
                Text(SettingsSymbol.language.title)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(NeiroTheme.textPrimary)
                Spacer()
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel(SettingsSymbol.language.localizedTitle)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(LanguagePreference.Choice.allCases) { choice in
                        let isSelected = choice == languagePreference.choice
                        Button {
                            guard !isSelected else { return }
                            // 异步解耦语言切换与当前手势响应，消除同步重绘卡顿
                            DispatchQueue.main.async {
                                withAnimation(.easeInOut(duration: 0.15)) {
                                    languagePreference.choice = choice
                                }
                            }
                        } label: {
                            Text(verbatim: choice.displayName(in: languagePreference.resolvedLocale))
                                .font(.subheadline.weight(isSelected ? .bold : .semibold))
                                .lineLimit(1)
                                .foregroundStyle(isSelected ? NeiroTheme.accentText : NeiroTheme.textSecondary)
                                .padding(.horizontal, 12)
                                .frame(minHeight: 34)
                                .overlay {
                                    RoundedRectangle(cornerRadius: NeiroLayout.controlCornerRadius,
                                                     style: .continuous)
                                        .strokeBorder(NeiroTheme.accentText, lineWidth: isSelected ? 1.5 : 0)
                                }
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(isSelected ? .isSelected : [])
                    }
                }
                .padding(.vertical, 2)
            }
            .padding(.leading, 40)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(minHeight: 44)
    }

    // MARK: - 播放与控制

    private var playbackControlSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("播放与控制")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(NeiroTheme.textSecondary)
                .padding(.horizontal, 4)
            VStack(spacing: 0) {
                audioTypePreferencesRow
                Divider().padding(.leading, 54)
                resumePromptRow
                Divider().padding(.leading, 54)
                relatedToggleRow(
                    icon: SettingsSymbol.playerPaging.systemName,
                    label: SettingsSymbol.playerPaging.title,
                    isOn: playerPagingEnabled,
                    set: { playerPagingEnabled = $0 },
                    hint: "向左滑动查看音频拾忆"
                )
            }
            .neiroCardSurface(cornerRadius: 12)
        }
        .padding(.horizontal, 20)
    }

    private var audioTypePreferencesRow: some View {
        Button {
            showAudioTypePreferences = true
        } label: {
            HStack(spacing: 12) {
                Image(systemName: SettingsSymbol.audioType.systemName)
                    .symbolVariant(.none)
                    .font(.system(size: 20))
                    .foregroundStyle(NeiroTheme.accentText)
                    .frame(width: 28)
                Text(SettingsSymbol.audioType.title)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(NeiroTheme.textPrimary)
                Spacer(minLength: 8)
                Image(systemName: "chevron.right")
                    .font(.system(size: 12))
                    .foregroundStyle(NeiroTheme.textTertiary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(SettingsSymbol.audioType.localizedTitle)
        .accessibilityHint(NeiroLocalization.string("设置自动选轨时的音频格式优先级与效果音偏好"))
    }

    /// 控制打开作品时是否询问续播，切换设置不删除断点。
    private var resumePromptRow: some View {
        HStack(spacing: 12) {
            Image(systemName: SettingsSymbol.resumePrompt.systemName)
                .symbolVariant(.none)
                .font(.system(size: 20))
                .foregroundStyle(NeiroTheme.accentText)
                .frame(width: 28)
            Text(SettingsSymbol.resumePrompt.title)
                .font(.body.weight(.semibold))
                .foregroundStyle(NeiroTheme.textPrimary)
            Spacer()
            Toggle("", isOn: Binding(
                get: { resumeSettings.askOnEnterWork },
                set: { resumeSettings.setAskOnEnterWork($0) }
            ))
            .labelsHidden()
            .tint(NeiroTheme.accentCrimson)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(minHeight: 44)
        .accessibilityLabel(SettingsSymbol.resumePrompt.localizedTitle)
        .accessibilityValue(NeiroLocalization.string(resumeSettings.askOnEnterWork ? "开启" : "关闭"))
        .accessibilityHint(NeiroLocalization.string("关闭后仍保存断点，但不弹窗、不自动续播"))
    }

    // MARK: - 浏览与内容

    private var browsingContentSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("浏览与内容")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(NeiroTheme.textSecondary)
                .padding(.horizontal, 4)
            VStack(spacing: 0) {
                blocklistRow
                Divider().padding(.leading, 54)
                relatedToggleRow(
                    icon: SettingsSymbol.homeRanking.systemName,
                    label: SettingsSymbol.homeRanking.title,
                    isOn: showRankingEntryOnHome,
                    set: { showRankingEntryOnHome = $0 },
                    hint: "控制主页是否显示官方排名入口"
                )
                Divider().padding(.leading, 54)
                relatedToggleRow(
                    icon: SettingsSymbol.blindBox.systemName,
                    label: SettingsSymbol.blindBox.title,
                    isOn: showBlindBoxEntryOnHome,
                    set: { showBlindBoxEntryOnHome = $0 },
                    hint: "控制主页顶部是否显示随心漫游入口"
                )
                Divider().padding(.leading, 54)
                relatedToggleRow(
                    icon: SettingsSymbol.multiEditionMerging.systemName,
                    label: SettingsSymbol.multiEditionMerging.title,
                    isOn: mergeWorkMultiEditions,
                    set: { mergeWorkMultiEditions = $0 },
                    hint: "多语言版本合流展示"
                )
                Divider().padding(.leading, 54)
                relatedToggleRow(
                    icon: SettingsSymbol.clipboardDetection.systemName,
                    label: SettingsSymbol.clipboardDetection.title,
                    isOn: clipboardDetectionEnabled,
                    set: { clipboardDetectionEnabled = $0 },
                    hint: "切回应用时自动识别剪贴板中的作品编号"
                )
                Divider().padding(.leading, 54)
                relatedToggleRow(
                    icon: SettingsSymbol.hideWorkSubtitles.systemName,
                    label: SettingsSymbol.hideWorkSubtitles.title,
                    isOn: hideWorkSubtitles,
                    set: { hideWorkSubtitles = $0 },
                    hint: "隐藏作品文件列表中的字幕文件"
                )
            }
            .neiroCardSurface(cornerRadius: 12)
        }
        .padding(.horizontal, 20)
    }

    private var blocklistRow: some View {
        Button {
            showBlocklist = true
        } label: {
            HStack(spacing: 12) {
                Image(systemName: SettingsSymbol.blocklist.systemName)
                    .symbolVariant(.none)
                    .font(.system(size: 20))
                    .foregroundStyle(NeiroTheme.accentText)
                    .frame(width: 28)
                Text(SettingsSymbol.blocklist.title)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(NeiroTheme.textPrimary)
                Spacer(minLength: 8)
                Image(systemName: "chevron.right")
                    .font(.system(size: 12))
                    .foregroundStyle(NeiroTheme.textTertiary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(SettingsSymbol.blocklist.localizedTitle)
        .accessibilityHint(NeiroLocalization.string("添加屏蔽规则或取消屏蔽"))
    }

    // MARK: - 关联推荐

    private var recommendationSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("关联推荐")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(NeiroTheme.textSecondary)
                .padding(.horizontal, 4)
            VStack(spacing: 0) {
                relatedToggleRow(
                    icon: SettingsSymbol.similarWorks.systemName,
                    label: SettingsSymbol.similarWorks.title,
                    isOn: relatedDisplay.showSimilarWorks,
                    set: { relatedDisplay.setShowSimilarWorks($0) },
                    hint: "在作品详情页显示相似作品推荐区"
                )
                Divider().padding(.leading, 54)
                relatedToggleRow(
                    icon: SettingsSymbol.circleWorks.systemName,
                    label: SettingsSymbol.circleWorks.title,
                    isOn: relatedDisplay.showCircleWorks,
                    set: { relatedDisplay.setShowCircleWorks($0) },
                    hint: "在作品详情页显示同一社团的其他作品"
                )
                Divider().padding(.leading, 54)
                relatedToggleRow(
                    icon: SettingsSymbol.voiceActorWorks.systemName,
                    label: SettingsSymbol.voiceActorWorks.title,
                    isOn: relatedDisplay.showVoiceActorWorks,
                    set: { relatedDisplay.setShowVoiceActorWorks($0) },
                    hint: "在作品详情页显示同一声优的其他作品"
                )
                Divider().padding(.leading, 54)
                relatedToggleRow(
                    icon: SettingsSymbol.seriesTimeline.systemName,
                    label: SettingsSymbol.seriesTimeline.title,
                    isOn: relatedDisplay.showSeriesTimeline,
                    set: { relatedDisplay.setShowSeriesTimeline($0) },
                    hint: "在作品详情页展示同系列作品"
                )
            }
            .neiroCardSurface(cornerRadius: 12)
        }
        .padding(.horizontal, 20)
    }

    // MARK: - 网络与安全

    private var networkSecuritySection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("网络与安全")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(NeiroTheme.textSecondary)
                .padding(.horizontal, 4)
            VStack(spacing: 0) {
                endpointSettingsRow
                Divider().padding(.leading, 54)
                storageRow
                Divider().padding(.leading, 54)
                disguiseSettingsRow
                Divider().padding(.leading, 54)
                backgroundBlurRow
            }
            .neiroCardSurface(cornerRadius: 12)
        }
        .padding(.horizontal, 20)
    }

    private var endpointSettingsRow: some View {
        Button {
            showEndpointSettings = true
        } label: {
            HStack(spacing: 12) {
                Image(systemName: SettingsSymbol.networkMirror.systemName)
                    .symbolVariant(.none)
                    .font(.system(size: 20))
                    .foregroundStyle(NeiroTheme.accentText)
                    .frame(width: 28)
                Text(SettingsSymbol.networkMirror.title)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(NeiroTheme.textPrimary)
                Spacer(minLength: 8)
                Image(systemName: "chevron.right")
                    .font(.system(size: 12))
                    .foregroundStyle(NeiroTheme.textTertiary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(SettingsSymbol.networkMirror.localizedTitle)
        .accessibilityValue(EndpointSettingsPresentation.modeSubtitle(endpointSettings.selectionMode))
        .accessibilityHint(NeiroLocalization.string("查看端点状态并选择镜像源"))
    }

    private var storageRow: some View {
        Button {
            showStorageView = true
        } label: {
            HStack(spacing: 12) {
                Image(systemName: SettingsSymbol.storage.systemName)
                    .symbolVariant(.none)
                    .font(.system(size: 20))
                    .foregroundStyle(NeiroTheme.accentText)
                    .frame(width: 28)
                Text(SettingsSymbol.storage.title)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(NeiroTheme.textPrimary)
                Spacer(minLength: 8)
                Image(systemName: "chevron.right")
                    .font(.system(size: 12))
                    .foregroundStyle(NeiroTheme.textTertiary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(SettingsSymbol.storage.localizedTitle)
        .accessibilityHint(NeiroLocalization.string("查看已纳管数据总量并管理图片缓存"))
    }

    private var disguiseSettingsRow: some View {
        Button {
            showDisguiseSettings = true
        } label: {
            HStack(spacing: 12) {
                Image(systemName: SettingsSymbol.disguise.systemName)
                    .symbolVariant(.none)
                    .font(.system(size: 20))
                    .foregroundStyle(NeiroTheme.accentText)
                    .frame(width: 28)
                Text(SettingsSymbol.disguise.title)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(NeiroTheme.textPrimary)
                Spacer(minLength: 8)
                Image(systemName: "chevron.right")
                    .font(.system(size: 12))
                    .foregroundStyle(NeiroTheme.textTertiary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(SettingsSymbol.disguise.localizedTitle)
        .accessibilityHint(NeiroLocalization.string("在锁屏与控制中心隐藏真实标题和封面，支持自定义图文"))
    }

    private var backgroundBlurRow: some View {
        HStack(spacing: 12) {
            Image(systemName: SettingsSymbol.backgroundPrivacy.systemName)
                .symbolVariant(.none)
                .font(.system(size: 20))
                .foregroundStyle(NeiroTheme.accentText)
                .frame(width: 28)
            Text(SettingsSymbol.backgroundPrivacy.title)
                .font(.body.weight(.semibold))
                .foregroundStyle(NeiroTheme.textPrimary)
            Spacer(minLength: 0)
            Toggle("", isOn: $blurContentInAppSwitcher)
                .labelsHidden()
                .tint(NeiroTheme.accentCrimson)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(minHeight: 44)
        .accessibilityLabel(SettingsSymbol.backgroundPrivacy.localizedTitle)
        .accessibilityValue(NeiroLocalization.string(blurContentInAppSwitcher ? "开启" : "关闭"))
        .accessibilityHint(NeiroLocalization.string("在多任务切换器中模糊遮挡内容，防止封面外露"))
    }

    // MARK: - 应用更新

    private var applicationUpdateSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("应用更新")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(NeiroTheme.textSecondary)
                .padding(.horizontal, 4)
            VStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 12) {
                        Image(systemName: SettingsSymbol.checkUpdates.systemName)
                            .symbolVariant(.none)
                            .font(.system(size: 20))
                            .foregroundStyle(NeiroTheme.accentText)
                            .frame(width: 28)

                        if updateService.isAutoCheckEnabled {
                            Text(SettingsSymbol.checkUpdates.title)
                                .font(.body.weight(.semibold))
                                .foregroundStyle(NeiroTheme.textPrimary)
                        } else {
                            HStack(spacing: 8) {
                                Text(SettingsSymbol.checkUpdates.title)
                                    .font(.body.weight(.semibold))
                                    .foregroundStyle(NeiroTheme.textPrimary)
                                Text(verbatim: "·")
                                    .font(.body.weight(.semibold))
                                    .foregroundStyle(NeiroTheme.textTertiary)
                                checkNowButton
                            }
                        }

                        Spacer(minLength: 0)
                        Toggle("", isOn: $updateService.isAutoCheckEnabled)
                            .labelsHidden()
                            .tint(NeiroTheme.accentCrimson)
                            .accessibilityLabel(SettingsSymbol.checkUpdates.localizedTitle)
                            .accessibilityValue(NeiroLocalization.string(updateService.isAutoCheckEnabled ? "开启" : "关闭"))
                    }

                    if updateService.isAutoCheckEnabled {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                ForEach(UpdateCheckCycle.allCases) { option in
                                    let isSelected = updateService.cycle == option
                                    Button {
                                        guard !isSelected else { return }
                                        updateService.cycle = option
                                    } label: {
                                        Text(option.title)
                                            .font(.footnote.weight(isSelected ? .semibold : .medium))
                                            .lineLimit(1)
                                            .foregroundStyle(isSelected ? NeiroTheme.accentText : NeiroTheme.textSecondary)
                                            .padding(.horizontal, 10)
                                            .frame(height: 26)
                                            .overlay {
                                                RoundedRectangle(cornerRadius: 7,
                                                                 style: .continuous)
                                                    .strokeBorder(NeiroTheme.accentText, lineWidth: isSelected ? 1.25 : 0)
                                            }
                                            .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                                }

                                checkNowButton
                            }
                            .padding(.vertical, 2)
                        }
                        .padding(.leading, 40)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
                .frame(minHeight: 44)
            }
            .neiroCardSurface(cornerRadius: 12)
        }
        .padding(.horizontal, 20)
    }

    private var checkNowButton: some View {
        Button {
            Task { await updateService.checkNowFromPreferences() }
        } label: {
            Group {
                if updateService.isCheckingManually {
                    NeiroSkeletonBlock(cornerRadius: 4)
                        .frame(width: 28, height: 12)
                } else {
                    Text("立即")
                        .font(.footnote.weight(.semibold))
                        .lineLimit(1)
                        .foregroundStyle(NeiroTheme.accentText)
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 26)
            .overlay {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(NeiroTheme.accentText, lineWidth: 1.25)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(updateService.isCheckingManually)
    }

    // MARK: - 通用切换行

    private func relatedToggleRow(icon: String, label: LocalizedStringKey, isOn: Bool, set: @escaping (Bool) -> Void, hint: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .symbolVariant(.none)
                .font(.system(size: 20))
                .foregroundStyle(NeiroTheme.accentText)
                .frame(width: 28)
            Text(label)
                .font(.body.weight(.semibold))
                .foregroundStyle(NeiroTheme.textPrimary)
            Spacer()
            Toggle("", isOn: Binding(get: { isOn }, set: { set($0) }))
                .labelsHidden()
                .tint(NeiroTheme.accentCrimson)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(minHeight: 44)
        .accessibilityLabel(Text(label))
        .accessibilityValue(NeiroLocalization.string(isOn ? "开启" : "关闭"))
        .accessibilityHint(hint.neiroLocalized)
    }
}
