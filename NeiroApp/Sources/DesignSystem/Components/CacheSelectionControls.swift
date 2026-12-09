import SwiftUI

private let cacheControlCornerRadius: CGFloat = 6

/// 17×17 勾选圈：未选为轻量细环，已选为主题强调色实心加白色对号。
struct CacheSelectionIndicator: View {
    /// 勾选圈边长；列表行据此对齐行内控件槽位。
    static let size: CGFloat = 17
    let isSelected: Bool

    var body: some View {
        ZStack {
            if isSelected {
                Circle().fill(NeiroTheme.accentCrimson)
                Image(systemName: "checkmark")
                    .font(.system(size: 9.5, weight: .bold))
                    .foregroundStyle(Color.white)
            } else {
                Circle().strokeBorder(NeiroTheme.textTertiary.opacity(0.6), lineWidth: 1.5)
            }
        }
        .frame(width: Self.size, height: Self.size)
        .accessibilityHidden(true)
    }
}

/// 行内缓存状态：进行中为强调色百分比，已完成为成功色「已缓存」文字；未缓存行零占位不呈现。
struct CacheInlineProgress: View {
    /// 0…1；nil 表示未开始或未知。
    let fraction: Double?
    /// 是否已完整缓存。
    let isReady: Bool

    var body: some View {
        Group {
            if isReady {
                HStack(spacing: 4) {
                    Text("·")
                        .font(.system(size: 10))
                        .foregroundStyle(NeiroTheme.textTertiary)
                    Text(NeiroLocalization.string("已缓存"))
                        .font(.system(size: 10))
                        .foregroundStyle(NeiroTheme.successText)
                }
            } else if let fraction, fraction.isFinite {
                let percent = Int(min(max(fraction, 0), 1) * 100)
                HStack(spacing: 4) {
                    Text("·")
                        .font(.system(size: 10))
                        .foregroundStyle(NeiroTheme.textTertiary)
                    Text("\(percent)%")
                        .font(.system(size: 10).monospacedDigit())
                        .foregroundStyle(NeiroTheme.accentText)
                }
            } else {
                EmptyView()
            }
        }
        .fixedSize()
        .accessibilityHidden(true)
    }
}

/// 缓存管理栏：左侧全选按钮与已选轨数摘要，右侧锁定与开始操作按钮。
struct CacheManagementBar: View {
    let selectedCount: Int
    let selectedBytesText: String
    let isPinned: Bool
    let isBusy: Bool
    let selectAllTitle: String
    let pinTitle: String
    let startTitle: String
    let onToggleSelectAll: () -> Void
    let onTogglePin: () -> Void
    let onStart: () -> Void

    private var canStart: Bool { !isBusy && selectedCount > 0 }

    private var summaryText: String {
        let countText = String(format: NeiroLocalization.string("%lld 轨"), selectedCount)
        return selectedBytesText.isEmpty ? countText : "\(countText) · \(selectedBytesText)"
    }

    var body: some View {
        HStack(spacing: 8) {
            Button(action: onToggleSelectAll) {
                Text(selectAllTitle)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(NeiroTheme.textSecondary)
                    .lineLimit(1)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(
                        NeiroTheme.controlFill,
                        in: RoundedRectangle(cornerRadius: cacheControlCornerRadius, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: cacheControlCornerRadius, style: .continuous)
                            .strokeBorder(NeiroTheme.hairline, lineWidth: 0.5)
                    )
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Text(summaryText)
                .font(.system(size: 11.5, weight: .semibold).monospacedDigit())
                .foregroundStyle(NeiroTheme.textPrimary)
                .lineLimit(1)

            Spacer(minLength: 6)

            Button(action: onTogglePin) {
                Text(pinTitle)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(isPinned ? NeiroTheme.accentText : NeiroTheme.textSecondary)
                    .lineLimit(1)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(
                        NeiroTheme.controlFill,
                        in: RoundedRectangle(cornerRadius: cacheControlCornerRadius, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: cacheControlCornerRadius, style: .continuous)
                            .strokeBorder(isPinned ? NeiroTheme.accentCrimson.opacity(0.9) : NeiroTheme.hairline,
                                          lineWidth: isPinned ? 0.7 : 0.5)
                    )
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button(action: onStart) {
                Text(startTitle)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(canStart ? .white : NeiroTheme.textTertiary)
                    .lineLimit(1)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 4)
                    .background(
                        canStart ? NeiroTheme.accentCrimson : NeiroTheme.controlFill,
                        in: RoundedRectangle(cornerRadius: cacheControlCornerRadius, style: .continuous)
                    )
                    .overlay {
                        if !canStart {
                            RoundedRectangle(cornerRadius: cacheControlCornerRadius, style: .continuous)
                                .strokeBorder(NeiroTheme.hairline, lineWidth: 0.5)
                        }
                    }
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!canStart)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .neiroCardSurface(cornerRadius: 9)
        .transition(.move(edge: .top).combined(with: .opacity))
    }
}

/// 面包屑栏右侧的纯文字微按钮入口：「缓存」为轻描边微暗按钮，管理态「完成」为主题强调色实底。
struct CacheEntryTextButton: View {
    let title: String
    let isActive: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(isActive ? .white : NeiroTheme.textPrimary)
                .lineLimit(1)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(
                    isActive ? NeiroTheme.accentCrimson : NeiroTheme.controlFill,
                    in: RoundedRectangle(cornerRadius: cacheControlCornerRadius, style: .continuous)
                )
                .overlay {
                    if !isActive {
                        RoundedRectangle(cornerRadius: cacheControlCornerRadius, style: .continuous)
                            .strokeBorder(NeiroTheme.hairline, lineWidth: 0.5)
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
    }
}

/// 主站与外部音源共享的紧凑面包屑轨道修饰，保持限宽省略与实色强调高亮一致。
struct NeiroBreadcrumbTrackModifier: ViewModifier {
    func body(content: Content) -> some View {
        content
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .frame(minHeight: 36)
            .neiroCardSurface(cornerRadius: 9)
    }
}

struct NeiroBreadcrumbSegmentModifier: ViewModifier {
    let isHighlighted: Bool
    let isCurrent: Bool

    func body(content: Content) -> some View {
        content
            .font(.system(size: 11.5, weight: isCurrent ? .semibold : .medium))
            .foregroundStyle(isHighlighted ? .white : NeiroTheme.textSecondary)
            .padding(.horizontal, isHighlighted ? 8 : 5)
            .padding(.vertical, isHighlighted ? 4 : 3)
            .background(
                isHighlighted ? NeiroTheme.accentCrimson : .clear,
                in: RoundedRectangle(cornerRadius: cacheControlCornerRadius, style: .continuous)
            )
            .frame(minHeight: 26)
            .contentShape(Rectangle())
    }
}

/// 缓存结果与失败提示条：采用紧凑微卡底衬与左侧状态竖线区分异常与完成，支持点按关闭。
struct CacheStatusBar: View {
    let text: String
    var isError: Bool = false
    let onDismiss: () -> Void

    var body: some View {
        Button(action: onDismiss) {
            HStack(spacing: 9) {
                RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                    .fill(isError ? NeiroTheme.dangerText : NeiroTheme.accentCrimson)
                    .frame(width: 3, height: 15)

                Text(text)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(isError ? NeiroTheme.dangerText : NeiroTheme.textPrimary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)

                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(NeiroTheme.textTertiary)
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 8)
            .neiroCardSurface(cornerRadius: 9)
            .overlay {
                if isError {
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .strokeBorder(NeiroTheme.dangerText.opacity(0.42), lineWidth: 0.75)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .transition(.move(edge: .top).combined(with: .opacity))
    }
}
