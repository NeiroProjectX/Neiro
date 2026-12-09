import SwiftUI

struct SubtitleListIcon: View {
    enum Role {
        case library, batch, work, file

        var systemName: String {
            switch self {
            case .library: return "captions.bubble"
            case .batch: return "doc.zipper"
            case .work: return "square.stack"
            case .file: return "text.alignleft"
            }
        }
    }

    let role: Role
    var tint: Color? = nil

    var body: some View {
        Image(systemName: role.systemName)
            .symbolRenderingMode(.monochrome)
            .font(.system(size: 19, weight: .regular))
            .foregroundStyle(tint ?? NeiroTheme.accentText)
            .frame(width: 26, height: 26)
            .accessibilityHidden(true)
    }
}

/// 主操作宽体紧贴长方形按钮：文字与底板上下贴合，外部保留 44pt 触控区。
struct SubtitleCompactActionStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    var font: Font = .system(size: 13, weight: .semibold)

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(font)
            .foregroundStyle(.white)
            .lineLimit(1)
            .padding(.horizontal, 14)
            .padding(.vertical, 4)
            .background(NeiroTheme.accentCrimson,
                        in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
            .opacity(isEnabled ? (configuration.isPressed ? 0.82 : 1) : 0.45)
    }
}

/// 次级动作宽体紧贴长方形按钮（如停止、全选、取消全选），与主按钮保持同一尺寸比例。
struct SubtitleSecondaryActionStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    var font: Font = .system(size: 13, weight: .semibold)

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(font)
            .foregroundStyle(NeiroTheme.textPrimary)
            .lineLimit(1)
            .padding(.horizontal, 13)
            .padding(.vertical, 4)
            .background(NeiroTheme.controlFill,
                        in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(NeiroTheme.hairline, lineWidth: 0.6)
            }
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
            .opacity(isEnabled ? (configuration.isPressed ? 0.72 : 1) : 0.45)
    }
}
