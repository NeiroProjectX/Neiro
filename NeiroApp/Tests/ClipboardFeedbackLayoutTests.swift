import UIKit
import XCTest
@testable import Neiro

@MainActor
final class ClipboardFeedbackLayoutTests: XCTestCase {
    func testNewClipboardIdentityClearsAlreadyPrefetchedWork() throws {
        let coordinator = ClipboardWorkCoordinator()
        coordinator.present(work: try Work(id: 101, title: "Old", sourceId: "RJ00000101"))
        coordinator.present(match: RJMatchResult(id: 102, rjCode: "RJ00000102", rawMatched: "RJ00000102"))
        XCTAssertEqual(coordinator.detectedMatch?.id, 102)
        XCTAssertNil(coordinator.detectedWork)
        coordinator.dismiss()
    }

    func testUnchangedClipboardChangeCountIsSkippedAcrossCoordinatorRestarts() throws {
        let suite = "com.neiro.tests.clipboard-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let firstLaunch = ClipboardWorkCoordinator(defaults: defaults)
        XCTAssertTrue(firstLaunch.shouldReadClipboard(forChangeCount: 17))
        XCTAssertFalse(firstLaunch.shouldReadClipboard(forChangeCount: 17))
        XCTAssertEqual(firstLaunch.probeState, .idle)

        firstLaunch.present(match: RJMatchResult(id: 1_534_688, rjCode: "RJ01534688", rawMatched: "RJ01534688"))
        XCTAssertEqual(firstLaunch.probeState, .checking)
        firstLaunch.present(work: try Work(id: 1_534_689, title: "Indexed", sourceId: "RJ01534689"))
        XCTAssertEqual(firstLaunch.probeState, .indexed)
        firstLaunch.dismiss()

        let coldRelaunch = ClipboardWorkCoordinator(defaults: defaults)
        XCTAssertFalse(coldRelaunch.shouldReadClipboard(forChangeCount: 17))
        XCTAssertTrue(coldRelaunch.shouldReadClipboard(forChangeCount: 18))
    }

    func testResolveWorkByCatalogCodeFallsBackToSearchWhenNumericIDIs404() async throws {
        let host = "koe-\(UUID().uuidString.lowercased()).example.test"
        let recorder = CatalogStubPathRecorder()
        CatalogStubURLProtocol.register(host: host) { req in
            let path = req.url?.path ?? ""
            recorder.append(path)
            if path == "/api/work/1769715" {
                return (404, Data(#"{"error":"Work not found"}"#.utf8))
            }
            if path.hasPrefix("/api/search/") {
                let body = #"{"works":[{"id":3785,"title":"TG Real Work","source_id":"RJ01769715"}],"pagination":{"currentPage":1,"pageSize":20,"totalCount":1}}"#
                return (200, Data(body.utf8))
            }
            if path == "/api/work/3785" {
                let body = #"{"id":3785,"title":"TG Real Work","source_id":"RJ01769715"}"#
                return (200, Data(body.utf8))
            }
            return (404, Data())
        }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CatalogStubURLProtocol.self]
        let session = URLSession(configuration: config)
        defer {
            session.invalidateAndCancel()
            CatalogStubURLProtocol.unregister(host: host)
        }

        let client = APIClient(baseURL: URL(string: "https://\(host)")!, session: session)
        let api = AsmrAPI(client: client)
        let resolved = try await api.resolveWorkByCatalogCode("RJ01769715", numericHintID: 1_769_715)
        XCTAssertEqual(resolved.id, 3785)
        XCTAssertEqual(resolved.sourceId, "RJ01769715")
        let recordedPaths = recorder.snapshot()
        XCTAssertTrue(recordedPaths.contains("/api/work/1769715"))
        XCTAssertTrue(recordedPaths.contains("/api/work/3785"))

        // 前缀不同的 VJ/RJ 不得误匹配，外源 catalogRJ 可供复制
        let wrongPrefixWork = try Work(id: 99, title: "VJ", sourceId: "VJ01769715")
        XCTAssertFalse(AsmrAPI.work(wrongPrefixWork, matchesCatalogCode: "RJ01769715"))
        let extMount = SourceMountIdentity(
            providerID: ExternalSourceID.hentaiAsmrProvider,
            instanceID: "default",
            rawWorkKey: "https://www.hentaiasmr.moe/test/",
            catalogRJ: "RJ01769715",
            sourcePageURL: nil,
            coverURL: nil,
            displayTitle: "Ext",
            sourceBadge: "HA"
        )
        let extWork = try Work(id: -501, title: "Ext", sourceId: nil, sourceMount: extMount)
        XCTAssertEqual(extWork.copyableCatalogCode, "RJ01769715")
        XCTAssertEqual(extWork.catalogCopyTitleKey, "复制 RJ 号")
        XCTAssertEqual(extWork.catalogCopiedToastKey, "已复制 RJ 号")
    }

    func testExternalSourcesViewModelBeginSearchTransitionClearsFailureAndShowsSkeletonImmediately() throws {
        let suite = "test.ext.transition.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = ExternalSourcesSettings(defaults: defaults)
        let registry = ExternalSourceRegistry(settings: settings)
        let vm = ExternalSourcesViewModel(registry: registry, settings: settings, initialProviderID: ExternalSourceID.jasmr)
        XCTAssertFalse(vm.isLoading)
        vm.beginSearchTransition()
        XCTAssertTrue(vm.isLoading)
        XCTAssertNil(vm.error)
    }

    func testCenteredSheetFeedbackStaysAbovePlayerWhenSheetMovesAndResizes() throws {
        try withWindow { window, root in
            let sheet = UIView()
            sheet.translatesAutoresizingMaskIntoConstraints = false
            root.view.addSubview(sheet)
            let left = sheet.leadingAnchor.constraint(equalTo: root.view.leadingAnchor, constant: 200)
            let top = sheet.topAnchor.constraint(equalTo: root.view.topAnchor, constant: 300)
            let width = sheet.widthAnchor.constraint(equalToConstant: 624)
            let height = sheet.heightAnchor.constraint(equalToConstant: 820)
            NSLayoutConstraint.activate([left, top, width, height])
            let bubble = makeBubble(in: window)
            bubble.position(in: sheet, playerClearance: MiniPlayer.occupiedHeight)
            window.layoutIfNeeded()
            assertPosition(of: bubble, above: sheet, clearance: MiniPlayer.occupiedHeight, in: window)

            left.constant = 120
            top.constant = 180
            width.constant = 700
            height.constant = 960
            window.setNeedsLayout()
            window.layoutIfNeeded()
            assertPosition(of: bubble, above: sheet, clearance: MiniPlayer.occupiedHeight, in: window)
            XCTAssertFalse(bubble.isUserInteractionEnabled)
        }
    }

    func testRepeatedFeedbackReplacesOldHostConstraintsAndRemovesPlayerClearance() throws {
        try withWindow { window, root in
            let sheet = UIView(frame: CGRect(x: 200, y: 300, width: 624, height: 820))
            root.view.addSubview(sheet)
            let bubble = makeBubble(in: window)
            bubble.position(in: sheet, playerClearance: MiniPlayer.occupiedHeight)
            window.layoutIfNeeded()

            // 前一条提示仍在窗口中时 sheet 已退出，下一次复制需重新定位。
            sheet.removeFromSuperview()
            window.layoutIfNeeded()
            XCTAssertTrue(bubble.superview === window)
            bubble.position(in: root.view, playerClearance: 0)
            window.setNeedsLayout()
            window.layoutIfNeeded()
            assertPosition(of: bubble, above: root.view, clearance: 0, in: window)
            XCTAssertFalse(bubble.hasAmbiguousLayout)
        }
    }

    private func assertPosition(of bubble: UIView, above host: UIView, clearance: CGFloat,
                                in window: UIWindow, file: StaticString = #filePath, line: UInt = #line) {
        let safeFrame = host.convert(host.safeAreaLayoutGuide.layoutFrame, to: window)
        XCTAssertEqual(bubble.frame.midX, safeFrame.midX, accuracy: 0.5, file: file, line: line)
        XCTAssertEqual(bubble.frame.maxY, safeFrame.maxY - clearance - 24,
                       accuracy: 0.5, file: file, line: line)
        XCTAssertLessThanOrEqual(bubble.frame.width, min(320, safeFrame.width - 32) + 0.5,
                                file: file, line: line)
    }

    private func makeBubble(in window: UIWindow) -> ClipboardFeedbackBubble {
        let bubble = ClipboardFeedbackBubble(frame: .zero)
        bubble.translatesAutoresizingMaskIntoConstraints = false
        bubble.text = "已复制标题"
        window.addSubview(bubble)
        return bubble
    }

    private func withWindow(_ body: (UIWindow, UIViewController) throws -> Void) throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let root = UIViewController()
        window.frame = CGRect(x: 0, y: 0, width: 1024, height: 1366)
        window.rootViewController = root
        window.isHidden = false
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        root.view.frame = window.bounds
        root.view.layoutIfNeeded()
        try body(window, root)
    }
}

private final class CatalogStubPathRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var paths: [String] = []

    func append(_ path: String) {
        lock.lock()
        paths.append(path)
        lock.unlock()
    }

    func snapshot() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return paths
    }
}

private final class CatalogStubURLProtocol: URLProtocol {
    typealias Handler = @Sendable (URLRequest) -> (Int, Data)
    private static let lock = NSLock()
    nonisolated(unsafe) private static var handlers: [String: Handler] = [:]

    static func register(host: String, handler: @escaping Handler) {
        lock.lock()
        handlers[host.lowercased()] = handler
        lock.unlock()
    }

    static func unregister(host: String) {
        lock.lock()
        handlers.removeValue(forKey: host.lowercased())
        lock.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool {
        guard let host = request.url?.host?.lowercased() else { return false }
        lock.lock()
        let matched = handlers[host] != nil
        lock.unlock()
        return matched
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let host = url.host?.lowercased() else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        Self.lock.lock()
        let handler = Self.handlers[host]
        Self.lock.unlock()
        guard let handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }
        let (status, data) = handler(request)
        guard let resp = HTTPURLResponse(
            url: url,
            statusCode: status,
            httpVersion: nil,
            headerFields: ["Content-Type": "application/json"]
        ) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotParseResponse))
            return
        }
        client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
