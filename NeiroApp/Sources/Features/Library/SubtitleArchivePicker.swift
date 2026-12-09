import SwiftUI
import UIKit
import UniformTypeIdentifiers
import Foundation

@MainActor
struct SubtitleArchivePicker: UIViewControllerRepresentable {
    struct Options {
        var contentTypes: [UTType] = [.item]
        // 字幕包只用于导入；由系统提供副本，避免要求文件提供器允许原地打开原件。
        var asCopy = true
        var initialDirectoryURL: URL? = nil

        /// `asCopy` 交付的 URL 是本 App 临时目录里的副本，由 App 拥有、可以安全回收。
        /// 只有它为真时调用方才允许清理交付的副本（见 `SubtitleArchivePickerTemporaryCopy`）。
        var deliversOwnedTemporaryCopy: Bool { asCopy }
    }

    let onPick: (URL) -> Void
    let onCancel: () -> Void
    var options = Options()

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        // Providers can describe archives as public.data or public.item. The
        // importer owns format validation; picker filtering must not hide them.
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: options.contentTypes, asCopy: options.asCopy)
        picker.directoryURL = options.initialDirectoryURL
        picker.allowsMultipleSelection = false
        picker.shouldShowFileExtensions = true
        picker.view.tintColor = .systemBlue
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ picker: UIDocumentPickerViewController, context: Context) {
        picker.view.tintColor = .systemBlue
        context.coordinator.onPick = onPick
        context.coordinator.onCancel = onCancel
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(onPick: onPick, onCancel: onCancel)
    }

    @MainActor
    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        var onPick: (URL) -> Void
        var onCancel: () -> Void
        private var completed = false

        init(onPick: @escaping (URL) -> Void, onCancel: @escaping () -> Void) {
            self.onPick = onPick
            self.onCancel = onCancel
        }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            guard !completed else { return }
            completed = true
            guard let url = urls.first else { onCancel(); return }
            onPick(url)
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            guard !completed else { return }
            completed = true
            onCancel()
        }
    }
}

/// 清理文档选择器交付的临时副本文件。
/// 仅在目标位于应用临时目录且为常规文件时执行安全删除。
enum SubtitleArchivePickerTemporaryCopy {
    @discardableResult
    static func discard(_ url: URL, temporaryDirectory: URL = FileManager.default.temporaryDirectory) -> Bool {
        guard url.isFileURL else { return false }
        let root = temporaryDirectory.standardizedFileURL.resolvingSymlinksInPath()
        let rootPath = root.path.hasSuffix("/") ? String(root.path.dropLast()) : root.path
        guard !rootPath.isEmpty, rootPath != "/" else { return false }
        let canonical = url.standardizedFileURL.resolvingSymlinksInPath()
        guard canonical.path.hasPrefix(rootPath + "/") else { return false }
        guard let values = try? canonical.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
              values.isRegularFile == true, values.isSymbolicLink != true else { return false }
        do {
            try FileManager.default.removeItem(at: canonical)
            return true
        } catch {
            // 删不掉只是留下一个临时副本，已经完成的导入不受影响。
            return false
        }
    }
}
