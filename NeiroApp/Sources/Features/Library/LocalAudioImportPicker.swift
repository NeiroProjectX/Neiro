import Foundation
import UIKit
import UniformTypeIdentifiers

/// 构造精简且宽容的音频与归档 UTType 集合：
/// 保留通用顶层类型、核心显式归档 UTI 及非动态运行时扩展名反查（绕过第三方 App 抢注 `.7z`/`.rar` UTI），
/// 避免塞入大量 `dyn.*` 动态类型触发 iOS 远程文件选择器校验失败。
enum LocalAudioImportContentTypes {
    private static let explicitArchiveIdentifiers: [String] = [
        "org.7-zip.7-zip-archive",
        "com.7-zip.7-zip-archive",
        "public.7z-archive",
        "com.rarlab.rar-archive",
        "public.rar-archive",
        "public.tar-archive",
        "org.gnu.gnu-zip-archive",
        "org.gnu.gnu-zip-tar-archive",
        "org.tukaani.xz-archive",
        "com.apple.archive"
    ]

    private static let runtimeProbedExtensions: [String] = [
        "7z", "rar", "zip", "tar", "gz", "tgz", "xz", "txz", "lzh", "cab", "iso",
        "001", "z01", "r00"
    ]

    static let filesAndArchives: [UTType] = {
        var seen = Set<String>()
        var types: [UTType] = []
        func appendUnique(_ type: UTType?) {
            guard let type, seen.insert(type.identifier).inserted else { return }
            types.append(type)
        }

        for base: UTType in [.item, .data, .content, .archive, .zip, .gzip, .audio] {
            appendUnique(base)
        }
        for id in explicitArchiveIdentifiers {
            appendUnique(UTType(id))
        }
        for ext in runtimeProbedExtensions {
            if let probed = UTType(filenameExtension: ext), !probed.isDynamic {
                appendUnique(probed)
            }
        }
        return types
    }()
}

/// 直接以 UIKit 模态呈现文件/压缩包选择器（`asCopy: true` 支持多选与 iCloud 自动下载）；
/// 通过 `UIView.appearance` 锁定系统蓝，不在 `present` 前提前触发 `picker.view` 加载或覆写 `presentationController.delegate`。
@MainActor
final class LocalAudioDocumentPickerPresenter: NSObject, UIDocumentPickerDelegate {
    static let shared = LocalAudioDocumentPickerPresenter()

    private static var didConfigureAppearance = false
    private var onPick: (([URL]) -> Void)?
    private var onCancel: (() -> Void)?
    private weak var activePicker: UIDocumentPickerViewController?
    private var finished = false

    func presentFilesAndArchives(onPick: @escaping ([URL]) -> Void,
                                 onCancel: @escaping () -> Void) {
        if let active = activePicker, active.presentingViewController != nil, !active.isBeingDismissed {
            return
        }
        guard let presenter = Self.topmostViewController() else {
            onCancel()
            return
        }
        Self.configureSystemBlueAppearanceIfNeeded()

        let picker = UIDocumentPickerViewController(
            forOpeningContentTypes: LocalAudioImportContentTypes.filesAndArchives,
            asCopy: true
        )
        picker.allowsMultipleSelection = true
        picker.shouldShowFileExtensions = true
        picker.delegate = self

        self.onPick = onPick
        self.onCancel = onCancel
        self.activePicker = picker
        self.finished = false

        if let existing = presenter.presentedViewController, existing.isBeingDismissed {
            Task { @MainActor [weak self, weak presenter] in
                try? await Task.sleep(for: .milliseconds(180))
                guard let self, let presenter,
                      self.activePicker === picker,
                      presenter.viewIfLoaded?.window != nil,
                      presenter.presentedViewController == nil else {
                    self?.finish(urls: nil)
                    return
                }
                presenter.present(picker, animated: true)
            }
        } else if presenter.presentedViewController == nil {
            presenter.present(picker, animated: true)
        } else {
            finish(urls: nil)
        }
    }

    private static func configureSystemBlueAppearanceIfNeeded() {
        guard !didConfigureAppearance else { return }
        didConfigureAppearance = true
        UIView.appearance(whenContainedInInstancesOf: [UIDocumentPickerViewController.self]).tintColor = .systemBlue
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        finish(urls: urls)
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        finish(urls: nil)
    }

    private func finish(urls: [URL]?) {
        guard !finished else { return }
        finished = true
        let pick = onPick
        let cancel = onCancel
        onPick = nil
        onCancel = nil
        activePicker = nil
        if let urls, !urls.isEmpty {
            pick?(urls)
        } else {
            cancel?()
        }
    }

    private static func topmostViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let activeScene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first
        let keyWindow = activeScene?.windows.first(where: \.isKeyWindow)
            ?? activeScene?.windows.first { !$0.isHidden }
        guard var current = keyWindow?.rootViewController else { return nil }
        while let presented = current.presentedViewController, !presented.isBeingDismissed {
            current = presented
        }
        return current
    }
}

/// 安全回收由临时副本交付到应用临时目录的源压缩包/音频文件。
enum LocalAudioPickerTemporaryCopy {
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
            return false
        }
    }
}