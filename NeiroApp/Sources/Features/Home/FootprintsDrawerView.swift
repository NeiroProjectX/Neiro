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
            .foregroundStyle(isPrimary ? Color.white : FloatingPanelTheme.primaryText)
            .padding(.horizontal, 10)
            .frame(height: 28)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(isPrimary ? NeiroTheme.accentCrimson : FloatingPanelTheme.secondaryActionFill)
            )
            .overlay {
                if !isPrimary {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(FloatingPanelTheme.separator, lineWidth: 0.6)
                }
            }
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
        VStack(spacing: store.footprints.isEmpty ? 18 : 8) {
            headerBar

            if store.footprints.isEmpty {
                emptyView
            } else {
                worksList
            }
        }
        .padding(.top, 16)
        .padding(.bottom, store.footprints.isEmpty ? 16 : 6)
        .frame(maxWidth: 348)
        .neiroPanelSurface(cornerRadius: NativePanelMetrics.cardCornerRadius)
    }

    private var headerBar: some View {
        ZStack {
            Text(NeiroLocalization.string("试听历史"))
                .font(.system(size: 17, weight: .bold))
                .foregroundStyle(NeiroTheme.textPrimary)

            HStack {
                Button(action: onClose) {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(NeiroTheme.textPrimary)
                        .frame(width: 34, height: 34)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(NeiroLocalization.string("返回"))
                Spacer()
            }
        }
        .frame(minHeight: 30)
        .padding(.horizontal, 14)
    }

    private var worksList: some View {
        ScrollView(.vertical, showsIndicators: false) {
            LazyVStack(spacing: 10) {
                ForEach(store.footprints) { work in
                    footprintRow(work: work)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
        }
        .frame(maxHeight: 330)
        .mask {
            VStack(spacing: 0) {
                LinearGradient(
                    colors: [.clear, .black],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: 14)
                Color.black
                LinearGradient(
                    colors: [.black, .clear],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: 14)
            }
        }
    }

    private func footprintRow(work: Work) -> some View {
        HStack(spacing: 10) {
            RemoteImage(
                url: api.coverURL(workId: work.id, type: "240x240"),
                contentMode: .fill,
                targetPointSize: CGSize(width: 96, height: 96)
            )
            .frame(width: 48, height: 48)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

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
