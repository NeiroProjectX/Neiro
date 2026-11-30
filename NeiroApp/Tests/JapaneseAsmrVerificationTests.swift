import Foundation
import WebKit
import XCTest
@testable import Neiro

@MainActor
final class JapaneseAsmrVerificationTests: XCTestCase {
    func testClearanceScopeRejectsForeignExpiredInsecureAndLoginCookies() throws {
        let url = try XCTUnwrap(URL(string: "https://japaneseasmr.com/page/2/"))
        let now = Date()
        let root = try cookie(value: "root-clearance", expires: now.addingTimeInterval(60))
        let page = try cookie(value: "page-clearance", path: "/page/2/", expires: now.addingTimeInterval(60))
        let rejected = [
            try cookie(name: "wordpress_logged_in", value: "site-login"),
            try cookie(name: "__cf_bm", value: "not-required"),
            try cookie(domain: ".asmr.one"),
            try cookie(domain: ".japaneseasmr.com.example.test"),
            try cookie(domain: "www.japaneseasmr.com"),
            try cookie(secure: false),
            try cookie(ports: "8443"),
            try cookie(expires: now.addingTimeInterval(-60)),
            try cookie(path: "/page/20"),
            try cookie(path: "/151342/")
        ]
        let permitted = JapaneseAsmrVerificationSession.permittedClearanceCookies(
            rejected + [root, page], for: url, now: now)
        XCTAssertEqual(permitted.map(\.value), ["page-clearance", "root-clearance"],
                       "系统 Cookie 范围：secure=\(root.isSecure)，domain=\(root.domain)，ports=\(String(describing: root.portList))")
        let explicitHTTPS = try cookie(value: "https-only", ports: "443")
        XCTAssertEqual(JapaneseAsmrVerificationSession.permittedClearanceCookies([explicitHTTPS], for: url).count, 1)
        for address in ["http://japaneseasmr.com/", "https://japaneseasmr.com:444/",
                        "https://user:pass@japaneseasmr.com/", "https://www.japaneseasmr.com/",
                        "https://v.weeab0o.xyz/RJ01726738.m3u8", "https://asmr.one/"] {
            let target = try XCTUnwrap(URL(string: address))
            XCTAssertFalse(JapaneseAsmrVerificationSession.isSourceURL(target))
            XCTAssertTrue(JapaneseAsmrVerificationSession.permittedClearanceCookies([root], for: target).isEmpty)
            XCTAssertThrowsError(try JapaneseAsmrVerificationSession.anonymousRequest(for: target))
        }
    }

    func testTemporaryWebKitStorageOnlyDecoratesItsOwnHTMLRequest() async throws {
        let verified = JapaneseAsmrVerificationSession()
        let separate = JapaneseAsmrVerificationSession()
        XCTAssertFalse(verified.dataStore.isPersistent)
        XCTAssertFalse(separate.dataStore.isPersistent)
        for value in [try cookie(), try cookie(name: "wordpress_logged_in", value: "unrelated-login")] {
            await withCheckedContinuation { continuation in
                verified.dataStore.httpCookieStore.setCookie(value) { continuation.resume() }
            }
        }
        let url = try XCTUnwrap(URL(string: "https://japaneseasmr.com/"))
        let beforeBrowser = try await verified.request(for: url)
        XCTAssertNil(beforeBrowser.value(forHTTPHeaderField: "Cookie"), "尚未确定验证浏览器身份时不复用 Cookie")
        let browserUserAgent = "MobileDevice/WebKitVerifier"
        try verified.setBrowserUserAgent(browserUserAgent)
        let request = try await verified.request(for: url)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Cookie"), "cf_clearance=verified")
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
        XCTAssertFalse(request.httpShouldHandleCookies)
        XCTAssertEqual(request.value(forHTTPHeaderField: "User-Agent"), browserUserAgent)
        try separate.setBrowserUserAgent(browserUserAgent)
        let separateRequest = try await separate.request(for: url)
        XCTAssertNil(separateRequest.value(forHTTPHeaderField: "Cookie"))
        let ordinary = try ExternalSourceRequestFactory.makeGET(url)
        XCTAssertNil(ordinary.value(forHTTPHeaderField: "Cookie"), "共享工厂不得读取单站验证状态")
        let mediaURL = try XCTUnwrap(URL(string: "https://v.weeab0o.xyz/RJ01726738.m3u8"))
        do {
            _ = try await verified.request(for: mediaURL)
            XCTFail("验证 Cookie 不得发给媒体 CDN")
        } catch { XCTAssertEqual(error as? ExternalSourceError, .invalidResponse) }
    }

    func testBrowserUserAgentRejectsEmptyValuesAndHeaderInjection() {
        let verification = JapaneseAsmrVerificationSession()
        for value in ["", "  ", "WebKit\r\nCookie: foreign", "WebKit\0"] {
            XCTAssertThrowsError(try verification.setBrowserUserAgent(value))
        }
    }

    func testTaskRedirectDelegateRejectsOutOfScopeRequestsBeforeFollowing() throws {
        let url = try XCTUnwrap(URL(string: "https://japaneseasmr.com/page/2/?s=ear"))
        var original = try JapaneseAsmrVerificationSession.anonymousRequest(for: url)
        original.setValue("cf_clearance=verified", forHTTPHeaderField: "Cookie")
        original.setValue("MobileDevice/WebKitVerifier", forHTTPHeaderField: "User-Agent")
        let session = ExternalSourceRequestFactory.makeSession()
        defer { session.invalidateAndCancel() }
        let task = session.dataTask(with: original)
        let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 302, httpVersion: "HTTP/1.1",
                                                   headerFields: [:]))
        let delegate = JapaneseAsmrHTMLRedirectDelegate()
        for address in ["https://unrelated.example/page/2/?s=ear", "https://japaneseasmr.com:444/page/2/?s=ear",
                        "http://japaneseasmr.com/page/2/?s=ear", "https://japaneseasmr.com/wp-login.php",
                        "https://japaneseasmr.com/page/2/?s=other"] {
            let redirect = URLRequest(url: try XCTUnwrap(URL(string: address)))
            var completed = false
            delegate.urlSession(session, task: task, willPerformHTTPRedirection: response, newRequest: redirect) {
                completed = true
                XCTAssertNil($0, "跨来源或改变原位置的重定向必须在网络发送前拒绝")
            }
            XCTAssertTrue(completed)
        }
        var samePage = URLRequest(url: url)
        samePage.setValue("wordpress_logged_in=wrong", forHTTPHeaderField: "Cookie")
        samePage.setValue("wrong", forHTTPHeaderField: "Authorization")
        samePage.setValue("wrong", forHTTPHeaderField: "User-Agent")
        let allowed = try XCTUnwrap(JapaneseAsmrHTMLRedirectDelegate.resolve(original: original, proposed: samePage))
        XCTAssertEqual(allowed.value(forHTTPHeaderField: "Cookie"), "cf_clearance=verified")
        XCTAssertEqual(allowed.value(forHTTPHeaderField: "User-Agent"), "MobileDevice/WebKitVerifier")
        XCTAssertNil(allowed.value(forHTTPHeaderField: "Authorization"))
        XCTAssertFalse(allowed.httpShouldHandleCookies)
    }

    private func cookie(name: String = "cf_clearance", value: String = "verified",
                        domain: String = ".japaneseasmr.com", path: String = "/", secure: Bool = true,
                        expires: Date = Date().addingTimeInterval(60), ports: String? = nil) throws -> HTTPCookie {
        var properties: [HTTPCookiePropertyKey: Any] = [.name: name, .value: value, .domain: domain,
                                                      .path: path, .expires: expires]
        if secure { properties[.secure] = "TRUE" }
        if let ports { properties[.port] = ports }
        return try XCTUnwrap(HTTPCookie(properties: properties))
    }
}
