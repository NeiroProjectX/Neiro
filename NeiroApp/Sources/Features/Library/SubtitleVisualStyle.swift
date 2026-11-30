import SwiftUI

struct SubtitleListIcon: View {
    enum Role {
        case library, importArchive, manage, work, file

        var systemName: String {
            switch self {
            case .library: return "captions.bubble"
            case .importArchive: return "archivebox"
            case .manage: return "tray.full"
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

struct SubtitleCompactActionStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    var font: Font = .subheadline.weight(.semibold)

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(font)
            .foregroundStyle(.white)
            .lineLimit(1)
            .padding(.horizontal, 12)
            .frame(minWidth: 44, minHeight: 32)
            .background(NeiroTheme.accentCrimson,
                        in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            // The compact fill keeps the standard touch target.
            .frame(minHeight: 44)
            .contentShape(Rectangle())
            .opacity(isEnabled ? (configuration.isPressed ? 0.82 : 1) : 0.45)
    }
}
