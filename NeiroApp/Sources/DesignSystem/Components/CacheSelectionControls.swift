import SwiftUI

/// 管理栏与列表行共用的主按钮/控件倒角半径。
private let cacheControlCornerRadius: CGFloat = 6

/// 20×20 勾选圈：未选为白色细环加半透明深底，已选为品牌绯红实心加白色对号。
struct CacheSelectionIndicator: View {
    /// 勾选圈边长；列表行据此对齐行内控件槽位。
    static let size: CGFloat = 20
    let isSelected: Bool

    var body: some View {
        ZStack {
            if isSelected {
                Circle().fill(NeiroTheme.accentCrimson)
                Circle().strokeBorder(Color.white.opacity(0.9), lineWidth: 1)
                Image(systemName: "checkmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(Color.white)
            } else {
                Circle().fill(Color.black.opacity(0.4))
                Circle().strokeBorder(Color.white.opacity(0.85), lineWidth: 1.5)
            }
        }
        .frame(width: Self.size, height: Self.size)
        .accessibilityHidden(true)
    }
}

/// 行内缓存状态：进行中为百分比数字，已完成为绯红「已缓存」文字。
/// 样式与字号严格与元信息 `.caption` 对齐，未缓存行零占位不呈现。
struct CacheInlineProgress: View {
    /// 0…1；nil 表示未开始或未知。
    let fraction: Double?
    /// 是否已完整缓存。
    let isReady: Bool

    var body: some View {
        Group {
            if isReady {
                HStack(spacing: 6) {
                    Text("·")
                        .font(.caption)
                        .foregroundStyle(NeiroTheme.textTertiary)
                    Text(NeiroLocalization.string("已缓存"))
                        .font(.caption)
                        .foregroundStyle(NeiroTheme.accentCrimson)
                }
            } else if let fraction, fraction.isFinite {
                let percent = Int(min(max(fraction, 0), 1) * 100)
                HStack(spacing: 6) {
                    Text("·")
                        .font(.caption)
                        .foregroundStyle(NeiroTheme.textTertiary)
                    Text("\(percent)%")
                        .font(.caption)
                        .foregroundStyle(NeiroTheme.textSecondary)
                        .monospacedDigit()
                }
            } else {
                EmptyView()
            }
        }
        .fixedSize()
        .accessibilityHidden(true)
    }
}

/// 缓存管理栏：左侧已选信息，中部锁定切换，右侧缓存主按钮。
/// 不铺底板、不画分隔线，三个控件同为纯文字；全部文案由调用方按 `NeiroLocalization` 解析后传入。
struct CacheManagementBar: View {
    let selectedCount: Int
    let selectedBytesText: String
    let isPinned: Bool
    let isBusy: Bool
    let pinTitle: String
    let startTitle: String
    let onTogglePin: () -> Void
    let onStart: () -> Void

    var body: some View {
        // 三处文字统一取面包屑 ROOT 行的 `.caption` 字号，仅以权重区分主次。
        HStack(spacing: 8) {
            Text(selectedBytesText.isEmpty
                 ? "\(selectedCount)"
                 : "\(selectedCount) · \(selectedBytesText)")
                .font(.caption.weight(.semibold))
                .foregroundStyle(NeiroTheme.textPrimary)
                .lineLimit(1)

            Spacer(minLength: 8)

            Button(action: onTogglePin) {
                Text(pinTitle)
                    .font(.caption.weight(isPinned ? .bold : .medium))
                    // 未锁定取中性前景，与右侧绯红加粗主按钮以颜色与字重区分；锁定时才用绯红加粗标记生效。
                    .foregroundStyle(isPinned ? NeiroTheme.accentCrimson : NeiroTheme.textPrimary)
                    .lineLimit(1)
                    .padding(.vertical, 3)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button(action: onStart) {
                Text(startTitle)
                    // 与左侧锁定按钮同形态的纯文字，主操作权重靠加粗与绯红前景建立。
                    .font(.caption.weight(.bold))
                    .foregroundStyle(NeiroTheme.accentCrimson)
                    .lineLimit(1)
                    .padding(.vertical, 3)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(isBusy || selectedCount == 0)
            // 纯文字禁用态无底板可退，用整体降透明保持可辨识：0.45 明显低于启用态又不至于消失。
            .opacity(isBusy || selectedCount == 0 ? 0.45 : 1)
        }
        .padding(.horizontal, 14)
        // 顶部留出与面包屑分隔线的间隔，文字稍向下移；底部保持最小内边距。
        .padding(.top, 6)
        .padding(.bottom, 2)
        .transition(.move(edge: .top).combined(with: .opacity))
    }
}

/// 纯文字切换按钮；两态均为强调色前景，激活态用品牌绯红，并在垂直方向补足 44pt 触控热区。
struct CacheEntryButton: View {
    let title: String
    let isActive: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(isActive ? NeiroTheme.accentCrimson : NeiroTheme.accentText)
                .lineLimit(1)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// 缓存入口图标：与面包屑文件夹图标同规格的 `.caption` 线框图标，居中于 20pt 定宽槽。
/// 命中区按用户要求保持紧凑，只覆盖图标自身，不再补足整行高度；管理态由调用方换用「完成」文字入口。
struct CacheEntryIconButton: View {
    /// 无障碍标签；由调用方按当前语言解析后传入。
    let label: String
    let action: () -> Void

    // bolt.fill 全库仅此一处引用，与 arrow.down.circle 的 DL 计数、cube.box 侧栏入口均不重复。
    private static let symbolName = "bolt.fill"
    /// 固定槽边长：槽固定而图标居中，面包屑行高与标题基线不随图标变化抖动。
    private static let slotSize: CGFloat = 20

    var body: some View {
        Button(action: action) {
            Image(systemName: Self.symbolName)
                .font(.caption.weight(.medium))
                .foregroundStyle(NeiroTheme.textSecondary)
                .frame(width: Self.slotSize, height: Self.slotSize)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}

/// 缓存结果提示条：无底板、居中呈现的紧凑数据（如「7 轨已缓存 · 3 轨未完成」）。
///
/// 不承载解释性文案，不引入图标以免与既有图标语义重复；整条可点按消除。
struct CacheStatusBar: View {
    let text: String
    let onDismiss: () -> Void

    var body: some View {
        Button(action: onDismiss) {
            Text(text)
                .font(.caption.weight(.semibold))
                // 提示文字取品牌绯红，与行内进度环同色系。
                .foregroundStyle(NeiroTheme.accentCrimson)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .center)
                // 高度跟随文字，不撑固定高度：结果数据保持在低矮的单行内。
                .padding(.vertical, 2)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .transition(.move(edge: .top).combined(with: .opacity))
    }
}
