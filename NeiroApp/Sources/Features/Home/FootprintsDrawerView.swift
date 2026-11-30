import SwiftUI

/// 声海拾遗紧凑操作按钮样式（8pt 方形连续倒角）。
struct FootprintCompactButtonStyle: ButtonStyle {
    let isPrimary: Bool

    init(isPrimary: Bool) {
        self.isPrimary = isPrimary
    }

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(isPrimary ? Color.white : NeiroTheme.textPrimary)
            .padding(.horizontal, 10)
            .frame(height: 28)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(isPrimary ? NeiroTheme.accentCrimson : NeiroTheme.controlFill)
            )
            .opacity(configuration.isPressed ? 0.75 : 1.0)
    }
}

/// 声海拾遗试听历史面板。
@MainActor
struct FootprintsDrawerView: View {
    let api: AsmrAPI
    var store: FootprintsStore = .shared
    let onSelectForPreview: (Work) -> Void
    let onSelectForReveal: (Work) -> Void
    let onClose: () -> Void

    init(
        api: AsmrAPI,
        store: FootprintsStore = .shared,
        onSelectForPreview: @escaping (Work) -> Void,
        onSelectForReveal: @escaping (Work) -> Void,
        onClose: @escaping () -> Void
    ) {
        self.api = api
        self.store = store
        self.onSelectForPreview = onSelectForPreview
        self.onSelectForReveal = onSelectForReveal
        self.onClose = onClose
    }

    public var body: some View {
        VStack(spacing: 12) {
            headerBar

            if store.footprints.isEmpty {
                emptyView
            } else {
                worksList
            }
        }
        .padding(.vertical, 14)
        .frame(maxWidth: 348)
        .neiroPanelSurface(cornerRadius: 12)
    }

    private var headerBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "clock.arrow.circlepath")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(NeiroTheme.accentCrimson)

            Text(NeiroLocalization.string("试听历史"))
                .font(.headline.weight(.semibold))
                .foregroundStyle(NeiroTheme.textPrimary)

            Spacer()

            Button(action: onClose) {
                Text(NeiroLocalization.string("关闭"))
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(NeiroTheme.textSecondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 4)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(NeiroLocalization.string("关闭"))
        }
        .padding(.horizontal, 16)
    }

    private var worksList: some View {
        ScrollView(.vertical, showsIndicators: false) {
            LazyVStack(spacing: 10) {
                ForEach(store.footprints) { work in
                    footprintRow(work: work)
                }
            }
            .padding(.horizontal, 16)
        }
        .frame(maxHeight: 330)
    }

    private func footprintRow(work: Work) -> some View {
        HStack(spacing: 10) {
            // 每行左侧 48×48pt 高清方形圆角封面（8pt .continuous）
            RemoteImage(
                url: api.coverURL(workId: work.id, type: "240x240"),
                contentMode: .fill,
                targetPointSize: CGSize(width: 96, height: 96)
            )
            .frame(width: 48, height: 48)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

            // 中间展示 RJ 编号与声优名
            VStack(alignment: .leading, spacing: 3) {
                Text(work.displayId)
                    .font(.system(size: 13, weight: .bold, design: .monospaced))
                    .foregroundStyle(NeiroTheme.textPrimary)
                    .lineLimit(1)

                let vas = (work.vas ?? []).map(\.name).filter { !$0.isEmpty }
                let vaText = !vas.isEmpty ? vas.joined(separator: " / ") : work.circleTitle
                if !vaText.isEmpty {
                    Text(vaText)
                        .font(.caption)
                        .foregroundStyle(NeiroTheme.textSecondary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 4)

            // 右侧提供独立的「翻牌」与「试听」紧凑按钮（8pt 方形倒角，buttonStyle）
            HStack(spacing: 6) {
                Button {
                    onSelectForPreview(work)
                } label: {
                    Text(NeiroLocalization.string("试听"))
                }
                .buttonStyle(FootprintCompactButtonStyle(isPrimary: false))

                Button {
                    onSelectForReveal(work)
                } label: {
                    Text(NeiroLocalization.string("翻牌"))
                }
                .buttonStyle(FootprintCompactButtonStyle(isPrimary: true))
            }
        }
    }

    private var emptyView: some View {
        VStack(spacing: 8) {
            Image(systemName: "clock")
                .font(.system(size: 28))
                .foregroundStyle(NeiroTheme.textTertiary)
            Text(NeiroLocalization.string("暂无足迹记录"))
                .font(.subheadline)
                .foregroundStyle(NeiroTheme.textSecondary)
        }
        .frame(height: 140)
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 16)
    }
}
