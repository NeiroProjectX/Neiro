import Foundation
import WebKit
import XCTest
@testable import Neiro

@MainActor
final class HentaiAsmrVerificationTests: XCTestCase {
    func testSourceAndMediaHostsStayWithinHentaiAsmrScope() throws {
        for address in ["https://hentaiasmr.moe/", "https://cdn.hentaiasmr.moe/mf/42/1.mp3"] {
            XCTAssertTrue(HentaiAsmrVerificationSession.isSourceURL(try XCTUnwrap(URL(string: address))))
        }
        for address in ["http://hentaiasmr.moe/", "https://hentaiasmr.moe:444/",
                        "https://www.hentaiasmr.moe/", "https://asmr.one/"] {
            let url = try XCTUnwrap(URL(string: address))
            XCTAssertFalse(HentaiAsmrVerificationSession.isSourceURL(url))
            XCTAssertThrowsError(try HentaiAsmrVerificationSession.anonymousRequest(for: url))
        }
    }

    func testClearanceCookiesAreTemporaryAndHostScoped() throws {
        let session = HentaiAsmrVerificationSession()
        XCTAssertFalse(session.dataStore.isPersistent)
        let page = try XCTUnwrap(URL(string: "https://hentaiasmr.moe/"))
        let root = try cookie(value: "root-clearance")
        let media = try XCTUnwrap(URL(string: "https://cdn.hentaiasmr.moe/mf/42/1.mp3"))
        XCTAssertEqual(HentaiAsmrVerificationSession.permittedClearanceCookies([root], for: page).count, 1)
        XCTAssertEqual(HentaiAsmrVerificationSession.permittedClearanceCookies([root], for: media).count, 1)
        XCTAssertTrue(HentaiAsmrVerificationSession.permittedClearanceCookies(
            [try cookie(domain: ".asmr.one")], for: page).isEmpty)
        XCTAssertTrue(HentaiAsmrVerificationSession.permittedClearanceCookies(
            [try cookie(secure: false)], for: page).isEmpty)
    }

    private func cookie(name: String = "cf_clearance", value: String = "verified",
                        domain: String = ".hentaiasmr.moe", path: String = "/",
                        secure: Bool = true) throws -> HTTPCookie {
        var properties: [HTTPCookiePropertyKey: Any] = [
            .name: name, .value: value, .domain: domain, .path: path,
            .expires: Date().addingTimeInterval(60)
        ]
        if secure { properties[.secure] = "TRUE" }
        return try XCTUnwrap(HTTPCookie(properties: properties))
    }
}
