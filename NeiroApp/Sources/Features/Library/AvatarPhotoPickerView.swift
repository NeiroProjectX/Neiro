import SwiftUI
import PhotosUI

/// 内嵌系统照片选择器；由父级 Sheet 的 onDismiss 衔接裁剪，避免二次模态叠加。
struct AvatarPhotoPickerView: View {
    @Binding var selection: PhotosPickerItem?
    @Environment(\.dismiss) private var dismiss
    @State private var selectedDetent: PresentationDetent = .height(360)

    var body: some View {
        NavigationStack {
            PhotosPicker(selection: $selection, matching: .images) {
                EmptyView()
            }
            .photosPickerStyle(.inline)
            .navigationTitle("选择头像")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.hidden, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                        .buttonStyle(NeiroTextActionStyle())
                }
                .neiroToolbarActionBackground()
            }
        }
        .neiroSheetSurface()
        .presentationDetents([.height(360), .large], selection: $selectedDetent)
        .presentationDragIndicator(.visible)
    }
}
