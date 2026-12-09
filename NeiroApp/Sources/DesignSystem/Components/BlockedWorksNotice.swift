import SwiftUI

/// 只报告已加载数据中的隐藏数，不能冒充服务器全量结果数。
struct BlockedWorksNotice: View {
    var totalCount: Int? = nil
    let hiddenCount: Int
    let allHidden: Bool
    var showsToggle: Bool = true
    @Environment(BlocklistStore.self) private var blocklist: BlocklistStore?

    private var isRevealed: Bool {
        blocklist?.temporarilyRevealsBlocked ?? false
    }

    private var statusText: LocalizedStringKey {
        if isRevealed {
            return "已显示 \(hiddenCount) 部"
        } else if allHidden {
            return "已隐藏 \(hiddenCount) 部 · 当前作品均已被屏蔽"
        } else {
            return "已隐藏 \(hiddenCount) 部"
        }
    }

    var body: some View {
        if hiddenCount > 0 {
            HStack(spacing: 6) {
                HStack(spacing: 4) {
                    if let totalCount, totalCount > 0 {
                        Text("\(totalCount) 部")
                            .foregroundStyle(NeiroTheme.textSecondary)
                        Text("·")
                            .foregroundStyle(NeiroTheme.textTertiary)
                    }
                    Text(statusText)
                }
                .monospacedDigit()
                .lineLimit(1)
                .truncationMode(.tail)

                Spacer(minLength: 4)

                if showsToggle, let blocklist {
                    Button {
                        blocklist.temporarilyRevealsBlocked.toggle()
                    } label: {
                        Text(isRevealed ? "隐藏" : "显示")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(isRevealed ? NeiroTheme.textSecondary : NeiroTheme.accentText)
                            .padding(.vertical, 3)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .font(.system(size: 10.5))
            .foregroundStyle(NeiroTheme.textTertiary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 0)
            .padding(.bottom, 7)
        }
    }
}
