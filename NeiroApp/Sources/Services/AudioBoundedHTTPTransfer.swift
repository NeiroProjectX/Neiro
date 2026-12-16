import Foundation

/// 一次 Range 请求的有界接收器。任务级 delegate 保留注入 session 的连接池、
/// URLProtocol 与配置，且不依赖 data(for:) 的全量缓冲。
// SAFETY: 可变任务、终态和缓冲均受同一锁保护；取出 continuation 后在锁外完成，避免重入。
final class AudioBoundedHTTPTransfer: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        AppProxyAuthentication.respond(session: session, to: challenge, completion: completionHandler)
    }

    private let maximumBytes: Int64
    private let allowsBounded200: Bool
    private let lock = NSLock()
    private var task: URLSessionDataTask?
    private var continuation: CheckedContinuation<AudioHTTPResponse, Error>?
    private var terminalResult: Result<AudioHTTPResponse, Error>?
    private var response: HTTPURLResponse?
    private var body = Data()
    private var byteLimit: Int64 = 0

    init(maximumBytes: Int64, allowsBounded200: Bool = false) {
        self.maximumBytes = maximumBytes
        self.allowsBounded200 = allowsBounded200
    }

    /// 每个实例只启动一次；若取消早于启动，直接交付已保存的终态。
    func start(session: URLSession, request: URLRequest,
               continuation: CheckedContinuation<AudioHTTPResponse, Error>) {
        let bypassProxy = request.value(forHTTPHeaderField: "User-Agent") == "Neiro"
            && request.value(forHTTPHeaderField: "Referer") == nil
        let task: URLSessionDataTask
        do { task = try AppNetworkSessions.shared.current(session, bypassProxy: bypassProxy).dataTask(with: request) }
        catch { continuation.resume(throwing: error); return }
        task.delegate = self
        lock.lock()
        if let terminalResult {
            lock.unlock()
            task.cancel()
            continuation.resume(with: terminalResult)
            return
        }
        self.task = task
        self.continuation = continuation
        lock.unlock()
        task.resume()
    }

    func cancel() {
        finish(.failure(CancellationError()))
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse,
              let responseURL = http.url ?? dataTask.originalRequest?.url else {
            finish(.failure(AudioCacheResourceLoaderError.malformedResponse))
            completionHandler(.cancel)
            return
        }

        guard !AudioResourceHTTPPolicy.isHLS(contentType: http.mimeType, url: responseURL) else {
            finish(.success(snapshot(http, data: Data())))
            completionHandler(.cancel)
            return
        }

        let resolvedLimit: Int64
        if http.statusCode == 206,
           let rangeHeader = http.value(forHTTPHeaderField: "Content-Range"),
           let parsed = AudioResourceHTTPPolicy.parseContentRange(rangeHeader) {
            guard parsed.range.length <= maximumBytes,
                  audioContentLength(from: http).map({ $0 <= maximumBytes }) ?? true else {
                finish(.failure(AudioCacheResourceLoaderError.nativeFallback))
                completionHandler(.cancel)
                return
            }
            resolvedLimit = parsed.range.length
        } else if allowsBounded200, http.statusCode == 200 {
            let expectedLength = audioContentLength(from: http)
            if let expectedLength, (expectedLength <= 0 || expectedLength > maximumBytes) {
                finish(.success(snapshot(http, data: Data())))
                completionHandler(.cancel)
                return
            }
            resolvedLimit = expectedLength ?? maximumBytes
        } else {
            finish(.success(snapshot(http, data: Data())))
            completionHandler(.cancel)
            return
        }

        lock.lock()
        let active = terminalResult == nil
        if active {
            self.response = http
            byteLimit = resolvedLimit
        }
        lock.unlock()
        completionHandler(active ? .allow : .cancel)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        guard terminalResult == nil else {
            lock.unlock()
            return
        }
        // 先检查再 append：无 Content-Length、虚假长度及超大单个回调都不能突破预算。
        guard Int64(data.count) <= byteLimit - Int64(body.count) else {
            lock.unlock()
            finish(.failure(AudioCacheResourceLoaderError.dataLengthMismatch))
            return
        }
        body.append(data)
        lock.unlock()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let result: Result<AudioHTTPResponse, Error>
        if let error {
            result = .failure(error)
        } else if let response {
            result = .success(snapshot(response, data: body))
        } else {
            result = .failure(AudioCacheResourceLoaderError.malformedResponse)
        }
        lock.unlock()
        finish(result, cancelTask: false)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(AudioCacheRedirectPolicy.resolve(
            originalRequest: task.originalRequest ?? task.currentRequest ?? request,
            response: response, newRequest: request))
    }

    private func snapshot(_ response: HTTPURLResponse, data: Data) -> AudioHTTPResponse {
        AudioHTTPResponse(statusCode: response.statusCode, data: data,
                          contentType: response.value(forHTTPHeaderField: "Content-Type"),
                          contentLength: audioContentLength(from: response),
                          contentRange: response.value(forHTTPHeaderField: "Content-Range"))
    }

    private func finish(_ result: Result<AudioHTTPResponse, Error>, cancelTask: Bool = true) {
        lock.lock()
        guard terminalResult == nil else {
            lock.unlock()
            return
        }
        terminalResult = result
        let continuation = self.continuation
        let task = self.task
        self.continuation = nil
        self.task = nil
        body = Data()
        lock.unlock()
        if cancelTask { task?.cancel() }
        continuation?.resume(with: result)
    }
}
