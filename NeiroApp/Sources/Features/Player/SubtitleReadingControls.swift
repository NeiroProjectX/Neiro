import SwiftUI

struct SubtitleModePicker: View {
    @Binding var showRaw: Bool

    var body: some View {
        HStack(spacing: 8) {
            ForEach([false, true], id: \.self) { raw in
                Button { showRaw = raw } label: {
                    Text(raw ? "原文" : "正文")
                        .frame(maxWidth: .infinity)
                        .neiroSelection(isSelected: showRaw == raw)
                        .frame(minHeight: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(showRaw == raw ? .isSelected : [])
                .accessibilityIdentifier(raw ? "subtitles.mode.raw" : "subtitles.mode.body")
            }
        }
    }
}

struct SubtitleEncodingPicker: View {
    let encoding: SubtitleTextEncoding
    let onSelect: (SubtitleTextEncoding) -> Void

    var body: some View {
        NeiroCompactMenu {
            ForEach(SubtitleTextEncoding.allCases, id: \.self) { value in
                NeiroMenuButton(LocalizedStringKey(value.displayName), isSelected: encoding == value) { onSelect(value) }
            }
        } label: {
            HStack(spacing: 8) {
                Text("文本编码").foregroundStyle(NeiroTheme.textSecondary)
                Spacer(minLength: 8)
                Text(encoding.displayName.neiroLocalized).lineLimit(1)
                Image(systemName: "chevron.up.chevron.down").font(.caption)
            }
            .font(.subheadline).foregroundStyle(NeiroTheme.textPrimary)
            .frame(minHeight: 44).padding(.horizontal, 12)
            .background(NeiroTheme.controlFill,
                        in: RoundedRectangle(cornerRadius: NeiroLayout.controlCornerRadius))
        }
        .accessibilityIdentifier("subtitles.encoding")
    }
}
