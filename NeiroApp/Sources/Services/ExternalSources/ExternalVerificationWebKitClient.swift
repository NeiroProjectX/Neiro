import Foundation
import SwiftUI
import WebKit

private struct WebKitFetchPayload: Sendable {
    let statusCode: Int
    let tooLarge: Bool
    let urlString: String?
    let headers: [String: String]
    let base64: String
}

/// 复用站内持久化 `WKWebsiteDataStore` 执行同源只读 `fetch`，保持与 CF 验证完全一致的 TLS/HTTP2 指纹与 Cookie。
@MainActor
final class VerifiedOriginWebKitClient: NSObject, WKNavigationDelegate {
    private let originURL: URL
    private let dataStore: WKWebsiteDataStore
    private let samePageCheck: @Sendable (URL, URL) -> Bool
    private var webView: WKWebView?
    private var isOriginLoaded = false
    private var originContinuation: CheckedContinuation<Void, Error>?
    private var originNavigation: WKNavigation?
    private var originReadyTask: Task<Void, Error>?
    private var pendingFetchContinuations: [String: CheckedContinuation<WebKitFetchPayload, Error>] = [:]
    private lazy var fetchMessageProxy = WeakFetchMessageHandler(owner: self)

    /// 站内 WebKit 同源 fetch 超时：检索页面在代理链路下耗时高于普通 JSON 接口。
    private static let originFetchTimeout: TimeInterval = 25

    init(originURL: URL,
         dataStore: WKWebsiteDataStore,
         samePageCheck: @escaping @Sendable (URL, URL) -> Bool) {
        self.originURL = originURL
        self.dataStore = dataStore
        self.samePageCheck = samePageCheck
        super.init()
    }

    func fetchGET(url: URL, accept: String?) async throws -> (Data, URLResponse) {
        try Task.checkCancellation()
        try await ensureOriginReady()
        guard let webView else { throw ExternalSourceError.invalidResponse }

        let timeoutMs = Int(Self.originFetchTimeout * 1_000)
        let requestID = UUID().uuidString
        let argsObject: [String: Any] = [
            "id": requestID,
            "targetUrl": url.absoluteString,
            "acceptHeader": accept ?? "",
            "timeoutMs": timeoutMs,
            "maxBytes": ExternalHTTPValidator.maximumBodyBytes
        ]
        let argsData = try JSONSerialization.data(withJSONObject: argsObject)
        guard let argsJSON = String(data: argsData, encoding: .utf8) else {
            throw ExternalSourceError.invalidResponse
        }
        let script = """
        ((args) => {
          (async () => {
            const targetUrl = args.targetUrl;
            const acceptHeader = args.acceptHeader;
            const timeoutMs = args.timeoutMs;
            const maxBytes = args.maxBytes;
        \(Self.fetchScriptBody)
          })().then((payload) => {
            window.webkit.messageHandlers.neiroFetch.postMessage({ id: args.id, ok: true, payload: payload });
          }).catch((err) => {
            const name = err && err.name ? String(err.name) : "";
            const msg = err && err.message ? String(err.message) : String(err || "fetch_failed");
            window.webkit.messageHandlers.neiroFetch.postMessage({ id: args.id, ok: false, name: name, error: msg });
          });
          return true;
        })(\(argsJSON));
        """

        let timeoutSeconds = Self.originFetchTimeout + 3
        let fetchWatchdog = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(timeoutSeconds))
            guard !Task.isCancelled else { return }
            self?.timeoutPendingFetch(id: requestID)
        }
        defer { fetchWatchdog.cancel() }

        let payload: WebKitFetchPayload
        do {
            payload = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<WebKitFetchPayload, Error>) in
                    if Task.isCancelled {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    self.pendingFetchContinuations[requestID] = continuation
                    webView.evaluateJavaScript(script) { [weak self] _, error in
                        guard let error else { return }
                        Task { @MainActor [weak self] in
                            guard let self,
                                  let pending = self.pendingFetchContinuations.removeValue(forKey: requestID) else { return }
                            pending.resume(throwing: error)
                        }
                    }
                }
            } onCancel: {
                Task { @MainActor [weak self] in
                    guard let self,
                          let pending = self.pendingFetchContinuations.removeValue(forKey: requestID) else { return }
                    pending.resume(throwing: CancellationError())
                }
            }
        } catch {
            if error is CancellationError { throw error }
            // 若后台 WebContent 进程异常终止则重置宿主页面，避免后续沿用失效容器。
            if (error as NSError).domain == WKErrorDomain {
                resetHostWebView()
            }
            throw error
        }

        if payload.tooLarge {
            throw ExternalSourceError.invalidResponse
        }

        let resolvedURLString = payload.urlString ?? url.absoluteString
        guard let resolvedURL = URL(string: resolvedURLString),
              samePageCheck(url, resolvedURL) else {
            throw ExternalSourceError.invalidResponse
        }

        guard let data = Data(base64Encoded: payload.base64),
              data.count <= ExternalHTTPValidator.maximumBodyBytes,
              let response = HTTPURLResponse(
                url: resolvedURL,
                statusCode: payload.statusCode,
                httpVersion: "HTTP/1.1",
                headerFields: payload.headers
              ) else {
            throw ExternalSourceError.invalidResponse
        }
        return (data, response)
    }

    func resetHostWebView() {
        originReadyTask?.cancel()
        originReadyTask = nil
        originNavigation = nil
        if let pending = originContinuation {
            originContinuation = nil
            pending.resume(throwing: CancellationError())
        }
        let pendingFetches = pendingFetchContinuations
        pendingFetchContinuations.removeAll()
        for (_, continuation) in pendingFetches {
            continuation.resume(throwing: CancellationError())
        }
        webView?.configuration.userContentController.removeScriptMessageHandler(forName: "neiroFetch")
        webView?.navigationDelegate = nil
        webView?.stopLoading()
        webView = nil
        isOriginLoaded = false
    }

    fileprivate func handleFetchMessage(_ message: WKScriptMessage) {
        guard let body = message.body as? [String: Any],
              let requestID = body["id"] as? String,
              let continuation = pendingFetchContinuations.removeValue(forKey: requestID) else {
            return
        }
        if (body["ok"] as? Bool) == true,
           let rawPayload = body["payload"] as? [String: Any],
           let statusCode = rawPayload["status"] as? Int {
            var normalizedHeaders: [String: String] = [:]
            if let rawHeaders = rawPayload["headers"] as? [String: Any] {
                for (key, value) in rawHeaders {
                    if let text = value as? String {
                        normalizedHeaders[key] = text
                    }
                }
            }
            continuation.resume(returning: WebKitFetchPayload(
                statusCode: statusCode,
                tooLarge: rawPayload["tooLarge"] as? Bool == true,
                urlString: rawPayload["url"] as? String,
                headers: normalizedHeaders,
                base64: (rawPayload["base64"] as? String) ?? ""
            ))
        } else if (body["ok"] as? Bool) == true {
            continuation.resume(throwing: ExternalSourceError.invalidResponse)
        } else {
            let errorName = body["name"] as? String ?? ""
            let code = errorName == "AbortError" ? NSURLErrorTimedOut : NSURLErrorCannotLoadFromNetwork
            let detail = body["error"] as? String ?? "WebKit fetch failed"
            continuation.resume(throwing: NSError(
                domain: NSURLErrorDomain,
                code: code,
                userInfo: [NSLocalizedDescriptionKey: detail]
            ))
        }
    }

    private func ensureOriginReady() async throws {
        if isOriginLoaded, webView != nil { return }
        if let inFlight = originReadyTask {
            try await inFlight.value
            return
        }
        let task = Task<Void, Error> { @MainActor [weak self] in
            guard let self else { throw CancellationError() }
            let view = self.makeWebView()
            self.webView = view
            let originWatchdog = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(ExternalSourceRequestFactory.requestTimeout))
                guard !Task.isCancelled else { return }
                self?.timeoutOriginReady()
            }
            defer { originWatchdog.cancel() }
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    if Task.isCancelled {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    self.originContinuation = continuation
                    let request = URLRequest(url: self.originURL)
                    self.originNavigation = view.loadSimulatedRequest(
                        request,
                        responseHTML: "<!doctype html><html><head><meta charset=\"utf-8\"></head><body></body></html>"
                    )
                }
            } onCancel: {
                Task { @MainActor [weak self] in
                    self?.cancelPendingOriginLoad()
                }
            }
        }
        originReadyTask = task
        defer { originReadyTask = nil }
        try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private func timeoutOriginReady() {
        guard originContinuation != nil else { return }
        let pending = originContinuation
        originContinuation = nil
        originNavigation = nil
        resetHostWebView()
        pending?.resume(throwing: URLError(.timedOut))
    }

    private func timeoutPendingFetch(id: String) {
        guard let pending = pendingFetchContinuations.removeValue(forKey: id) else { return }
        resetHostWebView()
        pending.resume(throwing: URLError(.timedOut))
    }

    private func cancelPendingOriginLoad() {
        let pending = originContinuation
        originContinuation = nil
        resetHostWebView()
        pending?.resume(throwing: CancellationError())
    }

    private func makeWebView() -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = dataStore
        configuration.userContentController.add(fetchMessageProxy, name: "neiroFetch")
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        configuration.defaultWebpagePreferences.preferredContentMode = .mobile
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.mediaTypesRequiringUserActionForPlayback = .all
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = self
        view.allowsLinkPreview = false
        return view
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard navigation === originNavigation, let pending = originContinuation else { return }
        originContinuation = nil
        originNavigation = nil
        isOriginLoaded = true
        pending.resume()
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        guard navigation === originNavigation, let pending = originContinuation else { return }
        originContinuation = nil
        originNavigation = nil
        isOriginLoaded = false
        pending.resume(throwing: error)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        guard navigation === originNavigation, let pending = originContinuation else { return }
        originContinuation = nil
        originNavigation = nil
        isOriginLoaded = false
        pending.resume(throwing: error)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        resetHostWebView()
    }

    // 显式避免 `callAsyncJavaScript` / `.page` 等 WebKit Swift 覆盖层符号，防止在 iOS 17/18 上强链接 `libswiftWebKit.dylib`。
    private static let fetchScriptBody = """
    const controller = new AbortController();
    const timer = setTimeout(() => controller.abort(), timeoutMs);
    try {
      const headers = {};
      if (acceptHeader && acceptHeader.length > 0) {
        headers["Accept"] = acceptHeader;
      }
      const resp = await fetch(targetUrl, {
        method: "GET",
        headers: headers,
        credentials: "include",
        redirect: "follow",
        signal: controller.signal
      });
      const finalUrl = resp.url || targetUrl;
      const respHeaders = {};
      resp.headers.forEach((value, key) => { respHeaders[key] = value; });
      const buf = await resp.arrayBuffer();
      if (buf.byteLength > maxBytes) {
        return { tooLarge: true, status: resp.status, url: finalUrl, headers: respHeaders };
      }
      const bytes = new Uint8Array(buf);
      const chunk = 0x8000;
      let binary = "";
      for (let i = 0; i < bytes.length; i += chunk) {
        binary += String.fromCharCode.apply(null, bytes.subarray(i, i + chunk));
      }
      return {
        tooLarge: false,
        status: resp.status,
        url: finalUrl,
        headers: respHeaders,
        base64: btoa(binary)
      };
    } finally {
      clearTimeout(timer);
    }
    """
}

@MainActor
private final class WeakFetchMessageHandler: NSObject, WKScriptMessageHandler {
    private weak var owner: VerifiedOriginWebKitClient?

    init(owner: VerifiedOriginWebKitClient) {
        self.owner = owner
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        owner?.handleFetchMessage(message)
    }
}

// MARK: - 验证弹窗通过检测与原生覆盖页

enum ExternalVerificationOverlayPhase: Equatable, Sendable {
    case browsing
    case verifyingTransition
    case verified
}

enum ExternalVerificationChallengeDOMCheck {
    static let script = """
    (() => {
      const title = (document.title || "").trim().toLowerCase();
      if (title.startsWith("just a moment") || title.includes("attention required")) {
        return "challenge";
      }
      if (window._cf_chl_opt) {
        return "challenge";
      }
      if (document.querySelector("#challenge-form, #cf-please-wait, #turnstile-wrapper, iframe[src*='challenges.cloudflare.com']")) {
        return "challenge";
      }
      const text = document.body ? document.body.innerText.trim() : "";
      return text.length > 0 ? "ready" : "empty";
    })()
    """
}

/// 统一监测 CF 验证结束信号并抑制广告页面闪烁，在主框就绪时立即触发原生完成状态。
@MainActor
final class ExternalVerificationNavigationInspector {
    private var mainFrameWasChallengeResponse = false
    private var mainFrameResponseGeneration = 0

    func inspectMainFrameResponse(
        _ response: HTTPURLResponse?,
        hasClearanceCookie: @escaping @MainActor @Sendable () async -> Bool,
        isStillActive: @escaping @MainActor @Sendable () -> Bool,
        onPhaseChange: @escaping @MainActor @Sendable (ExternalVerificationOverlayPhase, _ onlyIfBrowsing: Bool) -> Void
    ) {
        mainFrameResponseGeneration &+= 1
        let generation = mainFrameResponseGeneration
        let isChallenge = response.map { CloudflareBrowserChallenge.isRequired(response: $0) } ?? false
        let status = response?.statusCode ?? 0
        mainFrameWasChallengeResponse = isChallenge || !(200..<300).contains(status)
        guard !mainFrameWasChallengeResponse else {
            onPhaseChange(.browsing, false)
            return
        }
        Task { @MainActor [weak self] in
            guard let self,
                  await hasClearanceCookie(),
                  isStillActive(),
                  generation == self.mainFrameResponseGeneration,
                  !self.mainFrameWasChallengeResponse else { return }
            onPhaseChange(.verifyingTransition, true)
        }
    }

    func inspectFinishedNavigation(
        in webView: WKWebView,
        isSourceURL: @escaping @Sendable (URL) -> Bool,
        isStillActive: @escaping @MainActor @Sendable () -> Bool,
        onPhaseChange: @escaping @MainActor @Sendable (ExternalVerificationOverlayPhase, _ onlyIfBrowsing: Bool) -> Void
    ) {
        guard !mainFrameWasChallengeResponse,
              let currentURL = webView.url,
              isSourceURL(currentURL) else {
            onPhaseChange(.browsing, false)
            return
        }
        let generation = mainFrameResponseGeneration
        Task { @MainActor [weak self, weak webView] in
            guard let self, let webView,
                  isStillActive(),
                  generation == self.mainFrameResponseGeneration else { return }
            let domResult: String? = await withCheckedContinuation { continuation in
                webView.evaluateJavaScript(ExternalVerificationChallengeDOMCheck.script) { result, _ in
                    continuation.resume(returning: result as? String)
                }
            }
            guard isStillActive(), generation == self.mainFrameResponseGeneration else { return }
            if domResult == "ready" {
                webView.stopLoading()
                onPhaseChange(.verified, false)
            } else {
                onPhaseChange(.browsing, false)
            }
        }
    }
}

/// 遮罩三方验证通过后的网页/广告，展示 Neiro 原生验证完成界面并在短暂停留后自动返回。
struct ExternalVerificationStateOverlay: View {
    let phase: ExternalVerificationOverlayPhase
    let onComplete: () -> Void

    var body: some View {
        Group {
            switch phase {
            case .browsing:
                EmptyView()
            case .verifyingTransition:
                VStack(spacing: 14) {
                    ProgressView()
                        .controlSize(.large)
                        .tint(NeiroTheme.accentText)
                    Text("正在确认验证结果…")
                        .font(.subheadline)
                        .foregroundStyle(NeiroTheme.textSecondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(NeiroTheme.surface)
            case .verified:
                VStack(spacing: 14) {
                    Image(systemName: "checkmark.shield")
                        .font(.system(size: 42, weight: .regular))
                        .foregroundStyle(NeiroTheme.successText)
                    Text("已完成安全验证")
                        .font(.headline)
                        .foregroundStyle(NeiroTheme.textPrimary)
                    Text("即将自动返回并继续加载内容")
                        .font(.subheadline)
                        .foregroundStyle(NeiroTheme.textSecondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: 260)
                    Button("完成并加载", action: onComplete)
                        .buttonStyle(CompactPrimaryActionStyle())
                        .padding(.top, 4)
                }
                .padding(.horizontal, 24)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(NeiroTheme.surface)
            }
        }
    }
}

/// 统一验证弹窗骨架：无底板纯文字顶栏 + 四周留白圆角卡片式网页容器，消除系统导航分割线与圆形玻璃按钮底板。
@MainActor
struct ExternalVerificationSheetContainer<WebContent: View>: View {
    let title: LocalizedStringKey
    let message: String?
    let statusAccessibilityIdentifier: String
    let isLoading: Bool
    let overlayPhase: ExternalVerificationOverlayPhase
    let onReload: () -> Void
    let onComplete: () -> Void
    @ViewBuilder let webContent: () -> WebContent
    @ScaledMetric(relativeTo: .headline) private var titleSize: CGFloat = 20

    var body: some View {
        VStack(spacing: 0) {
            CenteredHeaderRow(sideWidth: 72, height: 44) {
                Button("重试", action: onReload)
                    .buttonStyle(NeiroTextActionStyle())
                    .accessibilityHint("重新加载验证网页")
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.leading, 4)
            } title: {
                Text(title)
                    .font(.system(size: min(titleSize, 30), weight: .semibold))
                    .foregroundStyle(NeiroTheme.textPrimary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                    .accessibilityAddTraits(.isHeader)
            } trailing: {
                Button("完成", action: onComplete)
                    .buttonStyle(NeiroTextActionStyle())
                    .accessibilityHint("完成网页验证后，重新请求原页面")
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .padding(.trailing, 4)
            }
            .padding(.horizontal, 16)
            .padding(.top, 10)
            .padding(.bottom, 8)

            if let message {
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(NeiroTheme.textSecondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 6)
                    .accessibilityIdentifier(statusAccessibilityIdentifier)
            }

            ZStack(alignment: .top) {
                webContent()
                if isLoading && overlayPhase == .browsing {
                    ProgressView()
                        .progressViewStyle(.linear)
                        .tint(NeiroTheme.accentText)
                }
                ExternalVerificationStateOverlay(phase: overlayPhase, onComplete: onComplete)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(NeiroTheme.surface)
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(NeiroTheme.hairline, lineWidth: 1)
            }
            .padding(.horizontal, 16)
            .padding(.top, 4)
            .padding(.bottom, 16)
        }
        .background(NeiroTheme.background)
        .toolbar(.hidden, for: .navigationBar)
        .neiroSheetSurface()
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
    }
}
