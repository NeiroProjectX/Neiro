import CFNetwork
import XCTest
@testable import Neiro

final class NetworkRouteManagerTests: XCTestCase {
    private final class SettingsBox: @unchecked Sendable {
        private let lock = NSLock()
        private var settings = AppProxySettings(mode: .direct, host: "", port: 0, username: nil, password: nil)
        func read() -> AppProxySettings { lock.withLock { settings } }
        func update(_ value: AppProxySettings) { lock.withLock { settings = value } }
    }

    func testExistingSessionUsesNewProxyForNextRequestAndKeepsProtocolConfiguration() async throws {
        let settings = SettingsBox()
        let pool = AppNetworkSessions(settings: { settings.read() })
        let token = UUID().uuidString
        let host = "proxy-settings.test"
        APIClientRoutingMockURLProtocol.setResponse(.init(body: Data("ok".utf8)), forHost: host, token: token)
        defer { APIClientRoutingMockURLProtocol.clear(token: token) }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpAdditionalHeaders = ["X-Test-Token": token]
        configuration.protocolClasses = [APIClientRoutingMockURLProtocol.self]
        configuration.timeoutIntervalForRequest = 7
        configuration.httpShouldSetCookies = false
        let original = pool.make(configuration: configuration)
        defer { original.invalidateAndCancel() }
        let direct = try pool.current(original)
        defer { direct.invalidateAndCancel() }
        XCTAssertNil(direct.configuration.connectionProxyDictionary)
        let request = URLRequest(url: try XCTUnwrap(URL(string: "https://" + host + "/probe")))
        let (first, _) = try await pool.current(original).data(for: request)
        XCTAssertEqual(first, Data("ok".utf8))
        settings.update(AppProxySettings(mode: .http, host: "proxy.test", port: 1234, username: nil, password: nil))
        let proxied = try pool.current(original)
        defer { proxied.invalidateAndCancel() }
        XCTAssertFalse(direct === proxied)
        XCTAssertTrue(try pool.current(original) === proxied)
        XCTAssertEqual(proxied.configuration.connectionProxyDictionary?["HTTPSProxy"] as? String, "proxy.test")
        XCTAssertEqual(proxied.configuration.timeoutIntervalForRequest, 7)
        XCTAssertEqual(proxied.configuration.protocolClasses?.first.map { ObjectIdentifier($0) }, ObjectIdentifier(APIClientRoutingMockURLProtocol.self))
        XCTAssertFalse(proxied.configuration.httpShouldSetCookies)
        let (second, _) = try await pool.current(original).data(for: request)
        XCTAssertEqual(second, Data("ok".utf8))
        XCTAssertEqual(APIClientRoutingMockURLProtocol.requestLog(token: token).count, 2)
    }

    func testInjectedSessionIsPreservedEvenWhenAppSettingsAreInvalid() throws {
        let pool = AppNetworkSessions(settings: { throw URLError(.badURL) })
        let injected = URLSession(configuration: .ephemeral)
        defer { injected.invalidateAndCancel() }
        XCTAssertTrue(try pool.current(injected) === injected)
        let managed = pool.make(configuration: .ephemeral)
        defer { managed.invalidateAndCancel() }
        XCTAssertThrowsError(try pool.current(managed))
    }

    func testInvalidProxyDoesNotSilentlyBecomeDirect() throws {
        for port in [0, -1, 65536] {
            let settings = AppProxySettings(mode: .http, host: "proxy.test", port: port, username: nil, password: nil)
            XCTAssertThrowsError(try settings.apply(to: .ephemeral))
        }
        let settings = AppProxySettings(mode: .http, host: "https://proxy.test/path", port: 80, username: nil, password: nil)
        XCTAssertThrowsError(try settings.validate())
    }

    func testCredentialsAreRestrictedToTheConfiguredProxyAndAreNotRetried() throws {
        let settings = AppProxySettings(mode: .http, host: "proxy.test", port: 1234, username: "test", password: "fixture-only")
        let proxy = URLProtectionSpace(proxyHost: "proxy.test", port: 1234, type: NSURLProtectionSpaceHTTPProxy,
                                       realm: nil, authenticationMethod: NSURLAuthenticationMethodHTTPBasic)
        let server = URLProtectionSpace(host: "proxy.test", port: 1234, protocol: "https", realm: nil,
                                        authenticationMethod: NSURLAuthenticationMethodHTTPBasic)
        let wrongProxy = URLProtectionSpace(proxyHost: "other.test", port: 1234, type: NSURLProtectionSpaceHTTPProxy,
                                            realm: nil, authenticationMethod: NSURLAuthenticationMethodHTTPBasic)
        XCTAssertEqual(settings.credential(for: proxy, previousFailureCount: 0)?.user, "test")
        XCTAssertNil(settings.credential(for: proxy, previousFailureCount: 1))
        XCTAssertNil(settings.credential(for: server, previousFailureCount: 0))
        XCTAssertNil(settings.credential(for: wrongProxy, previousFailureCount: 0))
    }

    func testSocksAuthenticationReachesStreamConfiguration() throws {
        let settings = AppProxySettings(mode: .socks5, host: "127.0.0.1", port: 1080, username: "test", password: "fixture-only")
        let configuration = URLSessionConfiguration.ephemeral
        try settings.apply(to: configuration)
        let socks = try XCTUnwrap(configuration.connectionProxyDictionary?[kCFStreamPropertySOCKSProxy as String] as? [AnyHashable: Any])
        XCTAssertEqual(socks[kCFStreamPropertySOCKSUser] as? String, "test")
        XCTAssertEqual(socks[kCFStreamPropertySOCKSProxyPort] as? Int, 1080)
    }

    func testExternalSourcePingItemURLsAlignWithProviderDescriptors() {
        let sites = ExternalSourcePingItem.allSites
        XCTAssertEqual(sites.count, 8)
        let siteMap = Dictionary(uniqueKeysWithValues: sites.map { ($0.id, $0.checkURL.absoluteString) })
        let badgeMap = Dictionary(uniqueKeysWithValues: sites.map { ($0.id, $0.badgeText) })
        XCTAssertEqual(siteMap["jasmr"], "https://www.jasmr.net")
        XCTAssertEqual(badgeMap["jasmr"], "JM")
        XCTAssertEqual(siteMap["hentai-asmr"], "https://hentaiasmr.moe")
        XCTAssertEqual(siteMap["japanese-asmr"], "https://japaneseasmr.com")
        XCTAssertEqual(siteMap["asmr-hentai"], "https://asmrhentai.net")
        XCTAssertEqual(siteMap["asmr18fans"], "https://asmr18.fans")
        XCTAssertEqual(siteMap["asmrmoon"], "https://asmrmoon.com")
        XCTAssertEqual(siteMap["asmrgay"], "https://www.asmrgay.com")
        XCTAssertEqual(siteMap["rainyasmr"], "https://www.rainyasmr.com")
        XCTAssertEqual(badgeMap["rainyasmr"], "RA")
    }

    @MainActor
    func testExternalSiteSingleProbeAndClearRespectOfflineMode() throws {
        let manager = NetworkRouteManager.shared
        let defaults = UserDefaults.standard
        let previousOffline = defaults.object(forKey: APIClient.pureOfflineModeKey)
        defaults.set(true, forKey: APIClient.pureOfflineModeKey)
        defer {
            manager.clearExternalLatencies()
            if let previousOffline {
                defaults.set(previousOffline, forKey: APIClient.pureOfflineModeKey)
            } else {
                defaults.removeObject(forKey: APIClient.pureOfflineModeKey)
            }
        }

        manager.clearExternalLatencies()
        let firstSite = try XCTUnwrap(ExternalSourcePingItem.allSites.first)
        manager.measureExternalSite(firstSite)
        XCTAssertFalse(manager.isMeasuringExternalSite(firstSite.id))
        XCTAssertTrue(manager.externalLatencies.isEmpty)
    }
}
