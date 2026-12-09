import SwiftUI

/// 音频类型偏好：持久化格式优先级与自动选轨时的纯人声偏好。
struct AudioTypePreferencesView: View {
    @AppStorage(TrackSelectionPolicy.audioFormatOrderStorageKey)
    private var storedFormatOrder = TrackSelectionPolicy.defaultAudioFormatOrderStorageValue
    @AppStorage(TrackSelectionPolicy.preferNoSoundEffectsStorageKey)
    private var preferNoSoundEffects = false

    @Environment(\.dismiss) private var dismiss
    @Environment(\.miniPlayerBottomSpacing) private var miniPlayerBottomSpacing
    @State private var editMode: EditMode = .inactive

    private var audioFormats: [String] {
        TrackSelectionPolicy.audioFormatOrder(from: storedFormatOrder)
    }

    var body: some View {
        List {
            Section {
                Toggle("纯声优先", isOn: $preferNoSoundEffects)
                    .toggleStyle(.switch)
                    .tint(NeiroTheme.accent)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(NeiroTheme.textPrimary)
                    .frame(minHeight: 44)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 4)
                    .background(NeiroTheme.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .listRowInsets(EdgeInsets(top: 4, leading: 20, bottom: 4, trailing: 20))
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                    .accessibilityLabel("纯声优先")
                    .accessibilityValue(preferNoSoundEffects ? "开启" : "关闭")
                    .accessibilityHint("自动选轨时优先选择无效果音的纯人声版本")
            } header: {
                Text("自动选轨")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(NeiroTheme.textSecondary)
                    .textCase(nil)
            }
            .listSectionSeparator(.hidden)

            Section {
                ForEach(Array(audioFormats.enumerated()), id: \.element) { index, format in
                    HStack(spacing: 12) {
                        Text("\(index + 1)")
                            .font(.caption.monospacedDigit().weight(.semibold))
                            .foregroundStyle(.white)
                            .frame(width: 24, height: 24)
                            .background(NeiroTheme.accentCrimson, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        Text(format.uppercased())
                            .font(.body.weight(.medium))
                            .foregroundStyle(NeiroTheme.textPrimary)
                        Spacer()
                    }
                    .frame(minHeight: 44)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 4)
                    .background(NeiroTheme.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .contentShape(.dragPreview, RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .listRowInsets(EdgeInsets(top: 4, leading: 20, bottom: 4, trailing: 20))
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                }
                .onMove(perform: moveFormats)
            } header: {
                Text("格式优先级")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(NeiroTheme.textSecondary)
                    .textCase(nil)
            }
            .listSectionSeparator(.hidden)
        }
        .listStyle(.plain)
        .listSectionSpacing(12)
        .scrollContentBackground(.hidden)
        .scrollIndicators(.hidden)
        .contentMargins(.top, TransparentHeaderStyle.secondary.slotHeight, for: .scrollContent)
        .contentMargins(.bottom, miniPlayerBottomSpacing, for: .scrollContent)
        .background(NeiroTheme.background, ignoresSafeAreaEdges: .bottom)
        .environment(\.editMode, $editMode)
        .transparentHeader(.secondary, NeiroLocalization.string("音频偏好"), onBack: { dismiss() }) {
            TransparentHeaderManageButton(
                isManaging: editMode == .active,
                systemImage: "arrow.up.and.down.text.horizontal",
                inactiveLabel: "排序",
                activeLabel: "完成"
            ) {
                editMode = editMode == .active ? .inactive : .active
            }
            .accessibilityHint("进入编辑模式后拖动右侧手柄调整优先级")
        }
    }

    private func moveFormats(from source: IndexSet, to destination: Int) {
        var reordered = audioFormats
        reordered.move(fromOffsets: source, toOffset: destination)
        storedFormatOrder = reordered.joined(separator: ",")
    }
}
