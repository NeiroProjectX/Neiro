import SwiftUI

/// 音频偏好：自动选轨策略、播放行为与纯手势拖拽格式优先级排序。
struct AudioTypePreferencesView: View {
    @AppStorage(TrackSelectionPolicy.audioFormatOrderStorageKey)
    private var storedFormatOrder = TrackSelectionPolicy.defaultAudioFormatOrderStorageValue
    @AppStorage(TrackSelectionPolicy.preferNoSoundEffectsStorageKey)
    private var preferNoSoundEffects = false
    @AppStorage(TrackSelectionPolicy.preferLossyFormatsStorageKey)
    private var preferLossyFormats = false
    @AppStorage(TrackSelectionPolicy.preferSleepVersionStorageKey)
    private var preferSleepVersion = false
    @AppStorage(PlayerPreferencesKeys.seekStepSeconds)
    private var seekStepSeconds = 15
    @AppStorage(PlayerPreferencesKeys.sleepFadeOutEnabled)
    private var sleepFadeOutEnabled = true
    @AppStorage(PlayerPreferencesKeys.rewindOnInterruption)
    private var rewindOnInterruption = true

    @Environment(\.dismiss) private var dismiss
    @State private var draggedFormat: String?
    @State private var dragStartIndex: Int = 0
    @State private var dragRowStride: CGFloat = 46
    @State private var currentDragTranslationY: CGFloat = 0
    @State private var rowFrames: [String: CGRect] = [:]
    @State private var lastSwapTimestamp: TimeInterval = 0
    @GestureState private var isReorderGestureActive = false

    private static let reorderCoordinateSpace = "neiro.audioFormat.reorderArea"

    private var audioFormats: [String] {
        TrackSelectionPolicy.audioFormatOrder(from: storedFormatOrder)
    }

    private var normalizedSeekStep: Int {
        PlayerPreferencesKeys.normalizedSeekStep(seekStepSeconds)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Color.clear.frame(height: TransparentHeaderStyle.secondary.slotHeight)

                autoSelectionSection
                playbackBehaviorSection
                formatPrioritySection
            }
            .padding(.horizontal, 20)
            .miniPlayerContentPadding()
        }
        .scrollIndicators(.hidden)
        .scrollBounceBehavior(.basedOnSize)
        .scrollDisabled(draggedFormat != nil)
        .background(NeiroTheme.background, ignoresSafeAreaEdges: .bottom)
        .transparentHeader(.secondary, NeiroLocalization.string("音频偏好")) { dismiss() }
        .onChange(of: isReorderGestureActive) { _, isActive in
            if !isActive { resetDragState() }
        }
        .onDisappear { resetDragState() }
    }

    // MARK: - 自动选轨

    private var autoSelectionSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionTitle("自动选轨")
            VStack(spacing: 0) {
                toggleRow("纯声优先", isOn: $preferNoSoundEffects)
                Divider().padding(.horizontal, 14)
                toggleRow("弱网优先有损", isOn: $preferLossyFormats)
                Divider().padding(.horizontal, 14)
                toggleRow("助眠版本优先", isOn: $preferSleepVersion)
            }
            .neiroCardSurface(cornerRadius: 12)
        }
    }

    // MARK: - 播放行为

    private var playbackBehaviorSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionTitle("播放行为")
            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    Text("快进快退步长")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(NeiroTheme.textPrimary)
                    Spacer(minLength: 8)
                    NeiroInlineSegmentTrack {
                        ForEach(PlayerPreferencesKeys.supportedSeekSteps, id: \.self) { step in
                            let selected = normalizedSeekStep == step
                            Button {
                                guard seekStepSeconds != step else { return }
                                seekStepSeconds = step
                            } label: {
                                Text(String(format: NeiroLocalization.string("%lld秒"), step))
                                    .neiroInlineSegmentChip(isSelected: selected, monospacedDigit: true)
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(selected ? .isSelected : [])
                        }
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
                .frame(minHeight: 44)

                Divider().padding(.horizontal, 14)
                toggleRow("定时结束渐弱", isOn: $sleepFadeOutEnabled)
                Divider().padding(.horizontal, 14)
                toggleRow("打断恢复回退 3 秒", isOn: $rewindOnInterruption)
            }
            .neiroCardSurface(cornerRadius: 12)
        }
    }

    // MARK: - 格式优先级

    private var formatPrioritySection: some View {
        let formats = audioFormats
        return VStack(alignment: .leading, spacing: 8) {
            sectionTitle("格式优先级")
            VStack(spacing: 6) {
                ForEach(Array(formats.enumerated()), id: \.element) { index, format in
                    reorderableFormatRow(index: index, format: format, in: formats)
                }
            }
            .coordinateSpace(name: Self.reorderCoordinateSpace)
            .onPreferenceChange(FormatRowFramePreferenceKey.self) { frames in
                rowFrames.merge(frames) { _, new in new }
            }
        }
    }

    private func reorderableFormatRow(index: Int, format: String, in formats: [String]) -> some View {
        let isDragging = draggedFormat == format
        let currentIndex = formats.firstIndex(of: format) ?? index
        let shiftedSlots = isDragging ? (currentIndex - dragStartIndex) : 0
        let visualOffsetY = isDragging ? (currentDragTranslationY - CGFloat(shiftedSlots) * dragRowStride) : 0

        return formatRow(index: index, format: format, isDragging: isDragging)
            .background {
                GeometryReader { proxy in
                    Color.clear.preference(
                        key: FormatRowFramePreferenceKey.self,
                        value: [format: proxy.frame(in: .named(Self.reorderCoordinateSpace))]
                    )
                }
            }
            .scaleEffect(isDragging ? 1.022 : 1.0)
            .shadow(
                color: isDragging ? Color.black.opacity(0.16) : .clear,
                radius: isDragging ? 10 : 0,
                x: 0,
                y: isDragging ? 5 : 0
            )
            .offset(y: visualOffsetY)
            .zIndex(isDragging ? 100 : 0)
            .animation(.spring(response: 0.22, dampingFraction: 0.86), value: formats)
            .animation(.easeOut(duration: 0.16), value: isDragging)
            .gesture(reorderGesture(for: format))
    }

    private func formatRow(index: Int, format: String, isDragging: Bool) -> some View {
        HStack(spacing: 12) {
            Text("\(index + 1)")
                .font(.caption.monospacedDigit().weight(.bold))
                .foregroundStyle(.white)
                .frame(width: 22, height: 22)
                .background(NeiroTheme.accentCrimson, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            Text(format.uppercased())
                .font(.body.weight(.medium))
                .foregroundStyle(NeiroTheme.textPrimary)
            Spacer()
        }
        .padding(.horizontal, 14)
        .frame(height: 42)
        .background(NeiroTheme.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(isDragging ? NeiroTheme.accentCrimson.opacity(0.65) : NeiroTheme.hairline, lineWidth: isDragging ? 1 : 0.5)
        }
        .contentShape(Rectangle())
    }

    private func reorderGesture(for format: String) -> some Gesture {
        LongPressGesture(minimumDuration: 0.22)
            .sequenced(before: DragGesture(minimumDistance: 0, coordinateSpace: .named(Self.reorderCoordinateSpace)))
            .updating($isReorderGestureActive) { _, active, _ in
                active = true
            }
            .onChanged { value in
                guard case .second(true, let dragValue) = value else { return }
                beginDragIfNeeded(for: format)
                if let dragValue {
                    updateDragTranslation(dragValue.translation.height, for: format)
                }
            }
            .onEnded { _ in
                resetDragState()
            }
    }

    private func beginDragIfNeeded(for format: String) {
        guard draggedFormat != format else { return }
        let current = audioFormats
        guard current.count > 1,
              let startIdx = current.firstIndex(of: format) else { return }
        draggedFormat = format
        dragStartIndex = startIdx
        let rowHeight = rowFrames[format]?.height ?? 40
        dragRowStride = rowHeight + 6
        currentDragTranslationY = 0
        NeiroHaptics.impact(.medium)
    }

    private func updateDragTranslation(_ translationY: CGFloat, for format: String) {
        guard draggedFormat == format else { return }
        currentDragTranslationY = translationY
        var current = audioFormats
        guard let currentIndex = current.firstIndex(of: format) else { return }

        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastSwapTimestamp >= 0.08 else { return }

        let desiredOffsetSlots = Int((translationY / max(dragRowStride, 36)).rounded())
        let targetIndex = min(max(0, dragStartIndex + desiredOffsetSlots), current.count - 1)
        guard targetIndex != currentIndex else { return }

        lastSwapTimestamp = now
        let destinationOffset = targetIndex > currentIndex ? targetIndex + 1 : targetIndex
        current.move(fromOffsets: IndexSet(integer: currentIndex), toOffset: destinationOffset)
        withAnimation(.spring(response: 0.22, dampingFraction: 0.86)) {
            storedFormatOrder = current.joined(separator: ",")
        }
        NeiroHaptics.impact(.light)
    }

    private func resetDragState() {
        guard draggedFormat != nil else { return }
        withAnimation(.spring(response: 0.22, dampingFraction: 0.86)) {
            draggedFormat = nil
            currentDragTranslationY = 0
            dragStartIndex = 0
        }
    }

    private func toggleRow(_ title: LocalizedStringKey, isOn: Binding<Bool>) -> some View {
        Toggle(title, isOn: isOn)
            .toggleStyle(.switch)
            .tint(NeiroTheme.accentCrimson)
            .font(.body.weight(.semibold))
            .foregroundStyle(NeiroTheme.textPrimary)
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .frame(minHeight: 44)
    }

    private func sectionTitle(_ key: LocalizedStringKey) -> some View {
        Text(key)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(NeiroTheme.textSecondary)
            .padding(.horizontal, 4)
    }
}

private struct FormatRowFramePreferenceKey: PreferenceKey {
    static var defaultValue: [String: CGRect] = [:]
    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue()) { _, new in new }
    }
}
