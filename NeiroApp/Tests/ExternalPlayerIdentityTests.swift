import Observation
import SwiftUI
import UIKit
import Vision
import XCTest
@testable import Neiro

@MainActor
final class ExternalPlayerIdentityTests: XCTestCase {
    func testExternalPlayerSubtitleUsesSiteNameBeforeAndAfterDetailLoad() throws {
        let sites = [
            (ExternalSourceID.hentaiAsmrProvider, ExternalSourceID.hentaiAsmrInstance, "HENTAIASMR.MOE"),
            (ExternalSourceID.alistProvider, ExternalSourceID.alistMoonInstance, "ASMRMOON.COM"),
            (ExternalSourceID.alistProvider, ExternalSourceID.alistGayInstance, "ASMRGAY.COM"),
            (ExternalSourceID.alistProvider, ExternalSourceID.alistRainyAsmrInstance, "RAINYASMR.COM")
        ]
        for (providerID, instanceID, siteName) in sites {
            let mount = SourceMountIdentity(providerID: providerID, instanceID: instanceID,
                                            rawWorkKey: "work/track", catalogRJ: nil,
                                            sourcePageURL: nil, coverURL: nil)
            let work = try Work(id: ExternalWorkIDAllocator.firstID, title: "External work", sourceMount: mount)
            let track = AudioTrack(id: "external-track", title: "Track", streamUrl: nil,
                                   artist: "Original artist", workId: work.id, sourceMount: mount,
                                   mediaRoute: .external(ExternalMediaRoute(
                                       headers: [:], userAgent: "test", supportsByteRangeCache: false,
                                       supportsAudioEffects: false, requiresPerPlaybackResolution: true)))

            XCTAssertEqual(PlayerTrackSubtitle.text(for: track, work: nil), siteName,
                           "Source attribution must survive missing or failed detail loads")
            XCTAssertEqual(PlayerTrackSubtitle.text(for: track, work: work), siteName,
                           "External works without circle or voice actors still show their website")
        }
    }

    func testExternalPlayerSubtitlePrefersCreatorsAndHandlesSingleFieldGracefully() throws {
        let descriptor = ExternalSourceDescriptor(
            providerID: ExternalSourceID.jasmrProvider,
            instanceID: ExternalSourceID.jasmrInstance,
            displayName: "JASMR",
            badgeName: "JASMR",
            baseURL: URL(string: "https://jasmr.net/")!,
            capabilities: .readOnlyExternal
        )
        let mount = SourceMountIdentity(providerID: descriptor.providerID, instanceID: descriptor.instanceID,
                                        rawWorkKey: "rj01", catalogRJ: "RJ01",
                                        sourcePageURL: nil, coverURL: nil)
        let ref = SourceTrackRef(work: SourceWorkRef(descriptor: descriptor, rawWorkKey: "rj01"), rawTrackKey: "t1")
        let node = try TrackNode(type: .audio, title: "01.mp3", hash: "t1",
                                 sourceTrackMount: SourceTrackMount(rawTrackKey: "t1"))

        var bothWork = try Work(id: ExternalWorkIDAllocator.firstID, title: "Work", sourceMount: mount)
        bothWork.externalMetadata = ExternalWorkMetadata(circleName: "CircleX", voiceActors: ["CV1", "CV2"])
        let bothTrack = try XCTUnwrap(AudioTrack.external(
            from: node, work: bothWork, mount: mount, capabilities: descriptor.capabilities,
            workTitle: bothWork.title, sourceTrackRef: ref))
        XCTAssertEqual(PlayerTrackSubtitle.text(for: bothTrack, work: nil), "CircleX ｜ CV1·CV2")
        XCTAssertEqual(PlayerTrackSubtitle.text(for: bothTrack, work: bothWork), "CircleX ｜ CV1·CV2")

        var circleOnlyWork = try Work(id: ExternalWorkIDAllocator.firstID + 1, title: "Work", sourceMount: mount)
        circleOnlyWork.externalMetadata = ExternalWorkMetadata(circleName: "CircleOnly", voiceActors: [])
        let circleOnlyTrack = try XCTUnwrap(AudioTrack.external(
            from: node, work: circleOnlyWork, mount: mount, capabilities: descriptor.capabilities,
            workTitle: circleOnlyWork.title, sourceTrackRef: ref))
        XCTAssertEqual(PlayerTrackSubtitle.text(for: circleOnlyTrack, work: circleOnlyWork), "CircleOnly")

        var vaOnlyWork = try Work(id: ExternalWorkIDAllocator.firstID + 2, title: "Work", sourceMount: mount)
        vaOnlyWork.externalMetadata = ExternalWorkMetadata(circleName: nil, voiceActors: ["CVSolo"])
        let vaOnlyTrack = try XCTUnwrap(AudioTrack.external(
            from: node, work: vaOnlyWork, mount: mount, capabilities: descriptor.capabilities,
            workTitle: vaOnlyWork.title, sourceTrackRef: ref))
        XCTAssertEqual(PlayerTrackSubtitle.text(for: vaOnlyTrack, work: vaOnlyWork), "CVSolo")
    }

    func testOfficialPlayerSubtitlePreservesCreatorsAndRejectsStaleDetail() throws {
        let work = try JSONDecoder().decode(Work.self, from: Data(#"""
        {"id":42,"title":"Official","name":" Circle ","vas":[
            {"id":"1","name":" Actor A "},{"id":"2","name":"Actor A"},
            {"id":"3","name":"Actor B"},{"id":"4","name":" "}
        ]}
        """#.utf8))
        let track = AudioTrack(id: "42/track", title: "Track", streamUrl: nil,
                               artist: " Queue circle ", workId: 42, mediaRoute: .asmrOne)

        XCTAssertEqual(PlayerTrackSubtitle.text(for: track, work: work), "Circle ｜ Actor A·Actor B")
        XCTAssertEqual(PlayerTrackSubtitle.text(for: track, work: nil), "Queue circle")
        XCTAssertEqual(PlayerTrackSubtitle.text(for: track, work: work.withLocalID(43)), "Queue circle")
    }

    func testOfficialPlayerSubtitleUsesTrackVoiceActorsBeforeWorkDetailLoads() {
        let withBoth = AudioTrack(id: "42/t1", title: "Track", streamUrl: nil,
                                  artist: " Queue circle ", workId: 42, mediaRoute: .asmrOne,
                                  voiceActors: [" Actor A ", "Actor A", "Actor B", " "])
        XCTAssertEqual(PlayerTrackSubtitle.text(for: withBoth, work: nil), "Queue circle ｜ Actor A·Actor B")

        let onlyVAs = AudioTrack(id: "42/t2", title: "Track", streamUrl: nil,
                                 artist: "   ", workId: 42, mediaRoute: .asmrOne,
                                 voiceActors: ["Actor A", "Actor B"])
        XCTAssertEqual(PlayerTrackSubtitle.text(for: onlyVAs, work: nil), "Actor A·Actor B")
    }

    func testRegistryRejectsForeignWorkBeforeAllocatingAnIdentity() throws {
        let fixture = ExternalPlayerFixture()
        defer { fixture.close() }
        let expected = fixture.mount(key: "root")
        for foreign in [
            fixture.mount(key: "other"),
            fixture.mount(key: "root", instance: "other-instance"),
            SourceMountIdentity(providerID: "other-provider", instanceID: expected.instanceID,
                                rawWorkKey: expected.rawWorkKey, catalogRJ: nil,
                                sourcePageURL: nil, coverURL: nil)
        ] {
            let work = try Work(id: 0, title: "Wrong identity", sourceMount: foreign)
            XCTAssertNil(fixture.registry.stampLocalID(work, mount: expected))
        }
        let official = try Work(id: 42, title: "Official")
        XCTAssertNil(fixture.registry.stampLocalID(official, mount: expected))
        XCTAssertEqual(fixture.allocator.assignedCount, 0)
        let accepted = try fixture.registeredWork(key: "root")
        XCTAssertEqual(accepted.id, ExternalWorkIDAllocator.firstID)
    }

    func testExternalPlayerRequestRestoresRegisteredIDWithoutOfficialRequests() async throws {
        let fixture = ExternalPlayerFixture()
        defer { fixture.close() }
        let work = try fixture.registeredWork(key: "root")
        let request = try XCTUnwrap(PlayerWorkRequest(track: fixture.track(work: work)))
        let loaded = try await request.load(api: fixture.api, externalSources: fixture.registry,
                                            isCurrent: { true })
        XCTAssertEqual(loaded.id, work.id)
        XCTAssertEqual(loaded.sourceMount?.identityKey, work.sourceMount?.identityKey)
        XCTAssertEqual(loaded.title, "Mounted detail ready")
        XCTAssertEqual(fixture.allocator.assignedCount, 1)
        let requests = await fixture.provider.workRequests
        XCTAssertEqual(requests.map(\.rawWorkKey), ["root"])
        XCTAssertEqual(requests.first?.descriptor, fixture.provider.descriptor)
        XCTAssertTrue(fixture.network.requests.isEmpty)
        XCTAssertTrue(PlayerMenuSnapshot.current(track: try fixture.track(work: work), work: loaded).canViewDetail)
    }

    func testExternalRequestRejectsReturnedWorkFromAnotherMount() async throws {
        let fixture = ExternalPlayerFixture()
        defer { fixture.close() }
        let work = try fixture.registeredWork(key: "root")
        await fixture.provider.setReturnedWork(try Work(id: 0, title: "Foreign",
                                                       sourceMount: fixture.mount(key: "foreign")))
        let request = try XCTUnwrap(PlayerWorkRequest(track: fixture.track(work: work)))
        do {
            _ = try await request.load(api: fixture.api, externalSources: fixture.registry, isCurrent: { true })
            XCTFail("A foreign result must not receive the requested work's local ID")
        } catch {
            XCTAssertEqual(error as? ExternalSourceError, .identityAllocationFailed)
        }
        XCTAssertEqual(fixture.allocator.assignedCount, 1)
        XCTAssertTrue(fixture.network.requests.isEmpty)
    }

    func testCancelledProviderResponseCannotBecomeCurrentWork() async throws {
        let gate = ExternalPlayerRequestGate()
        let fixture = ExternalPlayerFixture(gate: gate)
        defer { fixture.close() }
        let request = try XCTUnwrap(PlayerWorkRequest(track: fixture.track(work: fixture.registeredWork(key: "root"))))
        let task = Task {
            try await request.load(api: fixture.api, externalSources: fixture.registry, isCurrent: { true })
        }
        let result = try await finishSuspended(task, gate: gate) { task.cancel() }
        switch result {
        case .success: XCTFail("A provider may ignore cancellation; the player must still reject its response")
        case .failure(let error): XCTAssertTrue(error is CancellationError)
        }
        XCTAssertTrue(fixture.network.requests.isEmpty)
    }

    func testChangedSourceWithSameIntegerIDRejectsLateResponse() async throws {
        let gate = ExternalPlayerRequestGate()
        let fixture = ExternalPlayerFixture(gate: gate)
        defer { fixture.close() }
        let work = try fixture.registeredWork(key: "root")
        let request = try XCTUnwrap(PlayerWorkRequest(track: fixture.track(work: work)))
        let current = ExternalPlayerCurrentRequest(request)
        let task = Task {
            try await request.load(api: fixture.api, externalSources: fixture.registry,
                                   isCurrent: { current.value == request })
        }
        let other = try Work(id: work.id, title: "Another instance",
                             sourceMount: fixture.mount(key: "root", instance: "other-instance"))
        let result = try await finishSuspended(task, gate: gate) {
            current.value = try PlayerWorkRequest(track: fixture.track(work: other))
        }
        switch result {
        case .success: XCTFail("Matching integer IDs do not make two external mounts interchangeable")
        case .failure(let error): XCTAssertTrue(error is CancellationError)
        }
        XCTAssertFalse(request.matches(other))
        XCTAssertTrue(fixture.network.requests.isEmpty)
    }

    func testDisablingSourceDuringLoadRejectsTheResponseAndKeepsItsLink() async throws {
        let gate = ExternalPlayerRequestGate()
        let fixture = ExternalPlayerFixture(gate: gate)
        defer { fixture.close() }
        let track = try fixture.track(work: fixture.registeredWork(key: "root"))
        let request = try XCTUnwrap(PlayerWorkRequest(track: track))
        let task = Task {
            try await request.load(api: fixture.api, externalSources: fixture.registry, isCurrent: { true })
        }
        let result = try await finishSuspended(task, gate: gate) { fixture.settings.setEnabled(false) }
        switch result {
        case .success: XCTFail("Disabled sources cannot finish a pending detail load")
        case .failure(let error): XCTAssertEqual(error as? ExternalSourceError, .providerUnavailable)
        }
        let menu = PlayerMenuSnapshot.current(track: track, work: nil,
                                              detailLoadError: ExternalSourceError.providerUnavailable.localizedDescription)
        XCTAssertEqual(menu.canonicalURL, track.sourceMount?.sourcePageURL)
        XCTAssertTrue(menu.canCopy)
        XCTAssertTrue(menu.canShare)
        XCTAssertTrue(menu.canViewDetail, "The existing detail action must expose the retained error and retry")
        XCTAssertTrue(fixture.network.requests.isEmpty)
    }

    func testProviderFailureStaysExplicitAndNeverUsesOfficialAPI() async throws {
        let fixture = ExternalPlayerFixture()
        defer { fixture.close() }
        await fixture.provider.setFailure(.blockedByProtection)
        let request = try XCTUnwrap(PlayerWorkRequest(track: fixture.track(work: fixture.registeredWork(key: "root"))))
        do {
            _ = try await request.load(api: fixture.api, externalSources: fixture.registry, isCurrent: { true })
            XCTFail("Provider failure must remain a failure")
        } catch {
            XCTAssertEqual(error as? ExternalSourceError, .blockedByProtection)
        }
        XCTAssertTrue(fixture.network.requests.isEmpty)
    }

    func testMountedLinksRemainAvailableBeforeDetailAndIgnoreForeignWork() throws {
        let fixture = ExternalPlayerFixture()
        defer { fixture.close() }
        let work = try fixture.registeredWork(key: "root")
        let track = try fixture.track(work: work)
        let wrong = try Work(id: work.id, title: "Foreign",
                             sourceMount: fixture.mount(key: "foreign"))
        for candidate in [nil, wrong] as [Work?] {
            let menu = PlayerMenuSnapshot.current(track: track, work: candidate)
            XCTAssertTrue(menu.isExternalSource)
            XCTAssertFalse(menu.hasCurrentWork)
            XCTAssertFalse(menu.canViewDetail)
            XCTAssertEqual(menu.canonicalURL, track.sourceMount?.sourcePageURL)
            XCTAssertEqual(menu.dlsiteURL?.lastPathComponent, "RJ01728828.html")
            XCTAssertTrue(menu.canCopy)
            XCTAssertTrue(menu.canShare)
        }
    }

    func testExternalWithoutPageNeverCreatesOfficialLinkButRealRJCanOpenDLsite() {
        for rj in ["RJ123456", "rj01728828"] {
            let links = ExternalWorkLinks(workID: 1, displayID: rj, sourceURLString: nil,
                                          isExternalSource: true)
            XCTAssertNil(links.canonicalURL)
            XCTAssertNil(links.canonicalURLFull)
            XCTAssertEqual(links.dlsiteURL?.host, "www.dlsite.com")
            XCTAssertEqual(links.dlsiteURL?.lastPathComponent, "\(rj.uppercased()).html")
        }
        let absent = ExternalWorkLinks(workID: 1_000_000_000, displayID: "1000000000",
                                        sourceURLString: nil, isExternalSource: true)
        XCTAssertNil(absent.canonicalURL)
        XCTAssertNil(absent.dlsiteURL)
    }

    func testExternalPageRequiresWebURLAndVirtualIDCannotUseOfficialRJRoute() throws {
        for raw in ["file:///tmp/work", "javascript:alert(1)", "https:missing-host"] {
            let links = ExternalWorkLinks(workID: 1_000_000_000, displayID: "RJ01728828",
                                          sourceURLString: nil, sourcePageURL: try XCTUnwrap(URL(string: raw)),
                                          isExternalSource: true)
            XCTAssertNil(links.canonicalURL)
            XCTAssertNil(links.canonicalURLFull)
        }
        let virtual = ExternalWorkLinks(workID: 1_000_000_000, displayID: "RJ01728828", sourceURLString: nil)
        XCTAssertNil(virtual.canonicalURL)
        XCTAssertNil(virtual.canonicalURLFull)
        let page = try XCTUnwrap(URL(string: "https://source.example.test/work"))
        let external = ExternalWorkLinks(workID: 1_000_000_000, displayID: "RJ01728828",
                                         sourceURLString: nil, sourcePageURL: page, isExternalSource: true)
        XCTAssertEqual(external.canonicalURL, page)
        XCTAssertEqual(external.canonicalURLFull, page)
    }

    func testOfficialRequestAndLinksKeepTheirExistingRoute() async throws {
        let fixture = ExternalPlayerFixture()
        defer { fixture.close() }
        fixture.network.setResponse(Data(#"{"id":42,"title":"Official","source_id":"RJ123456"}"#.utf8),
                                    for: "/api/work/42")
        let track = AudioTrack(id: "42/file", title: "Track", streamUrl: "https://media.example.test/track.mp3",
                               workId: 42, sourceId: "RJ123456", hash: "42/file", mediaRoute: .asmrOne)
        let request = try XCTUnwrap(PlayerWorkRequest(track: track))
        let work = try await request.load(api: fixture.api, externalSources: fixture.registry,
                                          isCurrent: { true })
        XCTAssertEqual(work.id, 42)
        XCTAssertEqual(fixture.network.requests.compactMap { $0.url?.path }, ["/api/work/42"])
        let externalRequests = await fixture.provider.workRequests
        XCTAssertTrue(externalRequests.isEmpty)
        let menu = PlayerMenuSnapshot.current(track: track, work: work)
        XCTAssertFalse(menu.isExternalSource)
        XCTAssertTrue(menu.canViewDetail)
        XCTAssertEqual(menu.canonicalURL?.absoluteString, "https://www.asmr.one/work/RJ123456")
        let plain = ExternalWorkLinks(workID: 42, displayID: nil, sourceURLString: nil)
        XCTAssertEqual(plain.canonicalURL?.absoluteString, "https://www.asmr.one/work/42")
        let full = ExternalWorkLinks(workID: 42, displayID: "custom", sourceURLString: nil, sourceType: "other")
        XCTAssertEqual(full.canonicalURLFull?.absoluteString, "https://www.asmr.one/work/42/other/custom")
    }

    func testRealPlayerPresenterLoadsMountedRootAndChildThroughSameRegistry() async throws {
        let fixture = ExternalPlayerFixture()
        defer { fixture.close() }
        let state = ExternalPlayerPresentationState()
        let services = ExternalPlayerPresentationServices(fixture: fixture)
        let content = ExternalPlayerPresentationRoot(state: state, services: services, fixture: fixture)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive })
        let previousKeyWindow = scene.windows.first { $0.isKeyWindow }
        let root = ExternalPlayerHostingController(rootView: content)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.rootViewController = root
        window.makeKeyAndVisible()
        root.view.frame = window.bounds
        root.view.layoutIfNeeded()
        do {
            try await waitUntil { root.didAppear && root.view.window === window }
            for key in ["root", "root/child"] {
                let work = try fixture.registeredWork(key: key, title: "Waiting for detail")
                state.request = PlayerDetailRequest(work: work)
                try await waitUntil { self.findPresenter(in: root)?.phase == .shown }
                try await assertRenderedText("MOUNTEDDETAILREADY", in: window)
                let requests = await fixture.provider.workRequests
                XCTAssertEqual(requests.filter { $0.rawWorkKey == key }.count, 1)
                let tracks = await fixture.provider.trackRequests
                XCTAssertEqual(tracks.filter { $0 == key }.count, 1)
                XCTAssertTrue(fixture.network.requests.isEmpty, "Mounted detail must not load official work or account data")
                state.request = nil
                try await waitUntil { self.findPresenter(in: root)?.phase == .idle }
            }
            XCTAssertEqual(state.dismissCount, 2)
            await closeWindow(root, window: window, previousKeyWindow: previousKeyWindow)
        } catch {
            await closeWindow(root, window: window, previousKeyWindow: previousKeyWindow)
            throw error
        }
    }

    private func finishSuspended(_ task: Task<Work, Error>, gate: ExternalPlayerRequestGate,
                                 update: () throws -> Void) async throws -> Result<Work, Error> {
        do {
            try await waitUntil { await gate.entered }
            try update()
        } catch {
            task.cancel()
            await gate.release()
            _ = await task.result
            throw error
        }
        await gate.release()
        return await task.result
    }

    private func waitUntil(file: StaticString = #filePath, line: UInt = #line,
                           _ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !(await condition()), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        guard await condition() else {
            XCTFail("Expected player state was not reached", file: file, line: line)
            throw ExternalPlayerTestError.timeout
        }
    }

    private func findPresenter(in root: UIViewController) -> PlayerDetailPresenter? {
        if let presenter = root as? PlayerDetailPresenter { return presenter }
        return root.children.compactMap { findPresenter(in: $0) }.first
    }

    private func assertRenderedText(_ expected: String, in window: UIWindow) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        var lastText = ""
        var lastImage: UIImage?
        while ContinuousClock.now < deadline {
            window.layoutIfNeeded()
            var complete = false
            let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
                complete = window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
            }
            lastImage = image
            if complete {
                let data = try XCTUnwrap(image.pngData())
                lastText = try await Task.detached {
                    let request = VNRecognizeTextRequest()
                    request.recognitionLevel = .accurate
                    request.recognitionLanguages = ["en-US"]
                    request.usesLanguageCorrection = false
                    try VNImageRequestHandler(data: data, options: [:]).perform([request])
                    return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
                        .joined().uppercased().filter { $0.isLetter || $0.isNumber }
                }.value
                if lastText.contains(expected) { return }
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        if let lastImage {
            let attachment = XCTAttachment(image: lastImage)
            attachment.name = "external-player-detail-last-frame"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        XCTFail("Mounted detail was not rendered; actual text: \(lastText)")
        throw ExternalPlayerTestError.timeout
    }

    private func closeWindow<Content: View>(_ root: ExternalPlayerHostingController<Content>,
                                            window: UIWindow, previousKeyWindow: UIWindow?) async {
        root.view.endEditing(true)
        if root.presentedViewController != nil {
            await withCheckedContinuation { continuation in
                root.dismiss(animated: false) { continuation.resume() }
            }
        }
        if root.didAppear && !root.didDisappear {
            root.beginAppearanceTransition(false, animated: false)
            root.endAppearanceTransition()
        }
        window.isHidden = true
        window.rootViewController = nil
        previousKeyWindow?.makeKey()
    }

    func testSelfHostedAndDirectoryTracksNeverEmitOfficialLinksAndHideDetailEntry() throws {
        let selfHostedBase = try XCTUnwrap(URL(string: "https://selfhosted.example.test"))
        let shTrackWithID = AudioTrack(
            id: "sh-110",
            title: "selfhosted_part1.mp3",
            streamUrl: "https://selfhosted.example.test/api/media/stream/110",
            workId: 110,
            hash: "110/1",
            mediaRoute: .selfHosted(headers: [:]),
            isFromDirectoryTree: true
        )
        let dirMenuWithServer = PlayerMenuSnapshot.current(
            track: shTrackWithID,
            work: nil,
            selfHostedBaseURL: selfHostedBase
        )
        XCTAssertTrue(dirMenuWithServer.isSelfHostedSource)
        XCTAssertTrue(dirMenuWithServer.isFromDirectoryTree)
        XCTAssertTrue(dirMenuWithServer.canViewDirectory)
        XCTAssertFalse(dirMenuWithServer.canViewDetail)
        XCTAssertEqual(dirMenuWithServer.canonicalURL?.absoluteString, "https://selfhosted.example.test/work/110")

        // 自建目录项缺少服务地址时也绝对不得回落构造 www.asmr.one 链接
        let orphanSelfHostedMenu = PlayerMenuSnapshot.current(
            track: shTrackWithID,
            work: nil,
            selfHostedBaseURL: nil
        )
        XCTAssertNil(orphanSelfHostedMenu.canonicalURL)
        XCTAssertFalse(orphanSelfHostedMenu.canCopy)
        XCTAssertFalse(orphanSelfHostedMenu.canShare)

        // 自建纯目录项无 workId 时分享站点基址，不指向 asmr.one
        let shFolderTrack = AudioTrack(
            id: "sh-dir",
            title: "folder_track.mp3",
            streamUrl: "https://selfhosted.example.test/api/media/stream/path",
            workId: nil,
            hash: "/folder/track",
            mediaRoute: .selfHosted(headers: [:]),
            isFromDirectoryTree: true
        )
        let folderMenu = PlayerMenuSnapshot.current(
            track: shFolderTrack,
            work: nil,
            selfHostedBaseURL: selfHostedBase
        )
        XCTAssertEqual(folderMenu.canonicalURL?.absoluteString, "https://selfhosted.example.test")
        XCTAssertFalse(folderMenu.canViewDetail)

        // 外源目录树（如 AList / OpenList）同样禁用“查看作品页面”，链接指向真实站点页
        let pageURL = try XCTUnwrap(URL(string: "https://openlist.example.test/dir/work"))
        let mount = SourceMountIdentity(
            providerID: ExternalSourceID.alistProvider,
            instanceID: ExternalSourceID.alistRainyAsmrInstance,
            rawWorkKey: "/dir/work",
            catalogRJ: nil,
            sourcePageURL: pageURL,
            coverURL: nil
        )
        let extDirTrack = AudioTrack(
            id: "ext-dir-1",
            title: "track.mp3",
            streamUrl: nil,
            workId: 1_000_000_110,
            sourceMount: mount,
            mediaRoute: .external(ExternalMediaRoute(
                headers: [:],
                userAgent: "test",
                supportsByteRangeCache: false,
                supportsAudioEffects: false,
                requiresPerPlaybackResolution: true
            )),
            isFromDirectoryTree: true
        )
        let extDirMenu = PlayerMenuSnapshot.current(
            track: extDirTrack,
            work: nil,
            detailLoadError: "Restricted"
        )
        XCTAssertFalse(extDirMenu.canViewDetail)
        XCTAssertTrue(extDirMenu.canViewDirectory)
        XCTAssertEqual(extDirMenu.canonicalURL, pageURL)

        let catalogTrack = AudioTrack(
            id: "sh-cat",
            title: "catalog.mp3",
            streamUrl: "https://selfhosted.example.test/api/media/stream/42/1",
            workId: 42,
            sourceId: "RJ01665579",
            hash: "42/1",
            mediaRoute: .selfHosted(headers: [:]),
            isFromDirectoryTree: false
        )
        let catalogMenu = PlayerMenuSnapshot.current(track: catalogTrack, work: nil, selfHostedBaseURL: selfHostedBase)
        XCTAssertFalse(catalogMenu.canViewDirectory)

        let playlist = PlaylistSummary(
            id: "pl-1",
            name: "List",
            privacy: 1,
            locale: nil,
            worksCount: 1,
            latestWorkID: nil,
            userName: "admin"
        )
        XCTAssertEqual(playlist.shareURL(baseURL: selfHostedBase)?.absoluteString, "https://selfhosted.example.test/playlist?id=pl-1")
        XCTAssertEqual(playlist.shareURL?.absoluteString, "https://www.asmr.one/playlist?id=pl-1")
    }
}

private enum ExternalPlayerTestError: Error { case timeout, unexpectedKeychainAccess }

@MainActor
private final class ExternalPlayerCurrentRequest {
    var value: PlayerWorkRequest?
    init(_ value: PlayerWorkRequest) { self.value = value }
}

@MainActor
private final class ExternalPlayerFixture {
    let defaultsName: String
    let defaults: UserDefaults
    let subtitleLibraryDirectory: URL
    let settings: ExternalSourcesSettings
    let allocator: ExternalWorkIDAllocator
    let registry: ExternalSourceRegistry
    let provider: ExternalPlayerProvider
    let network: ExternalPlayerNetworkFixture
    let session: URLSession
    let api: AsmrAPI

    init(gate: ExternalPlayerRequestGate? = nil) {
        let defaultsName = "external-player-\(UUID().uuidString)"
        self.defaultsName = defaultsName
        let defaults = UserDefaults(suiteName: defaultsName)!
        self.defaults = defaults
        let subtitleLibraryDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ExternalPlayerIdentityTests-\(UUID().uuidString)", isDirectory: true)
        self.subtitleLibraryDirectory = subtitleLibraryDirectory
        let settings = ExternalSourcesSettings(defaults: defaults)
        settings.setEnabled(true)
        self.settings = settings
        let allocator = ExternalWorkIDAllocator()
        self.allocator = allocator
        let registry = ExternalSourceRegistry(settings: settings, allocator: allocator)
        self.registry = registry
        let provider = ExternalPlayerProvider(gate: gate)
        self.provider = provider
        registry.register(provider)
        let network = ExternalPlayerNetworkFixture()
        self.network = network
        ExternalPlayerURLProtocol.register(network)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ExternalPlayerURLProtocol.self]
        configuration.httpAdditionalHeaders = ["X-External-Player-Test": network.identifier]
        let session = URLSession(configuration: configuration)
        self.session = session
        self.api = AsmrAPI(client: APIClient(baseURL: URL(string: "https://official-api.example.test")!,
                                             session: session))
    }

    func mount(key: String, instance: String = "player-test") -> SourceMountIdentity {
        SourceMountIdentity(providerID: "player-provider", instanceID: instance, rawWorkKey: key,
                            catalogRJ: "RJ01728828", sourcePageURL: URL(string: "https://source.example.test/\(key)"),
                            coverURL: nil)
    }

    func registeredWork(key: String, title: String = "Mounted snapshot") throws -> Work {
        let mount = mount(key: key)
        let work = try Work(id: 0, title: title, sourceMount: mount)
        return try XCTUnwrap(registry.stampLocalID(work, mount: mount))
    }

    func track(work: Work) throws -> AudioTrack {
        let mount = try XCTUnwrap(work.sourceMount)
        let key = "\(mount.rawWorkKey)/one.mp3"
        let node = try TrackNode(type: .audio, title: "One", hash: key,
                                 mediaStreamUrl: "https://media.example.test/one.mp3", duration: 60,
                                 sourceTrackMount: SourceTrackMount(rawTrackKey: key))
        return try XCTUnwrap(AudioTrack.external(from: node, work: work, mount: mount,
                                                 capabilities: .readOnlyExternal, workTitle: work.title))
    }

    func close() {
        session.invalidateAndCancel()
        ExternalPlayerURLProtocol.remove(network)
        defaults.removePersistentDomain(forName: defaultsName)
        try? FileManager.default.removeItem(at: subtitleLibraryDirectory)
    }
}

private actor ExternalPlayerRequestGate {
    private(set) var entered = false
    private var released = false
    private var continuation: CheckedContinuation<Void, Never>?
    func suspend() async {
        entered = true
        guard !released else { return }
        await withCheckedContinuation { continuation = $0 }
    }
    func release() {
        released = true
        continuation?.resume()
        continuation = nil
    }
}

private actor ExternalPlayerProvider: ExternalSourceProvider {
    nonisolated let descriptor = ExternalSourceDescriptor(
        providerID: "player-provider", instanceID: "player-test", displayName: "Player test", badgeName: "Test",
        baseURL: URL(string: "https://source.example.test")!, capabilities: .readOnlyExternal)
    private let gate: ExternalPlayerRequestGate?
    private var returnedWork: Work?
    private var failure: ExternalSourceError?
    private(set) var workRequests: [SourceWorkRef] = []
    private(set) var trackRequests: [String] = []
    init(gate: ExternalPlayerRequestGate?) { self.gate = gate }
    func setReturnedWork(_ work: Work) { returnedWork = work }
    func setFailure(_ value: ExternalSourceError) { failure = value }

    func fetchWork(ref: SourceWorkRef) async throws -> Work {
        workRequests.append(ref)
        if let gate { await gate.suspend() }
        if let failure { throw failure }
        if let returnedWork { return returnedWork }
        return try Work(id: 0, title: "Mounted detail ready",
                         sourceMount: SourceMountIdentity(providerID: descriptor.providerID,
                                                          instanceID: descriptor.instanceID,
                                                          rawWorkKey: ref.rawWorkKey,
                                                          catalogRJ: "RJ01728828",
                                                          sourcePageURL: descriptor.baseURL, coverURL: nil))
    }

    func fetchTracks(ref: SourceWorkRef) async throws -> [TrackNode] {
        trackRequests.append(ref.rawWorkKey)
        let key = "\(ref.rawWorkKey)/one.mp3"
        return [try TrackNode(type: .audio, title: "One", hash: key,
                               mediaStreamUrl: "https://media.example.test/one.mp3", duration: 60,
                               sourceTrackMount: SourceTrackMount(rawTrackKey: key))]
    }

    func search(keyword: String, page: Int, pageSize: Int) async throws -> ExternalSourcePage<Work> {
        throw ExternalSourceError.unsupportedMedia
    }
    func resolveMedia(track: SourceTrackRef) async throws -> ResolvedExternalMedia {
        throw ExternalSourceError.unsupportedMedia
    }
}

private final class ExternalPlayerNetworkFixture: @unchecked Sendable {
    let identifier = UUID().uuidString
    private let lock = NSLock()
    private var recorded: [URLRequest] = []
    private var responses: [String: Data] = [:]
    var requests: [URLRequest] {
        lock.lock(); defer { lock.unlock() }
        return recorded
    }
    func setResponse(_ data: Data, for path: String) {
        lock.lock(); defer { lock.unlock() }
        responses[path] = data
    }
    func response(for request: URLRequest) -> Data? {
        lock.lock(); defer { lock.unlock() }
        recorded.append(request)
        return responses[request.url?.path ?? ""]
    }
}

private final class ExternalPlayerURLProtocol: URLProtocol {
    private static let lock = NSLock()
    private static var fixtures: [String: ExternalPlayerNetworkFixture] = [:]
    static func register(_ fixture: ExternalPlayerNetworkFixture) {
        lock.lock(); defer { lock.unlock() }
        fixtures[fixture.identifier] = fixture
    }
    static func remove(_ fixture: ExternalPlayerNetworkFixture) {
        lock.lock(); defer { lock.unlock() }
        fixtures.removeValue(forKey: fixture.identifier)
    }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.lock.lock()
        let fixture = request.value(forHTTPHeaderField: "X-External-Player-Test").flatMap { Self.fixtures[$0] }
        Self.lock.unlock()
        guard let data = fixture?.response(for: request), let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                             headerFields: ["Content-Type": "application/json"]) else {
            client?.urlProtocol(self, didFailWithError: URLError(.resourceUnavailable))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@MainActor @Observable
private final class ExternalPlayerPresentationState {
    var request: PlayerDetailRequest?
    var dismissCount = 0
}

@MainActor
private final class ExternalPlayerPresentationServices {
    let auth: AuthSession
    let library: UserLibraryService
    let review: UserReviewService
    let playlists: PlaylistService
    let membership: WorkPlaylistMembershipService
    let resumeSettings: ResumePromptSettings
    let resumeCoordinator = ResumePromptCoordinator()
    let similarWorks: SimilarWorksService
    let creatorWorks: CreatorWorksService
    let relatedDisplay: RelatedWorksDisplaySettings
    let blocklist: BlocklistStore
    let coordinator = PlayerPresentationCoordinator()
    let lyricsStore = LyricsStore()
    let subtitleLibrary: SubtitleLibraryStore
    let lyricsPiPManager = LyricsPiPManager()
    let overlay = WindowMiniPlayerOverlay(playbackAvailable: { false })
    init(fixture: ExternalPlayerFixture) {
        let api = fixture.api
        let auth = AuthSession(api: api, keychain: ExternalPlayerKeychain())
        self.auth = auth
        let membership = WorkPlaylistMembershipService(api: api, auth: auth)
        self.membership = membership
        self.library = UserLibraryService(api: api, auth: auth, membership: membership)
        self.review = UserReviewService(api: api, auth: auth)
        self.playlists = PlaylistService(api: api, auth: auth, membership: membership)
        self.resumeSettings = ResumePromptSettings(defaults: fixture.defaults)
        self.similarWorks = SimilarWorksService(api: api)
        self.creatorWorks = CreatorWorksService(api: api)
        self.relatedDisplay = RelatedWorksDisplaySettings(defaults: fixture.defaults)
        self.blocklist = BlocklistStore(defaults: fixture.defaults)
        self.subtitleLibrary = SubtitleLibraryStore(directory: fixture.subtitleLibraryDirectory)
    }
}

private final class ExternalPlayerKeychain: AuthKeychain {
    func saveToken(_ token: String) throws { throw ExternalPlayerTestError.unexpectedKeychainAccess }
    func readToken() throws -> String { throw ExternalPlayerTestError.unexpectedKeychainAccess }
    func deleteToken() throws { throw ExternalPlayerTestError.unexpectedKeychainAccess }
}

private struct ExternalPlayerPresentationRoot: View {
    let state: ExternalPlayerPresentationState
    let services: ExternalPlayerPresentationServices
    let fixture: ExternalPlayerFixture
    var body: some View {
        Color.clear.background {
            PlayerWorkDetailPresenter(
                request: Binding(get: { state.request }, set: { state.request = $0 }),
                api: fixture.api, externalSources: fixture.registry, onDismiss: { state.dismissCount += 1 })
        }
        .environment(services.auth)
        .environment(services.library)
        .environment(services.review)
        .environment(services.playlists)
        .environment(services.membership)
        .environment(services.resumeSettings)
        .environment(services.resumeCoordinator)
        .environment(services.similarWorks)
        .environment(services.creatorWorks)
        .environment(services.relatedDisplay)
        .environment(services.blocklist)
        .environment(services.coordinator)
        .environment(services.lyricsStore)
        .environment(services.subtitleLibrary)
        .environment(services.lyricsPiPManager)
        .environment(services.overlay)
        .environment(\.colorScheme, .light)
    }
}

private final class ExternalPlayerHostingController<Content: View>: UIHostingController<Content> {
    private(set) var didAppear = false
    private(set) var didDisappear = false
    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        didAppear = true
        didDisappear = false
    }
    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        didDisappear = true
    }
}
