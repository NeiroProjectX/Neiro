import SwiftUI
import WebKit

/// HentaiASMR 的站内验证页；验证状态只回传给本次应用运行的来源会话。
@MainActor
struct HentaiAsmrVerificationView: View {
    let url: URL
    let onRetry: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var message: String?
    @State private var isLoading = true
    @State private var reloadID = UUID()
    @State private var overlayPhase: ExternalVerificationOverlayPhase = .browsing
    @State private var hasCompleted = false

    var body: some View {
        ExternalVerificationSheetContainer(
            title: "验证 HentaiASMR",
            message: message,
            statusAccessibilityIdentifier: "hentaiasmr-verification-status",
            isLoading: isLoading,
            overlayPhase: overlayPhase,
            onReload: {
                message = nil
                overlayPhase = .browsing
                isLoading = true
                reloadID = UUID()
            },
            onComplete: completeVerification
        ) {
            HentaiAsmrVerificationWebView(
                url: url,
                message: $message,
                isLoading: $isLoading,
                overlayPhase: $overlayPhase
            )
            .id(reloadID)
        }
        .task(id: overlayPhase) {
            guard overlayPhase == .verified else { return }
            try? await Task.sleep(nanoseconds: 900_000_000)
            guard !Task.isCancelled else { return }
            completeVerification()
        }
    }

    private func completeVerification() {
        guard !hasCompleted else { return }
        hasCompleted = true
        onRetry()
        dismiss()
    }
}

enum HentaiAsmrVerificationNavigationPolicy {
    static func allows(_ url: URL, isMainFrame: Bool, opensWindow: Bool = false) -> Bool {
        guard !opensWindow else { return false }
        if !isMainFrame, ["about:blank", "about:srcdoc"].contains(url.absoluteString.lowercased()) {
            return true
        }
        if HentaiAsmrVerificationSession.isSourceURL(url) {
            let components = url.path.lowercased().split(separator: "/").map(String.init)
            let accountPaths: Set<String> = ["wp-login.php", "wp-signup.php", "wp-admin", "login", "register"]
            return accountPaths.isDisjoint(with: components)
        }
        return !isMainFrame && url.scheme?.lowercased() == "https"
            && url.host?.lowercased() == "challenges.cloudflare.com"
            && url.user == nil && url.password == nil && (url.port == nil || url.port == 443)
    }
}

@MainActor
private struct HentaiAsmrVerificationWebView: UIViewRepresentable {
    let url: URL
    @Binding var message: String?
    @Binding var isLoading: Bool
    @Binding var overlayPhase: ExternalVerificationOverlayPhase

    func makeCoordinator() -> Coordinator {
        Coordinator(message: $message, isLoading: $isLoading, overlayPhase: $overlayPhase)
    }

    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = HentaiAsmrVerificationSession.shared.dataStore
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        configuration.defaultWebpagePreferences.preferredContentMode = .mobile
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.mediaTypesRequiringUserActionForPlayback = .all
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.scrollView.backgroundColor = .clear
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator
        webView.allowsLinkPreview = false
        context.coordinator.load(url, in: webView)
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    static func dismantleUIView(_ uiView: WKWebView, coordinator: Coordinator) {
        coordinator.isActive = false
        uiView.navigationDelegate = nil
        uiView.uiDelegate = nil
        uiView.stopLoading()
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        private var message: Binding<String?>
        private var isLoading: Binding<Bool>
        private var overlayPhase: Binding<ExternalVerificationOverlayPhase>
        private let inspector = ExternalVerificationNavigationInspector()
        var isActive = true

        init(message: Binding<String?>,
             isLoading: Binding<Bool>,
             overlayPhase: Binding<ExternalVerificationOverlayPhase>) {
            self.message = message
            self.isLoading = isLoading
            self.overlayPhase = overlayPhase
        }

        func load(_ url: URL, in webView: WKWebView) {
            guard HentaiAsmrVerificationNavigationPolicy.allows(url, isMainFrame: true) else {
                report("不支持此验证地址。")
                return
            }
            webView.evaluateJavaScript("navigator.userAgent") { [weak self, weak webView] value, error in
                guard let self, let webView, self.isActive else { return }
                if let error {
                    self.report(String(format: NeiroLocalization.string("无法初始化验证浏览器：%@"),
                                       NetworkErrorText.message(for: error, fallback: "网页加载失败，请重试")))
                    return
                }
                guard let userAgent = value as? String else {
                    self.report("无法读取验证浏览器信息，请重新加载。")
                    return
                }
                do {
                    try HentaiAsmrVerificationSession.shared.setBrowserUserAgent(userAgent)
                    webView.load(URLRequest(url: url))
                } catch {
                    self.report(String(format: NeiroLocalization.string("无法初始化验证浏览器：%@"),
                                       NetworkErrorText.message(for: error, fallback: "网页加载失败，请重试")))
                }
            }
        }

        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            guard let url = navigationAction.request.url,
                  HentaiAsmrVerificationNavigationPolicy.allows(
                    url, isMainFrame: navigationAction.targetFrame?.isMainFrame ?? true,
                    opensWindow: navigationAction.targetFrame == nil),
                  !navigationAction.shouldPerformDownload else {
                decisionHandler(.cancel)
                if navigationAction.targetFrame?.isMainFrame != false {
                    report("验证页仅支持本站验证，不打开登录页、外部窗口或下载。")
                }
                return
            }
            decisionHandler(.allow)
        }

        func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse,
                     decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
            guard let url = navigationResponse.response.url,
                  HentaiAsmrVerificationNavigationPolicy.allows(
                    url, isMainFrame: navigationResponse.isForMainFrame),
                  navigationResponse.canShowMIMEType else {
                decisionHandler(.cancel)
                if navigationResponse.isForMainFrame { report("验证页面跳转到了不支持的地址或内容。") }
                return
            }
            if navigationResponse.isForMainFrame {
                inspector.inspectMainFrameResponse(
                    navigationResponse.response as? HTTPURLResponse,
                    hasClearanceCookie: {
                        await HentaiAsmrVerificationSession.shared.hasValidClearanceCookie(for: url)
                    },
                    isStillActive: { [weak self] in self?.isActive == true },
                    onPhaseChange: { [weak self] phase, onlyIfBrowsing in
                        self?.setOverlayPhase(phase, onlyIfBrowsing: onlyIfBrowsing)
                    }
                )
            }
            decisionHandler(.allow)
        }

        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                     for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
            report("请在当前页面完成验证；验证页不打开额外窗口。")
            return nil
        }

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            isLoading.wrappedValue = true
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            isLoading.wrappedValue = false
            inspector.inspectFinishedNavigation(
                in: webView,
                isSourceURL: { HentaiAsmrVerificationSession.isSourceURL($0) },
                isStillActive: { [weak self] in self?.isActive == true },
                onPhaseChange: { [weak self] phase, onlyIfBrowsing in
                    self?.setOverlayPhase(phase, onlyIfBrowsing: onlyIfBrowsing)
                }
            )
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            guard overlayPhase.wrappedValue != .verified else { return }
            report(error)
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            guard overlayPhase.wrappedValue != .verified else { return }
            report(error)
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            guard overlayPhase.wrappedValue != .verified else { return }
            report("验证页面已停止，请关闭后重新打开验证页。")
        }

        private func report(_ error: Error) {
            let failure = error as NSError
            guard failure.domain != NSURLErrorDomain || failure.code != NSURLErrorCancelled else { return }
            report(String(format: NeiroLocalization.string("验证页加载失败：%@"),
                          NetworkErrorText.message(for: error, fallback: "网页加载失败，请重试")))
        }

        private func setOverlayPhase(_ phase: ExternalVerificationOverlayPhase, onlyIfBrowsing: Bool = false) {
            guard isActive else { return }
            if onlyIfBrowsing, overlayPhase.wrappedValue != .browsing { return }
            let previous = overlayPhase.wrappedValue
            overlayPhase.wrappedValue = phase
            if phase == .verified && previous != .verified {
                NetworkRouteManager.shared.refreshVerifiedSiteLatencyIfFailed("hentai-asmr")
            }
        }

        private func report(_ text: String) {
            isLoading.wrappedValue = false
            message.wrappedValue = text.neiroLocalized
        }
    }
}
