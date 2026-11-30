import CryptoKit
import Foundation
import OSLog

/// Prepares an opt-in HLS audio cache for the existing AVPlayer and audio effects graph.
/// It never changes a source's media identity or creates another playback engine.
enum HLSAudioPreparation {
    struct Progress: Equatable, Sendable {
        let completedSegments: Int
        let totalSegments: Int
        let downloadedBytes: Int64
        var fraction: Double {
            totalSegments > 0 ? Double(completedSegments) / Double(totalSegments) : 0
        }
    }

    struct Limits: Sendable {
        var manifestBytes = 2 * 1024 * 1024
        var segmentBytes = 16 * 1024 * 1024
        var totalBytes: Int64 = 1024 * 1024 * 1024
        var duration: TimeInterval = 12 * 60 * 60
        var segments = 10_000
    }

    /// Keep this lease alive until AVPlayer has released its local asset.
    final class PreparedAudio: @unchecked Sendable {
        let url: URL
        let sourceIdentity: String
        let duration: TimeInterval
        private let directoryURL: URL

        init(url: URL, sourceIdentity: String, duration: TimeInterval, directoryURL: URL) {
            precondition(url.deletingLastPathComponent().standardizedFileURL == directoryURL.standardizedFileURL)
            self.url = url
            self.sourceIdentity = sourceIdentity
            self.duration = duration
            self.directoryURL = directoryURL
        }

        deinit { HLSAudioPreparation.removeTemporaryDirectory(directoryURL) }
    }

    enum Failure: LocalizedError, Equatable {
        case invalidSource
        case invalidPlaylist
        case unsupportedPlaylist
        case resourceLimit
        case discontinuousAudio

        var errorDescription: String? {
            switch self {
            case .invalidSource: return "音效缓存失败：来源地址无效"
            case .invalidPlaylist: return "音效缓存失败：播放清单不完整"
            case .unsupportedPlaylist: return "此音源暂不支持缓存音效，仅支持未加密的 AAC/TS 点播音频"
            case .resourceLimit: return "音效缓存超过单曲大小或时长限制"
            case .discontinuousAudio: return "音效缓存失败：分片音频格式或时间轴不连续"
            }
        }
    }

    struct Segment: Sendable {
        let url: URL
        let duration: TimeInterval
    }

    private static let logger = Logger(subsystem: "Neiro", category: "HLSAudioPreparation")

    static func prepare(url: URL, context: SourceRequestContext, sourceIdentity: String,
                        onProgress: @escaping @Sendable (Progress) -> Void = { _ in },
                        session suppliedSession: URLSession? = nil, cacheRoot: URL? = nil,
                        limits: Limits = Limits()) async throws -> PreparedAudio {
        try Task.checkCancellation()
        try validateHTTPS(url)
        guard !sourceIdentity.isEmpty, sourceIdentity.utf8.count <= 16_384 else { throw Failure.invalidSource }
        let session = suppliedSession ?? ExternalSourceRequestFactory.makeSession()
        defer { if suppliedSession == nil { AppNetworkSessions.shared.invalidate(session) } }
        let (manifest, finalURL) = try await fetch(url, context: context, session: session,
                                                  maximumBytes: limits.manifestBytes)
        let segments = try parsePlaylist(manifest, baseURL: finalURL, limits: limits)
        onProgress(Progress(completedSegments: 0, totalSegments: segments.count, downloadedBytes: 0))

        let manager = FileManager.default
        // 租约负责当前文件；临时目录清理器仅回收上次会话的过期残留，保护本次启动后的文件。
        let root = cacheRoot ?? manager.temporaryDirectory
            .appendingPathComponent("NeiroHLSAudioEffects", isDirectory: true)
        let namespace = SHA256.hash(data: Data(sourceIdentity.utf8)).map { String(format: "%02x", $0) }.joined()
        let directory = root.appendingPathComponent(namespace, isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        var retained = false
        var file: FileHandle?
        defer {
            if let file {
                do { try file.close() }
                catch { logger.error("关闭音效临时文件失败：\(error.localizedDescription, privacy: .public)") }
            }
            if !retained { removeTemporaryDirectory(directory) }
        }
        let partial = directory.appendingPathComponent("audio.partial")
        let destination = directory.appendingPathComponent("audio.aac")
        try Data().write(to: partial, options: .withoutOverwriting)
        let writer = try FileHandle(forWritingTo: partial)
        file = writer
        var downloaded: Int64 = 0
        var duration: TimeInterval = 0
        var previous: MPEGTransportAudioExtractor.Output?
        for (index, segment) in segments.enumerated() {
            try Task.checkCancellation()
            let budget = min(Int64(limits.segmentBytes), limits.totalBytes - downloaded)
            guard budget > 0 else { throw Failure.resourceLimit }
            let (data, _) = try await fetch(segment.url, context: context, session: session,
                                            maximumBytes: Int(budget))
            downloaded += Int64(data.count)
            let output = try MPEGTransportAudioExtractor.extract(data)
            try validateTimeline(output, previous: previous, declaredDuration: segment.duration)
            try Task.checkCancellation()
            try writer.write(contentsOf: output.audio)
            duration += output.duration
            guard duration <= limits.duration else { throw Failure.resourceLimit }
            previous = output
            if index + 1 < segments.count {
                onProgress(Progress(completedSegments: index + 1, totalSegments: segments.count,
                                    downloadedBytes: downloaded))
            }
        }
        try writer.close()
        file = nil
        try Task.checkCancellation()
        try manager.moveItem(at: partial, to: destination)
        try Task.checkCancellation()
        let prepared = PreparedAudio(url: destination, sourceIdentity: sourceIdentity,
                                     duration: duration, directoryURL: directory)
        retained = true
        onProgress(Progress(completedSegments: segments.count, totalSegments: segments.count,
                            downloadedBytes: downloaded))
        return prepared
    }

    static func parsePlaylist(_ data: Data, baseURL: URL, limits: Limits = Limits()) throws -> [Segment] {
        try validateHTTPS(baseURL)
        guard data.count <= limits.manifestBytes else { throw Failure.resourceLimit }
        guard let text = String(data: data, encoding: .utf8) else { throw Failure.invalidPlaylist }
        let lines = text.components(separatedBy: .newlines)
        guard lines.first == "#EXTM3U" else { throw Failure.invalidPlaylist }
        var pendingDuration: TimeInterval?
        var segments: [Segment] = []
        var duration: TimeInterval = 0
        var ended = false
        let allowedTags = ["#EXT-X-VERSION:", "#EXT-X-TARGETDURATION:", "#EXT-X-MEDIA-SEQUENCE:",
                           "#EXT-X-INDEPENDENT-SEGMENTS", "#EXT-X-PROGRAM-DATE-TIME:"]
        for line in lines.dropFirst() where !line.isEmpty {
            if line == "#EXT-X-ENDLIST" {
                guard pendingDuration == nil, !ended else { throw Failure.invalidPlaylist }
                ended = true
            } else if line.hasPrefix("#EXTINF:") {
                guard !ended, pendingDuration == nil,
                      let raw = line.dropFirst(8).split(separator: ",", omittingEmptySubsequences: false).first,
                      let value = Double(raw),
                      value.isFinite, value > 0 else { throw Failure.invalidPlaylist }
                pendingDuration = value
            } else if line.hasPrefix("#EXT-X-PLAYLIST-TYPE:") {
                guard line == "#EXT-X-PLAYLIST-TYPE:VOD" else { throw Failure.unsupportedPlaylist }
            } else if line.hasPrefix("#EXT-X-") {
                guard allowedTags.contains(where: { line.hasPrefix($0) }) else { throw Failure.unsupportedPlaylist }
            } else if !line.hasPrefix("#") {
                guard !ended, let value = pendingDuration else { throw Failure.invalidPlaylist }
                let encoded = HLSPlaylistNormalizer.percentEncodedURI(line)
                guard let address = URL(string: encoded, relativeTo: baseURL)?.absoluteURL else {
                    throw Failure.invalidSource
                }
                try validateHTTPS(address)
                duration += value
                guard duration <= limits.duration, segments.count < limits.segments else { throw Failure.resourceLimit }
                segments.append(Segment(url: address, duration: value))
                pendingDuration = nil
            }
        }
        guard ended, pendingDuration == nil, !segments.isEmpty else { throw Failure.unsupportedPlaylist }
        return segments
    }

    private static func fetch(_ url: URL, context: SourceRequestContext, session: URLSession,
                              maximumBytes: Int) async throws -> (Data, URL) {
        guard maximumBytes > 0 else { throw Failure.resourceLimit }
        try validateHTTPS(url)
        var request = try ExternalSourceRequestFactory.makeGET(url)
        context.apply(to: &request)
        let redirects = HTTPSRedirectGuard()
        let (bytes, response) = try await AppNetworkSessions.shared.current(session).bytes(for: request, delegate: redirects)
        try ExternalHTTPValidator.validate(response)
        guard ExternalHTTPValidator.statusCode(response) == 200, let finalURL = response.url else {
            throw ExternalSourceError.invalidResponse
        }
        try validateHTTPS(finalURL)
        guard response.expectedContentLength <= Int64(maximumBytes) else { throw Failure.resourceLimit }
        var data = Data()
        data.reserveCapacity(min(maximumBytes, max(0, Int(response.expectedContentLength))))
        for try await byte in bytes {
            guard data.count < maximumBytes else { throw Failure.resourceLimit }
            data.append(byte)
        }
        try Task.checkCancellation()
        return (data, finalURL)
    }

    private static func validateTimeline(_ output: MPEGTransportAudioExtractor.Output,
                                         previous: MPEGTransportAudioExtractor.Output?,
                                         declaredDuration: TimeInterval) throws {
        let tolerance = max(0.05, 2048 / Double(output.format.sampleRate))
        guard abs(output.duration - declaredDuration) <= tolerance else { throw Failure.discontinuousAudio }
        guard let previous else { return }
        guard previous.format == output.format else { throw Failure.discontinuousAudio }
        let wrap: Int64 = 1 << 33
        let expected = previous.firstPresentationTimestamp + Int64((previous.duration * 90_000).rounded())
        let difference = (output.firstPresentationTimestamp - expected + wrap + wrap / 2) % wrap - wrap / 2
        // 分片按整帧切分：ADTS 单帧 1024 采样，边界 PTS 与 EXTINF 之间允许两帧以内的量化抖动。
        let sampleRate = max(1, output.format.sampleRate)
        let frameTicks = 90_000.0 * 1024.0 / Double(sampleRate)
        let driftTolerance = max(180, Int64((frameTicks * 2).rounded()))
        guard abs(difference) <= driftTolerance else { throw Failure.discontinuousAudio }
    }

    private static func validateHTTPS(_ url: URL) throws {
        guard url.scheme?.lowercased() == "https", url.host?.isEmpty == false,
              url.user == nil, url.password == nil, url.fragment == nil else { throw Failure.invalidSource }
    }

    private static func removeTemporaryDirectory(_ url: URL) {
        do { try FileManager.default.removeItem(at: url) }
        catch { logger.error("清理音效临时缓存失败：\(error.localizedDescription, privacy: .public)") }
    }

    private final class HTTPSRedirectGuard: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
            AppProxyAuthentication.respond(session: session, to: challenge, completion: completionHandler)
        }


        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            guard let target = request.url, target.scheme?.lowercased() == "https",
                  target.host?.lowercased() == response.url?.host?.lowercased(),
                  target.port == response.url?.port, target.user == nil, target.password == nil,
                  target.fragment == nil else { completionHandler(nil); return }
            completionHandler(request)
        }
    }
}
