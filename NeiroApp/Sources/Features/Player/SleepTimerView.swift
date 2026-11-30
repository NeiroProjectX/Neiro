import SwiftUI

/// 编辑睡眠计划；关闭保留原计划，确认后才应用草稿。
struct SleepTimerView: View {
    private let player = AudioPlayerService.shared
    @Environment(\.dismiss) private var dismiss
    @ScaledMetric(relativeTo: .body) private var statusFontSize: CGFloat = 17
    @ScaledMetric(relativeTo: .title2) private var timeFontSize: CGFloat = 24
    @ScaledMetric(relativeTo: .headline) private var moonSize: CGFloat = 20

    private let presets = [15, 20, 30, 45, 60, 90]

    /// 确认前保留本地草稿，不改变现有定时。
    enum DraftMode: Equatable {
        case none
        case existing
        case minutes(Int)
        case clock
    }

    /// 尚未提交的定时时间与曲末处理策略。
    struct TimedDraft: Equatable {
        var mode: DraftMode
        var finishCurrentTrack = false
    }

    /// 独立曲末模式暂存时间草稿，使取消选择不会新建或重置截止时间。
    enum Draft: Equatable {
        case timed(TimedDraft)
        case endOfTrack(resuming: TimedDraft)

        init(plan: SleepTimerState) {
            switch plan {
            case .inactive:
                self = .timed(TimedDraft(mode: .minutes(30)))
            case .waitingForTrackEnd(_, deadlineElapsed: false):
                self = .endOfTrack(resuming: TimedDraft(mode: .none))
            default:
                self = .timed(TimedDraft(mode: .existing, finishCurrentTrack: plan.finishCurrentTrack))
            }
        }

        var timedDraft: TimedDraft {
            switch self {
            case .timed(let value), .endOfTrack(let value): return value
            }
        }

        var selectsEndOfTrack: Bool {
            if case .endOfTrack = self { return true }
            return false
        }

        var selectsFinishCurrentTrack: Bool {
            !selectsEndOfTrack && timedDraft.finishCurrentTrack
        }

        var canConfirm: Bool {
            selectsEndOfTrack || timedDraft.mode != .none || !timedDraft.finishCurrentTrack
        }

        mutating func toggleEndOfTrack() {
            switch self {
            case .timed(let value): self = .endOfTrack(resuming: value)
            case .endOfTrack(let value): self = .timed(value)
            }
        }

        mutating func toggleFinishCurrentTrack() {
            var value = timedDraft
            value.finishCurrentTrack = selectsEndOfTrack ? true : !value.finishCurrentTrack
            self = .timed(value)
        }

        mutating func cancel() {
            self = .timed(TimedDraft(mode: .none))
        }

        mutating func selectTime(_ mode: DraftMode) {
            var value = timedDraft
            value.mode = mode
            self = .timed(value)
        }
    }

    @State private var draft = Draft(plan: .inactive)
    @State private var draftDate: Date = Date().addingTimeInterval(30 * 60)
    @State private var initialPlan: SleepTimerState?
    @State private var draftError: String?

    private let columns: [GridItem] = [
        GridItem(.flexible(), spacing: 10),
        GridItem(.flexible(), spacing: 10),
        GridItem(.flexible(), spacing: 10)
    ]

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 14) {
                    currentPlanRow

                    VStack(alignment: .leading, spacing: 10) {
                        Text("定时关闭")
                            .font(.headline)
                            .foregroundStyle(NeiroTheme.textPrimary)
                        LazyVGrid(columns: columns, spacing: 10) {
                            ForEach(presets, id: \.self) { min in
                                presetButton(min)
                            }
                        }
                    }

                    HStack(spacing: 10) {
                        Button {
                            draft.toggleEndOfTrack()
                        } label: {
                            stopOptionRow("本曲播完即停", isSelected: draft.selectsEndOfTrack)
                        }
                        .buttonStyle(.plain)
                        .accessibilityValue(draft.selectsEndOfTrack ? "已选中" : "未选中")
                        .accessibilityAddTraits(draft.selectsEndOfTrack ? .isSelected : [])
                        .accessibilityHint("不按定时时间，当前曲目结束后停止；再次点按恢复之前的时间选择")

                        Button {
                            draft.toggleFinishCurrentTrack()
                        } label: {
                            stopOptionRow("到时播完再停", isSelected: draft.selectsFinishCurrentTrack)
                        }
                        .buttonStyle(.plain)
                        .accessibilityValue(draft.selectsFinishCurrentTrack ? "已选中" : "未选中")
                        .accessibilityAddTraits(draft.selectsFinishCurrentTrack ? .isSelected : [])
                        .accessibilityHint("配合所选时间，到时等待正在播放的曲目结束再停止；取消选择则严格到时停止")
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("选择时间")
                                .font(.headline)
                                .foregroundStyle(NeiroTheme.textPrimary)
                            Spacer()
                            Text(clockPreview)
                                .font(.subheadline.weight(.semibold).monospacedDigit())
                                .foregroundStyle(!draft.selectsEndOfTrack && draft.timedDraft.mode != .none
                                                 ? NeiroTheme.accentText : NeiroTheme.textSecondary)
                        }
                        .frame(minHeight: 32)
                        DatePicker("时间", selection: Binding(
                            get: { draftDate },
                            set: {
                                draftDate = $0
                                draft.selectTime(.clock)
                            }), displayedComponents: .hourAndMinute)
                            .labelsHidden()
                            .datePickerStyle(.wheel)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 4)
                            .neiroCardSurface(cornerRadius: 12)

                        Button {
                            let now = Date()
                            draftError = nil
                            let timed = draft.timedDraft
                            if draft.selectsEndOfTrack {
                                if initialPlan != player.sleepTimerState || !retainsIndependentTrackEnd {
                                    player.setStopAfterCurrentTrack()
                                }
                                dismiss()
                                return
                            }
                            switch timed.mode {
                            case .none:
                                player.cancelSleepTimer()
                            case .existing:
                                if timed.finishCurrentTrack != initialPlan?.finishCurrentTrack {
                                    player.setSleepTimerFinishCurrentTrack(timed.finishCurrentTrack)
                                }
                            case .minutes(let min):
                                player.setSleepTimer(minutes: min, finishCurrentTrack: timed.finishCurrentTrack)
                            case .clock:
                                guard let target = normalizedDraftTarget(now: now) else {
                                    draftError = "无法计算所选时间，请重新选择"
                                    return
                                }
                                player.setSleepTimer(date: target, finishCurrentTrack: timed.finishCurrentTrack)
                            }
                            dismiss()
                        } label: {
                            Text("确认定时")
                                .frame(width: 160)
                        }
                        .buttonStyle(CompactPrimaryActionStyle())
                        .disabled(!canConfirmDraft)
                        .accessibilityLabel("确认定时 \(confirmAccessibilityHint)")
                        .frame(maxWidth: .infinity)
                        if !canConfirmDraft {
                            Text(draft.selectsEndOfTrack && player.currentTrack == nil ? "请先播放曲目" : "请先选择定时时间")
                                .font(.caption)
                                .foregroundStyle(NeiroTheme.textSecondary)
                        }
                    }

                    if let draftError {
                        Text(draftError.neiroLocalized).font(.caption).foregroundStyle(NeiroTheme.dangerText)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.top, 20)
                .padding(.bottom, NeiroLayout.pageBottomSpacing)
            }
            .scrollBounceBehavior(.basedOnSize)
            .background(NeiroTheme.background)
            .navigationTitle("睡眠定时")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.hidden, for: .navigationBar)
            .tint(NeiroTheme.accentCrimson)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                        .buttonStyle(NeiroTextActionStyle())
                }
                .neiroToolbarActionBackground()
            }
        }
        .neiroSheetSurface()
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .onAppear(perform: loadCurrentPlan)
    }

    private var retainsCountdown: Bool {
        !draft.selectsEndOfTrack && draft.timedDraft.mode == .existing && initialPlan?.deadline != nil
    }

    private var retainsIndependentTrackEnd: Bool {
        guard let initialPlan else { return false }
        if case .waitingForTrackEnd(_, deadlineElapsed: false) = initialPlan { return true }
        return false
    }

    private func loadCurrentPlan() {
        let plan = player.sleepTimerState
        initialPlan = plan
        draft = Draft(plan: plan)
        draftDate = plan.deadline ?? Date().addingTimeInterval(30 * 60)
        draftError = nil
    }

    private var canConfirmDraft: Bool {
        guard draft.canConfirm else { return false }
        if draft.selectsEndOfTrack { return player.currentTrack != nil }
        if draft.timedDraft.mode == .existing { return player.sleepTimerState != .inactive }
        return draft.timedDraft.mode != .none || player.sleepTimerState != .inactive
    }

    private func cancelTimer() {
        player.cancelSleepTimer()
        draft.cancel()
        initialPlan = .inactive
        draftDate = Date().addingTimeInterval(30 * 60)
        draftError = nil
    }

    // MARK: - 停止选项与分钟预设

    /// `title` 用 `LocalizedStringKey`：`Text(String)` 是原样显示的重载，不会查语言表。
    private func stopOptionRow(_ title: LocalizedStringKey, isSelected: Bool) -> some View {
        HStack(spacing: 4) {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .fixedSize(horizontal: false, vertical: true)
            Image(systemName: "checkmark")
                .font(.caption.weight(.bold))
                .opacity(isSelected ? 1 : 0)
                .accessibilityHidden(true)
        }
        .foregroundStyle(NeiroTheme.selectionForeground(isSelected))
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, minHeight: 40)
        .background(NeiroTheme.selectionFill(isSelected), in: RoundedRectangle(cornerRadius: 8))
        .overlay {
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(.white.opacity(isSelected ? 0.85 : 0), lineWidth: 1)
        }
        .frame(minHeight: 44)
        .contentShape(Rectangle())
    }

    private func presetButton(_ minutes: Int) -> some View {
        let selected = !draft.selectsEndOfTrack && draft.timedDraft.mode == .minutes(minutes)
        return Button {
            draft.selectTime(.minutes(minutes))
        } label: {
            VStack(spacing: 4) {
                Text("\(minutes)")
                    .font(.system(size: 20, weight: .bold).monospacedDigit())
                Text("分钟")
                    .font(.caption)
            }
            .frame(maxWidth: .infinity, minHeight: 44)
            .neiroSelection(isSelected: selected)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(minutes) 分钟后停止")
        .accessibilityValue(selected ? "已选中" : "")
    }

    // MARK: - 生效计划

    @ViewBuilder
    private var currentPlanRow: some View {
        if player.sleepTimerState != .inactive {
            HStack(alignment: .center, spacing: 12) {
                HStack(alignment: .center, spacing: 11) {
                    Image(systemName: "moon.fill")
                        .font(.system(size: moonSize, weight: .semibold))
                        .foregroundStyle(NeiroTheme.accentText)
                        .accessibilityHidden(true)
                    currentPlanText
                        .font(.system(size: statusFontSize, weight: .medium))
                        .foregroundStyle(NeiroTheme.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityLabel(currentPlanDescription)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Button("取消", action: cancelTimer)
                    .buttonStyle(SleepTimerCancelButtonStyle())
                    .fixedSize(horizontal: true, vertical: false)
                    .accessibilityLabel("取消定时")
                    .accessibilityHint("立即取消当前计划，继续播放，可重新设置")
            }
            .frame(minHeight: 44)
        }
    }

    private var currentPlanDescription: String {
        if let status = countdownStatus {
            return "\(status.day) \(status.time)\(status.ending)"
        }
        return player.sleepTimerDescription
    }

    private var currentPlanText: Text {
        guard let status = countdownStatus else { return Text(player.sleepTimerDescription) }
        return Text("\(status.day) ")
            + Text(status.time)
                .font(.system(size: timeFontSize, weight: .semibold).monospacedDigit())
            + Text(" \(status.ending)")
    }

    /// 三段文案各自先解析：拼成 `String` 后再查表是查不到的。
    private var countdownStatus: (day: String, time: String, ending: String)? {
        guard case .countdown(let deadline, let finish) = player.sleepTimerState else {
            return nil
        }
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        let day = NeiroLocalization.string(
            Calendar.current.isDateInTomorrow(deadline) ? "明天" : "今天")
        return (day, formatter.string(from: deadline),
                NeiroLocalization.string(finish ? "到时播完再停" : "停止"))
    }

    // MARK: - 时间预览与归一化

    /// 将滚轮时分与当前日期组合，避免其隐藏日期跨午夜后影响结果。
    private func normalizedDraftTarget(now: Date) -> Date? {
        Self.normalizedClockTarget(selected: draftDate, now: now)
    }

    /// 将选定的时分解释为目标时刻：晚于当前时间归入当天，早于当前时间顺延至次日。
    static func normalizedClockTarget(selected: Date, now: Date, calendar: Calendar = .current) -> Date? {
        let parts = calendar.dateComponents([.hour, .minute], from: selected)
        guard let hour = parts.hour, let minute = parts.minute else { return nil }
        guard let sameDay = calendar.date(bySettingHour: hour, minute: minute, second: 0, of: now) else {
            return nil
        }
        if sameDay > now { return sameDay }
        if calendar.isDate(sameDay, equalTo: now, toGranularity: .minute) {
            return sameDay.addingTimeInterval(60)
        }
        return calendar.date(byAdding: .day, value: 1, to: sameDay)
    }

    /// 根据当前草稿模式计算预览目标时间。
    private var previewTarget: Date? {
        if draft.selectsEndOfTrack { return nil }
        switch draft.timedDraft.mode {
        case .minutes(let min):
            return Date().addingTimeInterval(TimeInterval(min) * 60)
        case .clock:
            return normalizedDraftTarget(now: Date())
        case .existing:
            return retainsCountdown ? draftDate : normalizedDraftTarget(now: Date())
        case .none:
            return nil
        }
    }

    /// 时钟预览：日期与前后缀都按应用内语言拼，`String` 通道不会查表。
    private var clockPreview: String {
        guard let target = previewTarget else {
            return NeiroLocalization.string("请选择有效时间")
        }
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        let label = f.string(from: target)
        let cal = Calendar.current
        let template = cal.isDateInTomorrow(target) ? "明天 %@" : "今天 %@"
        return String(format: NeiroLocalization.string(template), label)
    }

    private var confirmAccessibilityHint: String {
        if draft.selectsEndOfTrack { return NeiroLocalization.string("当前曲目结束后停止") }
        let draftFinishCurrentTrack = draft.timedDraft.finishCurrentTrack
        let finishSuffix = NeiroLocalization.string(
            draftFinishCurrentTrack ? "播完当前曲目再停止" : "停止")
        switch draft.timedDraft.mode {
        case .none:
            return NeiroLocalization.string(
                draftFinishCurrentTrack ? "请先选择定时时间" : "取消现有定时")
        case .existing:
            guard draftFinishCurrentTrack != initialPlan?.finishCurrentTrack else {
                return player.sleepTimerDescription
            }
            switch player.sleepTimerState {
            case .inactive:
                return NeiroLocalization.string("保留未设置状态")
            case .countdown:
                return "\(clockPreview)\(finishSuffix)"
            case .waitingForTrackEnd(_, let elapsed):
                if draftFinishCurrentTrack {
                    return NeiroLocalization.string("当前曲目结束后停止")
                }
                return NeiroLocalization.string(elapsed ? "立即停止" : "取消曲末停止")
            }
        case .minutes(let min):
            return String(format: NeiroLocalization.string("%lld 分钟后%@"), min, finishSuffix)
        case .clock:
            return "\(clockPreview)\(finishSuffix)"
        }
    }
}

/// 取消为次要动作，缩小色块并保留独立的标准触摸区域。
private struct SleepTimerCancelButtonStyle: ButtonStyle {
    @ScaledMetric(relativeTo: .footnote) private var fontSize: CGFloat = 14

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: fontSize, weight: .semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(NeiroTheme.destructiveAccent, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .opacity(configuration.isPressed ? 0.8 : 1)
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
    }
}
