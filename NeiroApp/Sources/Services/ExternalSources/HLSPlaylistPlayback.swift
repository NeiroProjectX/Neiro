import Foundation
import Network

/// AVPlayer 继续直连 HTTPS 媒体；只有需要修正 URI 的 VOD 清单通过本机 HTTP 提供。
/// 由播放会话持有，切换 AVKit 全屏时不销毁，真正结束预览时 stop。
final class HLSPlaylistPlayback {
    let url: URL
    private let server: HLSPlaylistServer?

    private init(url: URL, server: HLSPlaylistServer? = nil) {
        self.url = url
        self.server = server
    }

    static func prepare(url: URL, context: SourceRequestContext,
                        session: URLSession? = nil) async throws -> HLSPlaylistPlayback {
        let sourceSession = session ?? ExternalSourceRequestFactory.makeSession()
        defer { if session == nil { AppNetworkSessions.shared.invalidate(sourceSession) } }
        var request = try ExternalSourceRequestFactory.makeGET(url, accept: "application/vnd.apple.mpegurl, application/x-mpegurl")
        context.apply(to: &request)
        let (bytes, response) = try await AppNetworkSessions.shared.current(sourceSession).bytes(for: request)
        try ExternalHTTPValidator.validate(response)
        guard response.expectedContentLength <= Int64(ExternalHTTPValidator.maximumBodyBytes),
              let finalURL = response.url, finalURL.scheme?.lowercased() == "https" else {
            throw ExternalSourceError.invalidResponse
        }
        var data = Data()
        for try await byte in bytes {
            guard data.count < ExternalHTTPValidator.maximumBodyBytes else {
                throw ExternalSourceError.invalidResponse
            }
            data.append(byte)
        }
        try Task.checkCancellation()
        guard let normalized = try HLSPlaylistNormalizer.normalizedVODPlaylist(data, baseURL: finalURL) else {
            return HLSPlaylistPlayback(url: url)
        }
        return try await serving(playlist: normalized)
    }

    /// 仅接收已解析、有界的清单；没有按请求 URL 读取文件或代理远端地址的能力。
    static func serving(playlist: Data) async throws -> HLSPlaylistPlayback {
        let server = try HLSPlaylistServer(playlist: playlist)
        do {
            let url = try await server.start()
            try Task.checkCancellation()
            return HLSPlaylistPlayback(url: url, server: server)
        } catch {
            server.stop()
            throw error
        }
    }

    func stop() { server?.stop() }
    deinit { server?.stop() }
}

/// 一次播放一个只读资源；所有连接状态都只在 queue 上访问。
private final class HLSPlaylistServer: @unchecked Sendable {
    private let queue = DispatchQueue(label: "app.neiro.hls-playlist")
    private let listener: NWListener
    private let playlist: Data
    private let requestPath = "/\(UUID().uuidString)/playlist.m3u8"
    private var ready: CheckedContinuation<URL, Error>?
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    private var stopped = false

    init(playlist: Data) throws {
        guard !playlist.isEmpty, playlist.count <= HLSPlaylistNormalizer.maximumNormalizedBytes else {
            throw ExternalSourceError.invalidResponse
        }
        self.playlist = playlist
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
    }

    func start() async throws -> URL {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async { [self] in
                    guard !stopped else {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    ready = continuation
                    listener.stateUpdateHandler = { [weak self] state in self?.didChange(state) }
                    listener.newConnectionHandler = { [weak self] connection in
                        guard let self else { connection.cancel(); return }
                        self.accept(connection)
                    }
                    listener.start(queue: queue)
                    queue.asyncAfter(deadline: .now() + 10) { [weak self] in
                        guard let self, self.ready != nil else { return }
                        self.shutdown(error: URLError(.timedOut))
                    }
                }
            }
        } onCancel: {
            stop()
        }
    }

    func stop() { queue.async { [self] in shutdown(error: CancellationError()) } }

    private func didChange(_ state: NWListener.State) {
        switch state {
        case .ready:
            guard let port = listener.port,
                  let url = URL(string: "http://127.0.0.1:\(port.rawValue)\(requestPath)") else {
                shutdown(error: ExternalSourceError.invalidResponse)
                return
            }
            ready?.resume(returning: url)
            ready = nil
        case .failed(let error):
            shutdown(error: error)
        case .cancelled:
            shutdown(error: CancellationError())
        default:
            break
        }
    }

    private func shutdown(error: Error) {
        guard !stopped else { return }
        stopped = true
        ready?.resume(throwing: error)
        ready = nil
        listener.cancel()
        for connection in connections.values { connection.cancel() }
        connections.removeAll()
    }

    private func accept(_ connection: NWConnection) {
        guard !stopped, connections.count < 8 else { connection.cancel(); return }
        connections[ObjectIdentifier(connection)] = connection
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self, let connection else { return }
            if case .failed = state { self.close(connection) }
            if case .cancelled = state { self.connections.removeValue(forKey: ObjectIdentifier(connection)) }
        }
        connection.start(queue: queue)
        receive(connection, header: Data())
        queue.asyncAfter(deadline: .now() + 10) { [weak self, weak connection] in
            guard let self, let connection else { return }
            self.close(connection)
        }
    }

    private func receive(_ connection: NWConnection, header: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self, weak connection] data, _, complete, error in
            guard let self, let connection else { return }
            var accumulated = header
            if let data { accumulated.append(data) }
            guard accumulated.count <= 16_384 else {
                self.send(status: 431, reason: "Request Header Fields Too Large", to: connection)
                return
            }
            if let end = accumulated.range(of: Data("\r\n\r\n".utf8)) {
                self.respond(to: connection, header: accumulated.subdata(in: 0..<end.lowerBound))
            } else if complete || error != nil {
                self.close(connection)
            } else {
                self.receive(connection, header: accumulated)
            }
        }
    }

    private func respond(to connection: NWConnection, header: Data) {
        guard let text = String(data: header, encoding: .ascii) else {
            send(status: 400, reason: "Bad Request", to: connection)
            return
        }
        let lines = text.components(separatedBy: "\r\n")
        let request = lines[0].split(separator: " ", omittingEmptySubsequences: false)
        guard request.count == 3, ["HTTP/1.0", "HTTP/1.1"].contains(String(request[2])) else {
            send(status: 400, reason: "Bad Request", to: connection)
            return
        }
        guard request[1] == requestPath else {
            send(status: 404, reason: "Not Found", to: connection)
            return
        }
        guard request[0] == "GET" || request[0] == "HEAD" else {
            send(status: 405, reason: "Method Not Allowed", fields: ["Allow: GET, HEAD"], to: connection)
            return
        }
        let rangeFields = lines.dropFirst().filter { $0.lowercased().hasPrefix("range:") }
        guard rangeFields.count <= 1 else {
            send(status: 400, reason: "Bad Request", to: connection)
            return
        }
        let isHead = request[0] == "HEAD"
        if let field = rangeFields.first {
            guard let range = byteRange(String(field.dropFirst(6)).trimmingCharacters(in: .whitespaces)) else {
                send(status: 416, reason: "Range Not Satisfiable",
                     fields: ["Content-Range: bytes */\(playlist.count)"], to: connection)
                return
            }
            send(status: 206, reason: "Partial Content", body: playlist.subdata(in: range), isHead: isHead,
                 fields: ["Content-Range: bytes \(range.lowerBound)-\(range.upperBound - 1)/\(playlist.count)"], to: connection)
        } else {
            send(status: 200, reason: "OK", body: playlist, isHead: isHead, to: connection)
        }
    }

    private func byteRange(_ value: String) -> Range<Int>? {
        guard value.hasPrefix("bytes=") else { return nil }
        let bounds = value.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
        guard bounds.count == 2,
              bounds.allSatisfy({ $0.utf8.allSatisfy { (0x30...0x39).contains($0) } }) else { return nil }
        if bounds[0].isEmpty {
            guard let length = Int(bounds[1]), length > 0 else { return nil }
            return max(0, playlist.count - length)..<playlist.count
        }
        guard let start = Int(bounds[0]), start < playlist.count else { return nil }
        let end: Int
        if bounds[1].isEmpty { end = playlist.count - 1 }
        else if let requestedEnd = Int(bounds[1]), requestedEnd >= start { end = min(requestedEnd, playlist.count - 1) }
        else { return nil }
        return start..<(end + 1)
    }

    private func send(status: Int, reason: String, body: Data = Data(), isHead: Bool = false,
                      fields: [String] = [], to connection: NWConnection) {
        let headers = ["HTTP/1.1 \(status) \(reason)", "Content-Type: application/vnd.apple.mpegurl",
                       "Content-Length: \(body.count)", "Accept-Ranges: bytes", "Cache-Control: no-store",
                       "Connection: close"] + fields
        var response = Data((headers.joined(separator: "\r\n") + "\r\n\r\n").utf8)
        if !isHead { response.append(body) }
        connection.send(content: response, contentContext: .finalMessage, isComplete: true,
                        completion: .contentProcessed { [weak self, weak connection] _ in
            guard let self, let connection else { return }
            self.close(connection)
        })
    }

    private func close(_ connection: NWConnection) {
        connections.removeValue(forKey: ObjectIdentifier(connection))
        connection.cancel()
    }
}
