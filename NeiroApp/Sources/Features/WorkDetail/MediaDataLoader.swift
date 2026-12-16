import Foundation
import Observation
import UIKit

/// 加载文件预览所需的原始媒体数据，独立于缩略图缓存。
/// 图片按数据内容解码，不依赖服务端的 Content-Type。
@Observable
@MainActor
final class MediaDataLoader {
    enum LoadState: Equatable {
        case idle
        case loading
        case loaded(Data)
        case error(String)
    }

    private(set) var state: LoadState = .idle
    /// 已等待秒数（loading 时递增，供 UI 显示）。
    private(set) var elapsedSeconds: Int = 0
    private var timerTask: Task<Void, Never>?

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 90
        config.httpMaximumConnectionsPerHost = 4
        return AppNetworkSessions.shared.make(configuration: config)
    }()

    /// 加载数据；请求头由来源上下文提供，默认与 asmr.one 既有行为一致。
    func load(from urlString: String, context: SourceRequestContext = .asmrOne) async {
        let resolvedBase = context.isSelfHosted ? SelfHostedServerStore.shared.activeServer?.baseURL : nil
        guard let url = SelfHostedServerStore.resolveURLString(urlString, against: resolvedBase) else {
            state = .error("无效的地址")
            return
        }
        if url.isFileURL {
            state = .loading
            elapsedSeconds = 0
            let resolvedPath = LocalAudioPathResolver.resolveExistingPath(url.path) ?? url.path
            let canonical = URL(fileURLWithPath: resolvedPath).standardizedFileURL.resolvingSymlinksInPath().path
            var allowedRoots: [String] = []
            if let sharedWorks = LocalAudioLibraryStore.shared.worksDirectoryURL {
                allowedRoots.append(sharedWorks.standardizedFileURL.resolvingSymlinksInPath().path + "/")
            }
            if let defaultWorks = LocalAudioPathResolver.defaultWorksDirectory() {
                allowedRoots.append(defaultWorks.standardizedFileURL.resolvingSymlinksInPath().path + "/")
            }
            guard allowedRoots.contains(where: { canonical.hasPrefix($0) }) else {
                state = .error("无效的地址")
                return
            }
            do {
                let data = try await Task.detached(priority: .utility) {
                    let targetURL = URL(fileURLWithPath: canonical)
                    let fileSize = (try? targetURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                    if fileSize > 128 * 1024 * 1024 {
                        throw CocoaError(.fileReadTooLarge)
                    }
                    return try Data(contentsOf: targetURL, options: .mappedIfSafe)
                }.value
                guard !data.isEmpty else {
                    state = .error("空响应")
                    return
                }
                state = .loaded(data)
            } catch {
                state = .error(NetworkErrorText.message(for: error, fallback: "读取本地文件失败"))
            }
            return
        }
        state = .loading
        elapsedSeconds = 0
        startTimer()
        do {
            var req = URLRequest(url: url)
            context.apply(to: &req)
            let (data, response) = try await AppNetworkSessions.shared.current(Self.session, bypassProxy: context.isSelfHosted).data(for: req)
            stopTimer()
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                state = .error("HTTP \(http.statusCode)")
                return
            }
            guard !data.isEmpty else {
                state = .error("空响应")
                return
            }
            state = .loaded(data)
        } catch {
            stopTimer()
            state = .error(NetworkErrorText.message(for: error, fallback: "操作失败，请稍后重试"))
        }
    }

    func reset() {
        stopTimer()
        state = .idle
        elapsedSeconds = 0
    }

    // MARK: - 等待计时

    private func startTimer() {
        stopTimer()
        timerTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self, !Task.isCancelled else { return }
                self.elapsedSeconds += 1
            }
        }
    }

    private func stopTimer() {
        timerTask?.cancel()
        timerTask = nil
    }

    /// 按数据内容解码图片，不依赖 MIME 类型；扩展名参数不参与解码。
    static func image(from data: Data, fileExtension: String?) -> UIImage? {
        if let img = UIImage(data: data) { return img }
        _ = fileExtension
        return nil
    }
}
