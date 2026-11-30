import SwiftUI

/// 歌单文字至少与封面等高，标签换行时扩展行高并保留标题间距。
struct PlaylistRowTextLayout<Title: View, Metadata: View>: View {
    @ViewBuilder var title: Title
    @ViewBuilder var metadata: Metadata

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            title
                .padding(.top, 12)
            Spacer(minLength: 10)
            metadata.fixedSize(horizontal: false, vertical: true)
        }
        .frame(minHeight: 70, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
    }
}
