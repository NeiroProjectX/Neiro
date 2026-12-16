import Foundation
import Observation

/// 同一来源和版本共享请求；已加载状态本身就是缓存。
@Observable
@MainActor
final class LyricsStore {
    enum State: Equatable {
        case idle
        case loading
        case loaded(SubtitleDocument)
        case failed(String)
    }

    typealias DataLoader = @Sendable (SubtitleSource) async throws -> Data

    private struct Record {
        let sourceIdentity: String
        var state: State
    }

    private struct Request {
        let id: UUID
        let generation: UInt64
        let sourceIdentity: String
        let task: Task<SubtitleDocument, Error>
        var waiters: Set<UUID>
    }

    private var records: [String: Record] = [:]
    @ObservationIgnored private var inFlight: [String: Request] = [:]
    @ObservationIgnored private var generation: UInt64 = 0
    @ObservationIgnored private let dataLoader: DataLoader

    init(dataLoader: @escaping DataLoader = { try await SubtitleDataLoader.load($0) }) {
        self.dataLoader = dataLoader
    }

    static func makeKey(trackId: String?, source: SubtitleSource?) -> String {
        let track = trackId.map { "\($0.utf8.count):\($0)" } ?? "none"
        let identity = source?.cacheIdentity ?? "none"
        return "track:\(track)|subtitle:\(identity.utf8.count):\(identity)"
    }

    static func makeKey(trackId: String?, url: String) -> String {
        makeKey(trackId: trackId, source: .remote(url))
    }

    func state(for key: String) -> State {
        records[key]?.state ?? .idle
    }

    func ensureLoaded(key: String, url: String) async {
        guard !url.isEmpty else { return }
        await ensureLoaded(key: key, source: .remote(url))
    }

    func ensureLoaded(key: String, source: SubtitleSource) async {
        guard !Task.isCancelled else { return }
        let identity = source.cacheIdentity
        if let record = records[key], record.sourceIdentity == identity,
           case .loaded = record.state { return }

        let waiterID = UUID()
        let request: Request
        if var pending = inFlight[key], pending.sourceIdentity == identity {
            pending.waiters.insert(waiterID)
            inFlight[key] = pending
            request = pending
        } else {
            inFlight[key]?.task.cancel()
            records[key] = Record(sourceIdentity: identity, state: .loading)
            let loader = dataLoader
            let task = Task.detached(priority: .userInitiated) {
                let data = try await loader(source)
                try Task.checkCancellation()
                let document = try SubtitleTextDecoder.document(
                    from: data, encoding: source.encoding, fileExtension: Self.fileExtension(for: source))
                try Task.checkCancellation()
                return document
            }
            request = Request(id: UUID(), generation: generation, sourceIdentity: identity,
                              task: task, waiters: [waiterID])
            inFlight[key] = request
        }

        let result = await withTaskCancellationHandler {
            await request.task.result
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancelWaiter(waiterID, requestID: request.id, key: key)
            }
        }
        if Task.isCancelled {
            cancelWaiter(waiterID, requestID: request.id, key: key)
            return
        }
        complete(request, key: key, result: result)
    }

    func clear() {
        generation &+= 1
        for request in inFlight.values { request.task.cancel() }
        inFlight.removeAll()
        records.removeAll()
    }

    private func cancelWaiter(_ waiterID: UUID, requestID: UUID, key: String) {
        guard var request = inFlight[key], request.id == requestID else { return }
        request.waiters.remove(waiterID)
        guard request.waiters.isEmpty else {
            inFlight[key] = request
            return
        }
        request.task.cancel()
        inFlight[key] = nil
        records[key] = nil
    }

    private func complete(_ request: Request, key: String, result: Result<SubtitleDocument, Error>) {
        guard request.generation == generation, inFlight[key]?.id == request.id,
              records[key]?.sourceIdentity == request.sourceIdentity else { return }
        inFlight[key] = nil
        switch result {
        case .success(let document):
            records[key]?.state = .loaded(document)
        case .failure(let error):
            if error is CancellationError || (error as? URLError)?.code == .cancelled {
                records[key] = nil
            } else {
                records[key]?.state = .failed(NetworkErrorText.message(for: error, fallback: "操作失败，请稍后重试"))
            }
        }
    }

    private nonisolated static func fileExtension(for source: SubtitleSource) -> String? {
        switch source {
        case .remote(let url, _): return URL(string: url)?.pathExtension
        case .local(_, let fileURL, _, _): return fileURL.pathExtension
        }
    }
}

enum SubtitleLoadingError: Error, LocalizedError, Sendable {
    case invalidRemoteURL
    case invalidLocalURL
    case changedLocalAsset
    case invalidResponse
    case httpStatus(Int)

    var errorDescription: String? {
        switch self {
        case .invalidRemoteURL: return "字幕网络地址无效。"
        case .invalidLocalURL: return "本地字幕来源不是文件地址。"
        case .changedLocalAsset: return "本地字幕内容与导入记录不一致，请重新导入来源压缩包。"
        case .invalidResponse: return "字幕服务器未返回有效 HTTP 响应。"
        case .httpStatus(let status): return "字幕下载失败（HTTP \(status)）。"
        }
    }
}

enum SubtitleDataLoader {
    private static let sharedSession: URLSession = {
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = 90
        configuration.httpMaximumConnectionsPerHost = 4
        return AppNetworkSessions.shared.make(configuration: configuration)
    }()

    static func load(_ source: SubtitleSource, session: URLSession? = nil) async throws -> Data {
        try Task.checkCancellation()
        switch source {
        case .local(let assetID, let fileURL, _, _):
            guard fileURL.isFileURL else { throw SubtitleLoadingError.invalidLocalURL }
            let data = try Data(contentsOf: fileURL, options: .mappedIfSafe)
            try Task.checkCancellation()
            guard SubtitleContentHash.string(data) == assetID else {
                throw SubtitleLoadingError.changedLocalAsset
            }
            return data
        case .remote(let value, _):
            if let fileURL = URL(string: value), fileURL.isFileURL {
                let sharedWorks = await MainActor.run(body: { LocalAudioLibraryStore.shared.worksDirectoryURL })
                guard let canonicalURL = LocalAudioPathResolver.resolveAllowedWorksFileURL(
                    fileURL,
                    extraRoot: sharedWorks
                ) else {
                    throw SubtitleLoadingError.invalidRemoteURL
                }
                return try Data(contentsOf: canonicalURL, options: .mappedIfSafe)
            }
            guard let url = URL(string: value), let scheme = url.scheme?.lowercased(),
                  ["https", "http"].contains(scheme), url.host != nil else {
                throw SubtitleLoadingError.invalidRemoteURL
            }
            var request = URLRequest(url: url)
            let isSelfHosted: Bool
            let selfHostedOverride = await MainActor.run { SelfHostedServerStore.shared.currentRouteOverride }
            let normalizedPort: (URL) -> Int? = { target in
                if let explicit = target.port { return explicit }
                switch target.scheme?.lowercased() {
                case "https": return 443
                case "http": return 80
                default: return nil
                }
            }
            if let selfHostedOverride,
               selfHostedOverride.baseURL.scheme?.lowercased() == scheme,
               selfHostedOverride.baseURL.host?.lowercased() == url.host?.lowercased(),
               normalizedPort(selfHostedOverride.baseURL) == normalizedPort(url) {
                isSelfHosted = true
                request.setValue("Neiro", forHTTPHeaderField: "User-Agent")
                for (key, headerVal) in selfHostedOverride.additionalHeaders {
                    request.setValue(headerVal, forHTTPHeaderField: key)
                }
            } else {
                isSelfHosted = false
                request.setValue(APIClient.browserUserAgent, forHTTPHeaderField: "User-Agent")
                request.setValue("https://www.asmr.one/", forHTTPHeaderField: "Referer")
            }
            let (data, response) = try await AppNetworkSessions.shared.current(session ?? sharedSession, bypassProxy: isSelfHosted).data(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw SubtitleLoadingError.invalidResponse
            }
            guard (200..<300).contains(http.statusCode) else {
                throw SubtitleLoadingError.httpStatus(http.statusCode)
            }
            try Task.checkCancellation()
            return data
        }
    }
}
