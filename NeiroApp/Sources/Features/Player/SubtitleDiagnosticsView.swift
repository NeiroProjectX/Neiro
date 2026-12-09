import SwiftUI

struct SubtitleDiagnosticsView: View {
    let diagnostics: [String]
    var foreground: Color = NeiroTheme.textSecondary
    @State private var isExpanded = false

    var body: some View {
        if !diagnostics.isEmpty {
            DisclosureGroup("解析提示（\(diagnostics.count)）", isExpanded: $isExpanded) {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(Array(diagnostics.enumerated()), id: \.offset) { _, message in
                            Text(message).frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.vertical, 3)
                        }
                    }
                }
                .scrollIndicators(.hidden)
                .frame(height: min(CGFloat(diagnostics.count) * 44, 220))
            }
            .font(.caption)
            .foregroundStyle(foreground)
        }
    }
}
