import SwiftUI
import UIKit
import Vision
import XCTest
@testable import Neiro

@MainActor
final class ExternalSourcePresentationTests: XCTestCase {
    func testExternalMetadataRemainsVisibleAtNarrowAndAccessibleWidths() async throws {
        let metadata = ExternalWorkMetadata(price: 488, rating: 4.5, ratingCount: 12,
                                            publishedDate: "2026-10-08T10:00:00", genres: ["ASMR", "CALM"])
        for width in [CGFloat(144), 280] {
            for typeSize in [DynamicTypeSize.large, .accessibility3] {
                let content = ExternalWorkCardMetadata(metadata: metadata, presentation: .full)
                        .environment(\.dynamicTypeSize, typeSize)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        .background(Color.white)
                        .ignoresSafeArea()
                try await withWindow(content, size: CGSize(width: width, height: 640)) { _, window in
                    let snapshot = try await capture(window, containing: ["ASMR", "CALM", "488", "JPY", "20261008"])
                    XCTAssertTrue(snapshot.text.contains("45"), "评分也应实际绘制：\(snapshot.text)")
                    attach(snapshot.image, name: "external-metadata-\(Int(width))-\(typeSize)")
                }
            }
        }
    }

    func testSharedCardShowsExternalMetadataOnlyForMountedWorks() async throws {
        let metadata = ExternalWorkMetadata(publishedDate: "2042-03-04", genres: ["CALM"])
        let primary = try Work(id: 1, title: "PRIMARY")
        var primaryWithExternalFields = primary
        primaryWithExternalFields.externalMetadata = metadata
        var mounted = try makeMountedWork(title: "MOUNTED", path: "work")
        mounted.externalMetadata = metadata

        let size = CGSize(width: 184, height: 640)
        let cover = CGSize(width: 184, height: 120)
        let proposal = CGSize(width: 184, height: 1200)
        let baseline = try await withWindow(WorkCardContent(work: primary, coverURL: nil, coverFrame: cover), size: size) { host, _ in
            host.sizeThatFits(in: proposal)
        }
        try await withWindow(WorkCardContent(work: primaryWithExternalFields, coverURL: nil, coverFrame: cover), size: size) { host, window in
            let unchanged = host.sizeThatFits(in: proposal)
            XCTAssertEqual(unchanged.width, baseline.width, accuracy: 0.5)
            XCTAssertEqual(unchanged.height, baseline.height, accuracy: 0.5,
                           "主源卡片不能因附带外源字段增加标签或日期行")
            let snapshot = try await capture(window, containing: ["PRIMARY"])
            XCTAssertFalse(snapshot.text.contains("CALM"))
            XCTAssertFalse(snapshot.text.contains("20420304"))
        }
        try await withWindow(WorkCardContent(work: mounted, coverURL: nil, coverFrame: cover), size: size) { _, window in
            let snapshot = try await capture(window, containing: ["MOUNTED", "CALM", "20420304"])
            attach(snapshot.image, name: "mounted-work-card-metadata")
        }
    }

    func testFiveSourceNamesAndOnlyTheUpdateDateRemainVisibleWhenSelectingEachSource() async throws {
        let suite = "ExternalSourcePresentationTests.new-sites.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = ExternalSourcesSettings(defaults: defaults)
        let registry = ExternalSourceRegistry(settings: settings)
        let sourceIDs = [ExternalSourceID.jasmr, ExternalSourceID.hentaiAsmr, ExternalSourceID.alistMoon,
                         ExternalSourceID.alistGay, ExternalSourceID.japaneseAsmr, ExternalSourceID.asmrHentai]
        for id in sourceIDs {
            let parts = id.split(separator: "|")
            let descriptor = ExternalSourceDescriptor(
                providerID: String(parts[0]), instanceID: String(parts[1]),
                displayName: ExternalSourceID.displayName(for: id), badgeName: ExternalSourceID.badgeName(for: id),
                baseURL: URL(string: "https://presentation.invalid/")!, capabilities: .readOnlyExternal)
            var work = try makeMountedWork(title: "SOURCE WORK", path: "post:151342", descriptor: descriptor)
            work.externalMetadata = ExternalWorkMetadata(publishedDate: "2026-10-08", updatedDate: "2026/10/09",
                                                        genres: ["ASMR", "耳かき", "癒し"])
            registry.register(ExternalPresentationProvider(child: work, audio: nil, descriptor: descriptor))
        }
        let vm = ExternalSourcesViewModel(registry: registry, settings: settings,
                                          initialProviderID: ExternalSourceID.defaultProviderID)
        let content = NavigationStack {
            ExternalSourcesView(viewModel: vm)
                .environment(registry)
                .environment(settings)
                .environment(BlocklistStore(defaults: defaults))
                .environment(FloatingPanelCoordinator())
        }
        try await withWindow(content, size: CGSize(width: 390, height: 844)) { _, window in
            _ = try await capture(window, containing: ["SOURCEWORK"])
            for id in sourceIDs {
                await vm.selectProvider(id)
                let name = ExternalSourceID.displayName(for: id).uppercased().filter { $0.isLetter || $0.isNumber }
                let providerID = String(id.split(separator: "|").first ?? "")
                let isDirectory = providerID == ExternalSourceID.alistProvider
                let isRich = ExternalSourceID.usesRichCatalogPresentation(providerID: providerID)
                let expected: [String]
                if isDirectory {
                    expected = ["SOURCEWORK"]
                } else if isRich {
                    expected = ["SOURCEWORK", "ASMR", "261008"]
                } else {
                    expected = ["SOURCEWORK", "ASMR", "20261009"]
                }
                let snapshot = try await capture(window, containing: expected)
                if isDirectory {
                    XCTAssertFalse(snapshot.text.contains("20261009"))
                    XCTAssertFalse(snapshot.text.contains("20261008") || snapshot.text.contains("261008"))
                } else if isRich {
                    XCTAssertFalse(snapshot.text.contains("20261009"), "富信息来源卡片仅保留角标短日期，不再重复显示更新时间")
                } else {
                    XCTAssertFalse(snapshot.text.contains("20261008") || snapshot.text.contains("261008"),
                                   "目录来源已有更新时间时不再重复显示发布日期")
                }
                // 只识别选择条，避免卡片上的来源角标替截断的按钮文字蒙混过关。
                var selectorText = ""
                let deadline = ContinuousClock.now.advanced(by: .seconds(3))
                repeat {
                    let image = try await render(window)
                    let selector = try XCTUnwrap(scrollViews(in: window).first {
                        $0.bounds.height < 90 && $0.contentSize.width > $0.bounds.width + 1
                    })
                    let frame = selector.convert(selector.bounds, to: window).intersection(window.bounds)
                    let pixels = CGRect(x: frame.minX * image.scale, y: frame.minY * image.scale,
                                        width: frame.width * image.scale, height: frame.height * image.scale)
                    let cropped = try XCTUnwrap(image.cgImage?.cropping(to: pixels))
                    let data = try XCTUnwrap(UIImage(cgImage: cropped).pngData())
                    selectorText = try await Task.detached { try Self.recognizedText(in: data) }.value
                    if selectorText.contains(name) { break }
                    await Task.yield()
                } while ContinuousClock.now < deadline
                XCTAssertTrue(selectorText.contains(name), "来源按钮应完整显示 \(name)，实际：\(selectorText)")
                XCTAssertEqual(vm.selectedProviderID, id)
                if id == ExternalSourceID.japaneseAsmr {
                    let data = try XCTUnwrap(snapshot.image.pngData())
                    let japanese = try await Task.detached {
                        let request = VNRecognizeTextRequest()
                        request.recognitionLevel = .accurate
                        request.recognitionLanguages = ["ja-JP", "en-US"]
                        request.usesLanguageCorrection = false
                        try VNImageRequestHandler(data: data, options: [:]).perform([request])
                        return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined()
                    }.value
                    XCTAssertTrue(japanese.contains("耳かき"), "新站日文标签应实际绘制：\(japanese)")
                }
                attach(snapshot.image, name: "new-source-\(name)-selector-and-dates")
            }
        }
    }

    func testNewPageLoadsHentaiWithoutToggleAndDirectoryRootHasOnlyFolders() async throws {
        let suite = "ExternalSourcePresentationTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = ExternalSourcesSettings(defaults: defaults)
        settings.setEnabled(false)
        settings.setSelectedProviderID(ExternalSourceID.alistMoon)
        var child = try makeMountedWork(title: "CHILD FOLDER", path: "child")
        child.isSourceDirectory = true
        let audio = try makeMountedWork(title: "AUDIO HERE", path: "/")
        let moon = ExternalPresentationProvider(child: child, audio: audio)
        let latest = try makeMountedWork(title: "LATEST WORK", path: "latest",
                                         descriptor: ExternalPresentationProvider.defaultDescriptor)
        let defaultProvider = ExternalPresentationProvider(child: latest, audio: nil,
                                                           descriptor: ExternalPresentationProvider.defaultDescriptor)
        let registry = ExternalSourceRegistry(settings: settings)
        registry.register(moon)
        registry.register(defaultProvider)
        let blocklist = BlocklistStore(defaults: defaults)
        let panel = FloatingPanelCoordinator()
        let content = NavigationStack {
            ExternalSourcesView()
                .environment(registry)
                .environment(settings)
                .environment(blocklist)
                .environment(panel)
        }
        for _ in 1...2 {
            try await withWindow(content, size: CGSize(width: 390, height: 844)) { _, window in
                _ = try await capture(window, containing: ["LATESTWORK"])
                XCTAssertTrue(settings.isEnabled, "进入页面即激活外源浏览")
                XCTAssertEqual(settings.selectedProviderID, ExternalSourceID.defaultProviderID,
                               "再次进入不能恢复上一次留在 Moon 的选择")
                let initialCalls = await defaultProvider.browseCalls
                XCTAssertEqual(initialCalls, 1, "首次加载一次，重开复用已有列表缓存不重复请求")
                XCTAssertFalse(descendants(in: window).contains { $0 is UISwitch }, "页面不再显示总开关")

            }
            XCTAssertTrue(settings.isEnabled, "退出页面不能禁用正在播放的来源")
            settings.setSelectedProviderID(ExternalSourceID.alistMoon)
        }

        // 直接驱动生产 VM 后观察同一个生产页面，不把 hosted XCTest 当作触控测试。
        let vm = ExternalSourcesViewModel(registry: registry, settings: settings,
                                          initialProviderID: ExternalSourceID.defaultProviderID)
        let drivenContent = NavigationStack {
            ExternalSourcesView(viewModel: vm)
                .environment(registry)
                .environment(settings)
                .environment(blocklist)
                .environment(panel)
        }
        .environment(\.timeZone, try XCTUnwrap(TimeZone(secondsFromGMT: 8 * 3600)))
        try await withWindow(drivenContent, size: CGSize(width: 390, height: 844)) { _, window in
            _ = try await capture(window, containing: ["LATESTWORK"])
            await vm.selectProvider(ExternalSourceID.alistMoon)
            let snapshot = try await capture(window, containing: ["CHILDFOLDER"], diagnostics: {
                await moon.requestDescription()
            })
            XCTAssertEqual(settings.selectedProviderID, ExternalSourceID.alistMoon)
            XCTAssertEqual(vm.works.map(\.title), ["CHILD FOLDER"])
            XCTAssertEqual(vm.currentDirectoryWork?.title, "AUDIO HERE", "实际根文件仍保留在生产 VM")
            XCTAssertNil(vm.visibleDirectoryWork)
            XCTAssertFalse(snapshot.text.contains("AUDIOHERE"), "根层不得绘制直属文件入口")
            XCTAssertFalse(snapshot.text.contains("60"), "单页不得绘制默认的 60 / 页分页控件")
            XCTAssertFalse(snapshot.text.contains("ROOT"), "根层不得重复绘制路径标题")
            attach(snapshot.image, name: "external-root-folders-only-vm-driven")

            var updatedChild = child
            updatedChild.externalMetadata = ExternalWorkMetadata(sourceModifiedAt: try sourceModificationFixtureDate())
            await moon.setChild(updatedChild)
            await vm.refresh()
            let modifiedSnapshot = try await capture(window, containing: ["CHILDFOLDER", "202609251904"])
            attach(modifiedSnapshot.image, name: "external-root-folder-modification-time")
        }
    }

    func testDirectoryRootVisibilityDoesNotDeleteFilesOrMisreportEmptyResults() async throws {
        let suite = "ExternalSourcePresentationTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = ExternalSourcesSettings(defaults: defaults)
        settings.setEnabled(true)
        settings.setSelectedProviderID(ExternalSourceID.alistMoon)
        let audio = try makeMountedWork(title: "ROOT FILES", path: "/")
        let provider = ExternalPresentationProvider(child: nil, audio: audio)
        let registry = ExternalSourceRegistry(settings: settings)
        registry.register(provider)
        let vm = ExternalSourcesViewModel(registry: registry, settings: settings)
        await vm.loadInitialContent()
        XCTAssertTrue(vm.isDirectoryRoot)
        XCTAssertTrue(vm.works.isEmpty)
        XCTAssertNil(vm.visibleDirectoryWork, "只有根文件时也按本轮要求显示无文件夹状态")
        XCTAssertNotNil(vm.currentDirectoryWork, "仅隐藏入口，不能删掉来源真实文件")
        XCTAssertNil(vm.error)
    }

    func testExternalFolderModificationTimeUsesLocalDateAndNeverAppearsForMissingOrPrimaryData() async throws {
        let date = try sourceModificationFixtureDate()
        let east = try XCTUnwrap(TimeZone(secondsFromGMT: 8 * 3600))
        let west = try XCTUnwrap(TimeZone(secondsFromGMT: -12 * 3600))
        let cases: [(name: String, external: Bool, date: Date?, zone: TimeZone, expected: String?)] = [
            ("external-east", true, date, east, "202609251904"),
            ("external-west", true, date, west, "202609242304"),
            ("external-missing", true, nil, east, nil),
            ("primary", false, date, east, nil)
        ]
        for item in cases {
            let folder = try TrackNode(type: .folder, title: "MODIFIED FOLDER", hash: "modified-folder",
                                       children: [], sourceModifiedAt: item.date)
            let content = ScrollView {
                FileBrowserView(nodes: [folder], isExternalSource: item.external)
            }
            .environment(\.timeZone, item.zone)
            .background(Color.white)
            .ignoresSafeArea()
            try await withWindow(content, size: CGSize(width: 390, height: 280)) { _, window in
                let required = ["MODIFIEDFOLDER"] + (item.expected.map { [$0] } ?? [])
                let snapshot = try await capture(window, containing: required)
                if item.expected == nil {
                    XCTAssertFalse(snapshot.text.contains("2026"), "缺省时间和主站目录不得借用或伪造外源修改日期")
                }
                attach(snapshot.image, name: "folder-modification-\(item.name)")
            }
        }
    }

    func testAccessRestrictionPresentationUsesTypedFailureAndClearsItsLinkOnNextFailure() async throws {
        let suite = "ExternalSourcePresentationTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = ExternalSourcesSettings(defaults: defaults)
        settings.setEnabled(true)
        settings.setSelectedProviderID(ExternalSourceID.alistMoon)
        let sourceURL = try XCTUnwrap(URL(string: "https://asmrmoon.com/English/AngelikaRouge"))
        let registry = ExternalSourceRegistry(settings: settings)
        registry.register(ExternalPresentationProvider(child: nil, audio: nil,
            failure: .accessRestricted(requirement: .membership, sourcePageURL: sourceURL)))
        let vm = ExternalSourcesViewModel(registry: registry, settings: settings)
        await vm.loadInitialContent()
        XCTAssertEqual(vm.errorTitle, "需要会员权限")
        XCTAssertEqual(vm.errorSourcePageURL, sourceURL)
        XCTAssertNotNil(vm.error)

        registry.register(ExternalPresentationProvider(child: nil, audio: nil,
            failure: .remoteApplicationError(code: 500, message: "会员权限字段格式错误")))
        _ = await vm.retry()
        XCTAssertEqual(vm.errorTitle, "加载失败", "不能从错误字符串猜测权限状态")
        XCTAssertNil(vm.errorSourcePageURL, "下一次失败不得残留旧会员链接")
        XCTAssertTrue(vm.error?.contains("会员权限字段格式错误") == true)
    }

    func testCurrentDirectoryRendersWhiteOnSolidCrimsonAndHasNoSeparateBackArrow() async throws {
        let file = try TrackNode(type: .text, title: "VISIBLE FILE.txt", hash: "color-file")
        let folder = try TrackNode(type: .folder, title: "CURRENT", hash: "color-folder", children: [file])
        let variants: [(String, AnyView)] = [
            ("external-browser", AnyView(ExternalDirectoryBreadcrumb(path: ["CURRENT"]) { _ in
                XCTFail("纯渲染回归不应触发导航")
            })),
            ("external-files", AnyView(FileBrowserView(nodes: [folder], initialPath: [0], isExternalSource: true))),
            ("primary-files", AnyView(FileBrowserView(nodes: [folder], initialPath: [0])))
        ]
        for (name, view) in variants {
            let content = ScrollView { view }
                .background(Color.black)
                .ignoresSafeArea()
            try await withWindow(content, size: CGSize(width: 320, height: 200), style: .dark) { _, window in
                let snapshot = try await capture(window, containing: ["ROOT", "CURRENT"])
                let colors = try breadcrumbColors(in: snapshot.image)
                XCTAssertEqual(colors.redRuns, 1, "左侧不得另有红色返回箭头")
                XCTAssertGreaterThan(colors.crimsonPixels, 500, "当前项必须实心 #be4041，不能是 disabled 混色")
                XCTAssertGreaterThan(colors.whitePixels, 20, "当前目录文字必须纯白")
                attach(snapshot.image, name: "\(name)-current-directory-colors")
            }
        }
    }

    func testExplicitEmptySearchLoadsContentEvenInExistingBrowseMode() async throws {
        let suite = "ExternalSourcePresentationTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = ExternalSourcesSettings(defaults: defaults)
        settings.setEnabled(true)
        settings.setSelectedProviderID(ExternalSourceID.alistMoon)
        var child = try makeMountedWork(title: "CHILD FOLDER", path: "child")
        child.isSourceDirectory = true
        let audio = try makeMountedWork(title: "AUDIO HERE", path: "/")
        let provider = ExternalPresentationProvider(child: child, audio: audio)
        let registry = ExternalSourceRegistry(settings: settings)
        registry.register(provider)
        let vm = ExternalSourcesViewModel(registry: registry, settings: settings)

        for expectedCalls in 1...2 {
            vm.cancelPendingNavigation()
            await vm.submit(keyword: "")
            let calls = await provider.browseCalls
            XCTAssertEqual(calls, expectedCalls, "显式搜索不能在取消加载后因关键词未变而停住")
            XCTAssertEqual(vm.works.map(\.title), ["CHILD FOLDER"])
            XCTAssertFalse(vm.isLoading)
            XCTAssertNil(vm.error)
        }
    }

    func testBeginProviderSwitchSetsLoadingOrCachedContentSynchronously() async throws {
        let suite = "ExternalSourcePresentationTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = ExternalSourcesSettings(defaults: defaults)
        settings.setEnabled(true)
        settings.setSelectedProviderID(ExternalSourceID.alistMoon)
        var child = try makeMountedWork(title: "MOON WORK", path: "moon-work")
        child.isSourceDirectory = false
        var jasmrWork = try makeMountedWork(title: "JASMR WORK", path: "jasmr-work",
                                            descriptor: ExternalPresentationProvider.defaultDescriptor)
        jasmrWork.isSourceDirectory = false
        let registry = ExternalSourceRegistry(settings: settings)
        registry.register(ExternalPresentationProvider(child: child, audio: nil))
        registry.register(ExternalPresentationProvider(child: jasmrWork, audio: nil,
                                                       descriptor: ExternalPresentationProvider.defaultDescriptor))
        let vm = ExternalSourcesViewModel(registry: registry, settings: settings)

        await vm.loadInitialContent()
        XCTAssertEqual(vm.works.map(\.title), ["MOON WORK"])

        // 首次切往未缓存来源：同步置入目标来源与 loading 骨架态，不出现 works.isEmpty && !isLoading 的空状态闪帧。
        vm.beginProviderSwitch(ExternalSourceID.jasmr, keyword: "")
        XCTAssertEqual(vm.selectedProviderID, ExternalSourceID.jasmr)
        XCTAssertTrue(vm.isLoading)
        XCTAssertTrue(vm.works.isEmpty)
        XCTAssertNil(vm.error)

        await vm.selectProvider(ExternalSourceID.jasmr, keyword: "", forceReload: true)
        XCTAssertEqual(vm.works.map(\.title), ["JASMR WORK"])
        XCTAssertFalse(vm.isLoading)

        // 切回已有缓存来源：同步直接呈现缓存列表且不进入加载中。
        vm.beginProviderSwitch(ExternalSourceID.alistMoon, keyword: "")
        XCTAssertEqual(vm.selectedProviderID, ExternalSourceID.alistMoon)
        XCTAssertFalse(vm.isLoading)
        XCTAssertEqual(vm.works.map(\.title), ["MOON WORK"])
    }

    func testPlayingFileIdentitySeparatesProvidersAndExactUnicodePaths() throws {
        let work = try makeMountedWork(title: "ROOT", path: "root")
        let moon = try XCTUnwrap(work.sourceMount)
        let gay = SourceMountIdentity(providerID: ExternalSourceID.alistProvider,
            instanceID: ExternalSourceID.alistGayInstance, rawWorkKey: "root", catalogRJ: nil,
            sourcePageURL: nil, coverURL: nil)
        let nfc = try TrackNode(type: .audio, title: "SAME TITLE.mp3", hash: "root/caf\u{00E9}.mp3",
            mediaStreamUrl: "https://media.invalid/track.mp3",
            sourceTrackMount: SourceTrackMount(rawTrackKey: "root/caf\u{00E9}.mp3"))
        let nfd = try TrackNode(type: .audio, title: nfc.title, hash: "root/cafe\u{0301}.mp3",
            mediaStreamUrl: nfc.mediaStreamUrl,
            sourceTrackMount: SourceTrackMount(rawTrackKey: "root/cafe\u{0301}.mp3"))
        let playing = try XCTUnwrap(AudioTrack.external(from: nfc, work: work, mount: moon,
                                                        capabilities: .readOnlyExternal, workTitle: work.title))
        XCTAssertTrue(FilePlaybackIdentity.matches(nfc, current: playing, sourceMount: moon))
        XCTAssertFalse(FilePlaybackIdentity.matches(nfd, current: playing, sourceMount: moon),
                       "同形 Unicode 名称不能同时显示播放波形")
        XCTAssertFalse(FilePlaybackIdentity.matches(nfc, current: playing, sourceMount: gay),
                       "不同来源的同一路径不能共享播放高亮")
        XCTAssertFalse(FilePlaybackIdentity.matches(nfc, current: playing), "缺少作品挂载身份时不得按标题猜测")

        let unmounted = try TrackNode(type: .audio, title: playing.title, hash: nil)
        XCTAssertFalse(FilePlaybackIdentity.matches(unmounted, current: playing, isExternalSource: true))
    }

    func testPrimaryPlayingFileKeepsHashAndTitleRulesButNeverMatchesAnExternalRoute() throws {
        let node = try TrackNode(type: .audio, title: "Track_01.mp3", hash: "42/file")
        let primary = AudioTrack(id: "primary", title: "Other title", streamUrl: nil, hash: "42/file", mediaRoute: .asmrOne)
        XCTAssertTrue(FilePlaybackIdentity.matches(node, current: primary))
        let titleOnly = try TrackNode(type: .audio, title: "Track_01.mp3", hash: nil)
        let primaryTitle = AudioTrack(id: "primary-title", title: "track-01.flac", streamUrl: nil, mediaRoute: .asmrOne)
        XCTAssertTrue(FilePlaybackIdentity.matches(titleOnly, current: primaryTitle))
        XCTAssertFalse(FilePlaybackIdentity.matches(titleOnly, current: primaryTitle, isExternalSource: true))

        let work = try makeMountedWork(title: "ROOT", path: "root")
        let mount = try XCTUnwrap(work.sourceMount)
        let externalNode = try TrackNode(type: .audio, title: node.title, hash: node.hash,
            mediaStreamUrl: "https://media.invalid/track.mp3", sourceTrackMount: SourceTrackMount(rawTrackKey: "42/file"))
        let external = try XCTUnwrap(AudioTrack.external(from: externalNode, work: work, mount: mount,
                                                        capabilities: .readOnlyExternal, workTitle: work.title))
        XCTAssertFalse(FilePlaybackIdentity.matches(node, current: external))
        XCTAssertFalse(FilePlaybackIdentity.matches(externalNode, current: primary, sourceMount: mount))
    }

    func testFlatExternalFilesHideRootWhilePrimaryFilesRetainIt() async throws {
        let file = try TrackNode(type: .text, title: "VISIBLE FILE.txt", hash: "visible-file")
        for external in [false, true] {
            let content = ScrollView {
                FileBrowserView(nodes: [file], isExternalSource: external)
            }
            .background(Color.white)
            .ignoresSafeArea()
            try await withWindow(content, size: CGSize(width: 320, height: 480)) { _, window in
                let snapshot = try await capture(window, containing: ["VISIBLEFILE"])
                XCTAssertEqual(snapshot.text.contains("ROOT"), !external,
                               "隐藏扁平外源路径不能改变主站文件浏览器")
                attach(snapshot.image, name: external ? "external-flat-files" : "primary-flat-files-root")
            }
        }
    }

    func testLongBreadcrumbNamesTruncateCleanlyWhileKeepingAncestorsVisible() async throws {
        let file = try TrackNode(type: .text, title: "VISIBLE FILE.txt", hash: "long-path-file")
        let longName = "BEGIN ALPHA ALPHA ALPHA ALPHA UNIQUE MIDDLE OMEGA OMEGA OMEGA OMEGA FINISH"
        let nested = try TrackNode(type: .folder, title: longName, hash: "long-folder", children: [file])
        let parent = try TrackNode(type: .folder, title: "PARENT", hash: "parent-folder", children: [nested])
        let content = ScrollView {
            FileBrowserView(nodes: [parent], initialPath: [0, 0], isExternalSource: true)
        }
        .environment(\.dynamicTypeSize, .large)
        .background(Color.black)
        .ignoresSafeArea()
        try await withWindow(content, size: CGSize(width: 390, height: 480), style: .dark) { _, window in
            let snapshot = try await capture(window, containing: ["ROOT", "PARENT", "BEGIN", "VISIBLEFILE"])
            XCTAssertTrue(snapshot.text.contains("FINISH"), "末级长文件夹采用中间省略，应保留尾部关键字：\(snapshot.text)")
            let breadcrumbScroll = try XCTUnwrap(scrollViews(in: window).first { $0.bounds.height <= 45 })
            XCTAssertLessThanOrEqual(breadcrumbScroll.bounds.height, 45, "面包屑应保持紧凑单行")
            attach(snapshot.image, name: "external-breadcrumb-truncated")
        }
    }

    func testFileBrowserHidesSubtitleRowsWhenEnabledWithoutBreakingAudioRows() async throws {
        let audio1 = try TrackNode(type: .audio, title: "Track1.mp3", hash: "1/1", duration: 60)
        let sub1 = try TrackNode(type: .text, title: "Track1.vtt", hash: "1/2")
        let audio2 = try TrackNode(type: .audio, title: "Track2.mp3", hash: "1/3", duration: 90)
        let content = ScrollView {
            FileBrowserView(nodes: [audio1, sub1, audio2], hidesSubtitles: true)
        }
        .background(Color.black)
        .ignoresSafeArea()
        try await withWindow(content, size: CGSize(width: 360, height: 420), style: .dark) { _, window in
            let snapshot = try await capture(window, containing: ["TRACK1", "TRACK2"])
            XCTAssertFalse(snapshot.text.contains("VTT"), "开启隐藏详情字幕后不得渲染字幕行：\(snapshot.text)")
        }
    }

    private func sourceModificationFixtureDate() throws -> Date {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return try XCTUnwrap(formatter.date(from: "2026-09-25T11:04:54.762Z"))
    }

    private func makeMountedWork(title: String, path: String,
                                 descriptor: ExternalSourceDescriptor = ExternalPresentationProvider.moonDescriptor) throws -> Work {
        try Work(id: 0, title: title, sourceMount: SourceMountIdentity(
            providerID: descriptor.providerID,
            instanceID: descriptor.instanceID,
            rawWorkKey: path,
            catalogRJ: nil,
            sourcePageURL: nil,
            coverURL: nil,
            displayTitle: title,
            sourceBadge: descriptor.badgeName))
    }

    /// 页面 task 依赖真实出现；绘制成功不代表导航控制器已结束出现过渡。
    private func withWindow<Content: View, Output>(_ content: Content, size: CGSize,
        style: UIUserInterfaceStyle = .light,
        body: (PresentationHostingController<Content>, UIWindow) async throws -> Output) async throws -> Output {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive })
        let previousKeyWindow = scene.windows.first { $0.isKeyWindow }
        let root = PresentationHostingController(rootView: content)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(origin: .zero, size: size)
        window.overrideUserInterfaceStyle = style
        window.rootViewController = root
        window.makeKeyAndVisible()
        root.view.frame = window.bounds
        root.view.backgroundColor = .white
        root.view.setNeedsLayout()
        root.view.layoutIfNeeded()
        do {
            try await waitUntil("测试页面未完成 viewDidAppear") { root.didAppear && root.view.window === window }
            let output = try await body(root, window)
            try await closeWindow(root, window: window, previousKeyWindow: previousKeyWindow)
            return output
        } catch {
            if window.rootViewController != nil {
                try await closeWindow(root, window: window, previousKeyWindow: previousKeyWindow)
            }
            throw error
        }
    }

    private func closeWindow<Content: View>(_ root: PresentationHostingController<Content>,
                                           window: UIWindow, previousKeyWindow: UIWindow?) async throws {
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previousKeyWindow?.makeKey()
        }
        root.view.endEditing(true)
        if root.presentedViewController != nil {
            await withCheckedContinuation { continuation in
                root.dismiss(animated: false) { continuation.resume() }
            }
        }
        if root.didAppear && !root.didDisappear {
            // 测试负责移除根控制器；隐藏窗口不保证派发退出回调，需先显式完成配对。
            root.beginAppearanceTransition(false, animated: false)
            root.endAppearanceTransition()
        }
    }

    private func waitUntil(_ message: String, condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        guard condition() else {
            XCTFail(message)
            throw PresentationFailure.conditionNotMet(message)
        }
    }

    private func capture(_ window: UIWindow, containing required: [String],
                         diagnostics: (() async -> String)? = nil) async throws -> RenderedText {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        var lastText = ""
        var lastImage: UIImage?
        while ContinuousClock.now < deadline {
            let image = try await render(window)
            lastImage = image
            let data = try XCTUnwrap(image.pngData())
            // Vision 是同步 CPU 工作，不能挡住正在响应开关的 SwiftUI 主线程。
            lastText = try await Task.detached(priority: .userInitiated) {
                try Self.recognizedText(in: data)
            }.value
            if required.allSatisfy({ lastText.contains($0) }) {
                if let diagnostics { attach(await diagnostics(), name: "external-page-provider-state") }
                return RenderedText(image: image, text: lastText)
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        if let lastImage { attach(lastImage, name: "external-page-last-failed-frame") }
        let state = "\(windowDescription(window))\n\(await diagnostics?() ?? "")"
        attach(state, name: "external-page-failure-state")
        print("ExternalSourcePresentation failure: \(state)")
        XCTFail("原生页面未绘制预期内容 \(required)，实际识别：\(lastText)")
        throw PresentationFailure.missingContent
    }

    private nonisolated static func recognizedText(in data: Data) throws -> String {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["en-US"]
        request.usesLanguageCorrection = false
        try VNImageRequestHandler(data: data, options: [:]).perform([request])
        let lines = (request.results ?? []).sorted {
            let firstRow = Int(($0.boundingBox.midY * 100).rounded())
            let secondRow = Int(($1.boundingBox.midY * 100).rounded())
            return firstRow == secondRow ? $0.boundingBox.minX < $1.boundingBox.minX : firstRow > secondRow
        }.compactMap { $0.topCandidates(1).first?.string }
        return lines.joined().uppercased().filter { $0.isLetter || $0.isNumber }
    }

    private func windowDescription(_ window: UIWindow) -> String {
        let scrollState = scrollViews(in: window).map {
            "scroll frame=\($0.convert($0.bounds, to: window)), contentSize=\($0.contentSize), offset=\($0.contentOffset)"
        }.joined(separator: "\n")
        return "window frame=\(window.frame), bounds=\(window.bounds), key=\(window.isKeyWindow), hidden=\(window.isHidden)\n\(scrollState)"
    }

    private func scrollViews(in view: UIView) -> [UIScrollView] {
        let current = (view as? UIScrollView).map { [$0] } ?? []
        return current + view.subviews.flatMap { scrollViews(in: $0) }
    }

    private func descendants(in view: UIView) -> [UIView] {
        view.subviews.flatMap { [$0] + descendants(in: $0) }
    }

    private func breadcrumbColors(in image: UIImage) throws -> (redRuns: Int, crimsonPixels: Int, whitePixels: Int) {
        let source = try XCTUnwrap(image.cgImage)
        var pixels = [UInt8](repeating: 0, count: source.width * source.height * 4)
        try pixels.withUnsafeMutableBytes { bytes in
            let context = try XCTUnwrap(CGContext(data: bytes.baseAddress, width: source.width, height: source.height,
                bitsPerComponent: 8, bytesPerRow: source.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue))
            context.draw(source, in: CGRect(x: 0, y: 0, width: source.width, height: source.height))
        }
        var redColumns = Set<Int>()
        var crimsonPixels = 0
        var minX = source.width, maxX = -1, minY = source.height, maxY = -1
        for y in 0..<source.height {
            for x in 0..<source.width {
                let offset = (y * source.width + x) * 4
                let r = Int(pixels[offset]), g = Int(pixels[offset + 1]), b = Int(pixels[offset + 2])
                if r > g + 40, r > b + 40 { redColumns.insert(x) }
                if abs(r - 190) <= 2, abs(g - 64) <= 2, abs(b - 65) <= 2 {
                    crimsonPixels += 1
                    minX = min(minX, x); maxX = max(maxX, x)
                    minY = min(minY, y); maxY = max(maxY, y)
                }
            }
        }
        var whitePixels = 0
        if minX <= maxX, minY <= maxY {
            for y in minY...maxY {
                for x in minX...maxX {
                    let offset = (y * source.width + x) * 4
                    if pixels[offset] >= 250, pixels[offset + 1] >= 250, pixels[offset + 2] >= 250 { whitePixels += 1 }
                }
            }
        }
        let redRuns = redColumns.filter { !redColumns.contains($0 - 1) }.count
        return (redRuns, crimsonPixels, whitePixels)
    }

    private func render(_ window: UIWindow) async throws -> UIImage {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 3
        while ContinuousClock.now < deadline {
            window.layoutIfNeeded()
            var complete = false
            let image = UIGraphicsImageRenderer(bounds: window.bounds, format: format).image { _ in
                complete = window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
            }
            if complete { return image }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("原生页面没有完成绘制")
        throw PresentationFailure.incompleteFrame
    }

    private func attach(_ image: UIImage, name: String) {
        let attachment = XCTAttachment(image: image)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func attach(_ text: String, name: String) {
        let attachment = XCTAttachment(string: text)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private struct RenderedText {
        let image: UIImage
        let text: String
    }

    private enum PresentationFailure: Error {
        case missingContent, incompleteFrame
        case conditionNotMet(String)
    }
}

@MainActor
private final class PresentationHostingController<Content: View>: UIHostingController<Content> {
    private(set) var didAppear = false
    private(set) var didDisappear = false

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        didAppear = true
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        didDisappear = true
    }
}

private actor ExternalPresentationProvider: ExternalSourceProvider {
    nonisolated static let moonDescriptor = ExternalSourceDescriptor(
        providerID: ExternalSourceID.alistProvider,
        instanceID: ExternalSourceID.alistMoonInstance,
        displayName: "Asmrmoon", badgeName: "Moon",
        baseURL: URL(string: "https://presentation.invalid")!,
        capabilities: .readOnlyExternal)
    nonisolated static let defaultDescriptor = ExternalSourceDescriptor(
        providerID: ExternalSourceID.jasmrProvider, instanceID: ExternalSourceID.jasmrInstance,
        displayName: "JASMR", badgeName: "JASMR", baseURL: URL(string: "https://jasmr-presentation.invalid")!,
        capabilities: .readOnlyExternal)
    nonisolated let descriptor: ExternalSourceDescriptor
    private var child: Work?
    private let audio: Work?
    private let failure: ExternalSourceError?
    private(set) var browseCalls = 0
    private var requests: [String] = []

    init(child: Work?, audio: Work?, descriptor: ExternalSourceDescriptor = ExternalPresentationProvider.moonDescriptor,
         failure: ExternalSourceError? = nil) {
        self.child = child
        self.audio = audio
        self.descriptor = descriptor
        self.failure = failure
    }

    func setChild(_ child: Work?) { self.child = child }

    func browse(page: Int, pageSize: Int) async throws -> ExternalSourcePage<Work> {
        browseCalls += 1
        requests.append("browse page=\(page), pageSize=\(pageSize), child=\(child?.title ?? "-"), audio=\(audio?.title ?? "-")")
        if let failure { throw failure }
        let items = child.map { [$0] } ?? []
        return ExternalSourcePage(items: items, page: page, pageSize: pageSize,
                                  totalCount: items.count, currentDirectoryWork: audio)
    }

    func search(keyword: String, page: Int, pageSize: Int) async throws -> ExternalSourcePage<Work> {
        throw ExternalSourceError.unsupportedMedia
    }

    func list(_ request: ExternalSourceListRequest) async throws -> ExternalSourcePage<Work> {
        let supportsSort = request.sortOrder == .latest
            || (descriptor.identityKey == ExternalSourceID.asmrHentai && request.sortOrder == .latestRelease)
        guard request.category == nil, request.entity == nil, supportsSort else {
            throw ExternalSourceError.unsupportedFilter
        }
        return try await browse(page: request.page, pageSize: request.pageSize)
    }

    func fetchWork(ref: SourceWorkRef) async throws -> Work { throw ExternalSourceError.workNotFound }
    func fetchTracks(ref: SourceWorkRef) async throws -> [TrackNode] { throw ExternalSourceError.mediaNotFound }
    func resolveMedia(track: SourceTrackRef) async throws -> ResolvedExternalMedia { throw ExternalSourceError.mediaNotFound }

    func requestDescription() -> String {
        "browseCalls=\(browseCalls)\n" + requests.joined(separator: "\n")
    }
}
