import Foundation
import XCTest
@testable import Neiro

final class JapaneseAsmrVerificationViewTests: XCTestCase {
    func testOnlyTheSourceMayNavigateTheMainFrame() throws {
        for raw in ["https://japaneseasmr.com/", "https://japaneseasmr.com/page/3/?s=voice",
                    "https://japaneseasmr.com:443/cdn-cgi/challenge-platform/h/g/orchestrate/chl_page/v1"] {
            XCTAssertTrue(JapaneseAsmrVerificationNavigationPolicy.allows(try XCTUnwrap(URL(string: raw)), isMainFrame: true), raw)
        }
        for raw in ["http://japaneseasmr.com/", "https://japaneseasmr.com.evil.invalid/", "https://other.japaneseasmr.com/",
                    "https://japaneseasmr.com:8443/", "https://user:password@japaneseasmr.com/",
                    "https://challenges.cloudflare.com/turnstile/v0/", "file:///tmp/page.html", "javascript:alert(1)"] {
            XCTAssertFalse(JapaneseAsmrVerificationNavigationPolicy.allows(try XCTUnwrap(URL(string: raw)), isMainFrame: true), raw)
        }
    }

    func testChallengeFramesDoNotGrantPermissionToNavigateOrOpenWindows() throws {
        let source = try XCTUnwrap(URL(string: "https://japaneseasmr.com/"))
        let challenge = try XCTUnwrap(URL(string: "https://challenges.cloudflare.com/cdn-cgi/challenge-platform/h/g/turnstile/"))
        XCTAssertTrue(JapaneseAsmrVerificationNavigationPolicy.allows(challenge, isMainFrame: false))
        XCTAssertFalse(JapaneseAsmrVerificationNavigationPolicy.allows(challenge, isMainFrame: true))
        XCTAssertFalse(JapaneseAsmrVerificationNavigationPolicy.allows(source, isMainFrame: true, opensWindow: true))
        XCTAssertFalse(JapaneseAsmrVerificationNavigationPolicy.allows(challenge, isMainFrame: false, opensWindow: true))
        for raw in ["https://challenges.cloudflare.com.evil.invalid/", "https://cloudflare.com/",
                    "http://challenges.cloudflare.com/", "https://user@challenges.cloudflare.com/"] {
            XCTAssertFalse(JapaneseAsmrVerificationNavigationPolicy.allows(try XCTUnwrap(URL(string: raw)), isMainFrame: false), raw)
        }
    }

    func testVerificationCannotTurnIntoAnAccountLogin() throws {
        for path in ["wp-login.php", "wp-login.php?redirect_to=%2F", "wp-signup.php", "wp-admin/", "login", "register/"] {
            let url = try XCTUnwrap(URL(string: "https://japaneseasmr.com/" + path))
            XCTAssertFalse(JapaneseAsmrVerificationNavigationPolicy.allows(url, isMainFrame: true), path)
            XCTAssertFalse(JapaneseAsmrVerificationNavigationPolicy.allows(url, isMainFrame: false), path)
        }
    }

    func testChallengeInitializationFramesAreAllowedWithoutRelaxingMainNavigation() throws {
        for raw in ["about:blank", "about:srcdoc"] {
            let url = try XCTUnwrap(URL(string: raw))
            XCTAssertTrue(JapaneseAsmrVerificationNavigationPolicy.allows(url, isMainFrame: false), raw)
            XCTAssertFalse(JapaneseAsmrVerificationNavigationPolicy.allows(url, isMainFrame: true), raw)
            XCTAssertFalse(JapaneseAsmrVerificationNavigationPolicy.allows(url, isMainFrame: false, opensWindow: true), raw)
        }
        for raw in ["about:config", "about:blank?redirect=https://example.com", "data:text/html,challenge", "file:///tmp/challenge"] {
            XCTAssertFalse(JapaneseAsmrVerificationNavigationPolicy.allows(try XCTUnwrap(URL(string: raw)), isMainFrame: false), raw)
        }
    }
}
