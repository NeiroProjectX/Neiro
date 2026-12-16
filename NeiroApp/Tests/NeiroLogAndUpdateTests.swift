import XCTest
@testable import Neiro

@MainActor
final class NeiroLogAndUpdateTests: XCTestCase {

    // MARK: - 运行日志脱敏、筛选、清除与持久化

    func testLogSanitizerRedactsTokensAndCredentials() {
        let raw = "GET /me header Authorization: Bearer eyJhbGciOi.secretToken.xyz token=mySecret123 password=\"hunter2\""
        let cleaned = NeiroLogSanitizer.redact(raw)
        XCTAssertFalse(cleaned.contains("eyJhbGciOi.secretToken.xyz"))
        XCTAssertFalse(cleaned.contains("mySecret123"))
        XCTAssertFalse(cleaned.contains("hunter2"))
        XCTAssertTrue(cleaned.contains("[REDACTED]"))
    }

    func testLogCenterFiltersSearchesPersistsAndClears() async throws {
        let suiteName = "neiro.log.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("NeiroLogTests-\(UUID().uuidString)", isDirectory: true)
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: tempDir)
        }

        let center = NeiroLogCenter(defaults: defaults, directory: tempDir)
        XCTAssertFalse(center.isEntryVisible)
        XCTAssertTrue(center.toggleEntryVisibility())
        XCTAssertTrue(center.isEntryVisible)
        XCTAssertFalse(center.toggleEntryVisibility())

        center.receive(NeiroLogEntry(level: .debug, category: "Network", message: "GET /api/me 200"))
        center.receive(NeiroLogEntry(level: .warning, category: "Subtitle", message: "Fallback Shift-JIS"))
        center.receive(NeiroLogEntry(level: .error, category: "Backup", message: "SHA-256 mismatch"))
        center.flushNowForTesting()

        for _ in 0..<60 {
            let files = (try? FileManager.default.contentsOfDirectory(at: tempDir, includingPropertiesForKeys: nil)) ?? []
            if files.contains(where: { $0.pathExtension == "jsonl" }) { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }

        let counts = center.countsByFilter()
        XCTAssertEqual(counts[.all], 3)
        XCTAssertEqual(counts[.debug], 1)
        XCTAssertEqual(counts[.warning], 1)
        XCTAssertEqual(counts[.error], 1)

        XCTAssertEqual(center.filteredEntries(filter: .warning, query: "").count, 1)
        XCTAssertEqual(center.filteredEntries(filter: .all, query: "SHA-256").count, 1)

        let reloaded = NeiroLogCenter(defaults: defaults, directory: tempDir)
        await reloaded.loadFromDiskIfNeeded()
        XCTAssertEqual(reloaded.entries.count, 3)
        // 最新插入的 Backup 应排在最上方（倒序加载）。
        XCTAssertEqual(reloaded.entries.first?.category, "Backup")

        reloaded.clearAll()
        XCTAssertTrue(reloaded.entries.isEmpty)
        for _ in 0..<60 {
            let files = (try? FileManager.default.contentsOfDirectory(at: tempDir, includingPropertiesForKeys: nil)) ?? []
            if !files.contains(where: { $0.pathExtension == "jsonl" }) { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }

        let afterClear = NeiroLogCenter(defaults: defaults, directory: tempDir)
        await afterClear.loadFromDiskIfNeeded()
        XCTAssertTrue(afterClear.entries.isEmpty)
    }

    func testLogCenterCoalescesRapidDuplicateBurstAndPrunesExpiredDailyFiles() throws {
        let suiteName = "neiro.log.coalesce.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("NeiroLogCoalesce-\(UUID().uuidString)", isDirectory: true)
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: tempDir)
        }

        let center = NeiroLogCenter(defaults: defaults, directory: tempDir)
        let baseDate = Date(timeIntervalSince1970: 1_796_000_000)
        for offset in 0..<3 {
            center.receive(NeiroLogEntry(
                timestamp: baseDate.addingTimeInterval(Double(offset)),
                level: .debug,
                category: "Network",
                message: "GET /api/works HTTP 2xx",
                detail: "endpoint=primary"
            ))
        }
        center.receive(NeiroLogEntry(
            timestamp: baseDate.addingTimeInterval(4),
            level: .info,
            category: "Player",
            message: "开始播放音轨: Track01"
        ))

        XCTAssertEqual(center.entries.count, 2)
        XCTAssertEqual(center.entries.first?.category, "Player")
        XCTAssertEqual(center.entries.last?.repeatCount, 3)
        let exported = NeiroLogCenter.formattedText(for: center.entries)
        XCTAssertTrue(exported.contains("[x3]"))

        // 验证按天日志文件超过保留天数时自动清理。
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let oldFile = tempDir.appendingPathComponent("neiro-log-2026-11-20.ndjson")
        let recentFile = tempDir.appendingPathComponent("neiro-log-2026-12-04.ndjson")
        let todayFile = tempDir.appendingPathComponent("neiro-log-2026-12-05.ndjson")
        try Data("{}".utf8).write(to: oldFile)
        try Data("{}".utf8).write(to: recentFile)
        try Data("{}".utf8).write(to: todayFile)

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 8 * 3600)!
        let reference = calendar.date(from: DateComponents(year: 2026, month: 12, day: 5, hour: 12))!
        let removed = NeiroLogCenter.pruneLogFiles(in: tempDir, referenceDate: reference, maxAgeDays: 7, calendar: calendar)
        XCTAssertEqual(removed, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: oldFile.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: recentFile.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: todayFile.path))
    }

    func testUpdateServiceDefaultsToThreeDaysCycle() {
        let suiteName = "neiro.update.default.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let service = NeiroUpdateService(defaults: defaults)
        XCTAssertEqual(service.cycle, .threeDays)
        XCTAssertTrue(service.isAutoCheckEnabled)

        // 选中「从不」后同步关闭自动检测；切回周期时自动恢复开启。
        service.cycle = .never
        XCTAssertFalse(service.isAutoCheckEnabled)
        service.cycle = .weekly
        XCTAssertTrue(service.isAutoCheckEnabled)

        // 自动检测周期与开关状态联动；开关关闭时周期归一为「从不」。
        defaults.set(false, forKey: "neiro.updates.autoCheckEnabled")
        defaults.set(UpdateCheckCycle.daily.rawValue, forKey: "neiro.updates.checkCycle")
        let migrated = NeiroUpdateService(defaults: defaults)
        XCTAssertEqual(migrated.cycle, .never)
        XCTAssertFalse(migrated.isAutoCheckEnabled)
    }

    func testContinueListeningSourceCodeFormattingAndHidePolicy() {
        XCTAssertEqual(ContinueListeningSection.formattedSourceCode(workID: 12345, sourceID: "rj0123456"), "RJ0123456")
        XCTAssertEqual(ContinueListeningSection.formattedSourceCode(workID: 654321, sourceID: ""), "RJ654321")
        XCTAssertFalse(ContinueListeningSection.shouldHideForActivePlayback(
            isPlaybackSessionActive: false,
            hasStartedPlaybackInScope: false
        ))
        XCTAssertTrue(ContinueListeningSection.shouldHideForActivePlayback(
            isPlaybackSessionActive: true,
            hasStartedPlaybackInScope: false
        ))
        XCTAssertTrue(ContinueListeningSection.shouldHideForActivePlayback(
            isPlaybackSessionActive: false,
            hasStartedPlaybackInScope: true
        ))
    }

    // MARK: - 语义版本号、发布说明提取与日历天周期调度

    func testSemanticVersionParsingAndComparison() {
        let v1 = NeiroSemanticVersion(parsing: "v0.8.8-1")
        let v2 = NeiroSemanticVersion(parsing: "v0.8.8-2")
        let v3 = NeiroSemanticVersion(parsing: "v1.0.0-1")
        XCTAssertNotNil(v1)
        XCTAssertNotNil(v2)
        XCTAssertNotNil(v3)
        XCTAssertTrue(v1! < v2!)
        XCTAssertTrue(v2! < v3!)
        XCTAssertNil(NeiroSemanticVersion(parsing: "v1.0.0-beta1"))
    }

    func testUpdateScheduleChecksOncePerTargetCalendarDay() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 8 * 3600)!

        let day1Morning = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 12, day: 5, hour: 8, minute: 30)))
        let day1Night = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 12, day: 5, hour: 23, minute: 50)))
        let day2Morning = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 12, day: 6, hour: 0, minute: 15)))
        let day4Morning = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 12, day: 8, hour: 9, minute: 0)))

        // 当天多次冷启动不应重复检查；跨日后第 1 次打开触发。
        XCTAssertFalse(NeiroUpdateSchedulePolicy.shouldCheckAutomatically(
            isEnabled: true, cycle: .daily, lastCheckDay: day1Morning, now: day1Night, calendar: calendar
        ))
        XCTAssertTrue(NeiroUpdateSchedulePolicy.shouldCheckAutomatically(
            isEnabled: true, cycle: .daily, lastCheckDay: day1Morning, now: day2Morning, calendar: calendar
        ))

        // 三天周期：第 2 天不检查，满第 3 个自然日首次打开才检查。
        XCTAssertFalse(NeiroUpdateSchedulePolicy.shouldCheckAutomatically(
            isEnabled: true, cycle: .threeDays, lastCheckDay: day1Morning, now: day2Morning, calendar: calendar
        ))
        XCTAssertTrue(NeiroUpdateSchedulePolicy.shouldCheckAutomatically(
            isEnabled: true, cycle: .threeDays, lastCheckDay: day1Morning, now: day4Morning, calendar: calendar
        ))

        XCTAssertFalse(NeiroUpdateSchedulePolicy.shouldCheckAutomatically(
            isEnabled: false, cycle: .daily, lastCheckDay: nil, now: day4Morning, calendar: calendar
        ))
        XCTAssertFalse(NeiroUpdateSchedulePolicy.shouldCheckAutomatically(
            isEnabled: true, cycle: .never, lastCheckDay: nil, now: day4Morning, calendar: calendar
        ))
    }

    func testReleaseNotesStripsInstallAndBuildChecksumFooters() {
        let body = """
        ### 新增功能
        - 支持运行日志查看与筛选
        - 新增应用更新周期配置

        ### 安装与许可
        - 下载 IPA 并安装

        ### 构建与校验信息
        - SHA-256: abcdef123456
        """
        let clean = NeiroReleaseNotesFormatter.extractUserFacingNotes(from: body)
        XCTAssertTrue(clean.contains("支持运行日志查看与筛选"))
        XCTAssertFalse(clean.contains("安装与许可"))
        XCTAssertFalse(clean.contains("SHA-256"))

        let sections = NeiroReleaseNotesFormatter.parseSections(from: clean)
        XCTAssertEqual(sections.count, 1)
        XCTAssertEqual(sections.first?.title, "新增功能")
        XCTAssertEqual(sections.first?.items.count, 2)
        XCTAssertEqual(sections, NeiroReleaseNotesFormatter.parseSections(from: clean))
    }

    @MainActor
    func testUpdateServiceFallsBackToAtomFeedWhenAPIHitsHTTP403RateLimit() async throws {
        let host = "update-fallback-\(UUID().uuidString).test"
        let apiURL = URL(string: "https://\(host)/repos/NeiroProjectX/Neiro/releases/latest")!
        let feedURL = URL(string: "https://\(host)/NeiroProjectX/Neiro/releases.atom")!

        let atomXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <feed xmlns="http://www.w3.org/2005/Atom">
          <entry>
            <id>tag:github.com,2008:Repository/1413175338/v0.8.9-1</id>
            <link rel="alternate" type="text/html" href="https://github.com/NeiroProjectX/Neiro/releases/tag/v0.8.9-1"/>
            <title>Neiro v0.8.9-1</title>
            <content type="html">&lt;h3&gt;新增功能&lt;/h3&gt;&lt;ul&gt;&lt;li&gt;&lt;strong&gt;本地字幕&lt;/strong&gt;：自动按需匹配&lt;/li&gt;&lt;/ul&gt;&lt;h3&gt;构建与校验信息&lt;/h3&gt;&lt;ul&gt;&lt;li&gt;SHA-256: abc&lt;/li&gt;&lt;/ul&gt;</content>
          </entry>
        </feed>
        """
        UpdateFallbackURLProtocol.register(host: host) { request in
            if request.url == apiURL {
                return (403, #"{"message":"API rate limit exceeded"}"#)
            }
            return (200, atomXML)
        }
        defer { UpdateFallbackURLProtocol.unregister(host: host) }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [UpdateFallbackURLProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        let suiteName = "neiro.update.fallback.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let service = NeiroUpdateService(defaults: defaults, session: session)
        let release = try await service.fetchLatestRelease(apiURL: apiURL, feedURL: feedURL)

        let resolved = try XCTUnwrap(release)
        XCTAssertEqual(resolved.tagName, "v0.8.9-1")
        XCTAssertEqual(resolved.version, NeiroSemanticVersion(parsing: "v0.8.9-1"))
        XCTAssertEqual(resolved.pageURL.absoluteString, "https://github.com/NeiroProjectX/Neiro/releases/tag/v0.8.9-1")
        XCTAssertTrue(resolved.releaseNotesMarkdown.contains("本地字幕：自动按需匹配"))
        XCTAssertFalse(resolved.releaseNotesMarkdown.contains("SHA-256"))
    }

    func testReleaseNotesSkipsHorizontalRulesAndDecodesAtomEntities() {
        let sections = NeiroReleaseNotesFormatter.parseSections(from: """
        ### 更新内容
        - 支持 & 展示
        ---
        ***
        - 优化交互体验
        """)
        XCTAssertEqual(sections.count, 1)
        XCTAssertEqual(sections.first?.items, ["支持 & 展示", "优化交互体验"])

        let decoded = NeiroReleaseAtomFeedParser.markdownNotes(
            fromHTML: "<h3>更新内容</h3><ul><li>UI &amp; 动效：修复 &quot;边距&quot; 与 &#39;字体&#39; 问题</li></ul>"
        )
        XCTAssertTrue(decoded.contains("UI & 动效：修复 \"边距\" 与 '字体' 问题"))

        let decodedWithAttrs = NeiroReleaseAtomFeedParser.markdownNotes(
            fromHTML: "<h2 class=\"heading\">更新内容</h2><ul><li data-id=\"1\">修复 Atom 列表解析</li></ul>"
        )
        XCTAssertTrue(decodedWithAttrs.contains("修复 Atom 列表解析"))
    }

    @MainActor
    func testUpdateServiceSnoozeAndSemanticSkipSuppression() {
        let suiteName = "neiro.update.snooze.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let service = NeiroUpdateService(defaults: defaults)
        let now = Date(timeIntervalSince1970: 1_800_000_000)

        service.snoozeRelease(tagName: "v0.9.0-1", now: now)
        let beforeExpiry = now.addingTimeInterval(4 * 3600)
        let afterExpiry = now.addingTimeInterval(8 * 3600 + 1)

        XCTAssertFalse(NeiroUpdateSchedulePolicy.shouldCheckAutomatically(
            isEnabled: true, cycle: .threeDays, lastCheckDay: now,
            snoozeUntil: service.activeSnoozeDeadline(), now: beforeExpiry
        ))
        XCTAssertTrue(NeiroUpdateSchedulePolicy.shouldCheckAutomatically(
            isEnabled: true, cycle: .threeDays, lastCheckDay: now,
            snoozeUntil: service.activeSnoozeDeadline(), now: afterExpiry
        ))

        service.skipRelease(tagName: "v0.9.0-2")
        let skippedSame = NeiroReleaseInfo(
            tagName: "v0.9.0-2",
            version: NeiroSemanticVersion(parsing: "v0.9.0-2")!,
            releaseNotesMarkdown: "",
            pageURL: URL(string: "https://github.com/NeiroProjectX/Neiro/releases")!
        )
        let skippedOlder = NeiroReleaseInfo(
            tagName: "v0.9.0-1",
            version: NeiroSemanticVersion(parsing: "v0.9.0-1")!,
            releaseNotesMarkdown: "",
            pageURL: URL(string: "https://github.com/NeiroProjectX/Neiro/releases")!
        )
        let newer = NeiroReleaseInfo(
            tagName: "v0.9.1-1",
            version: NeiroSemanticVersion(parsing: "v0.9.1-1")!,
            releaseNotesMarkdown: "",
            pageURL: URL(string: "https://github.com/NeiroProjectX/Neiro/releases")!
        )
        XCTAssertTrue(service.isReleaseSkipped(skippedSame))
        XCTAssertTrue(service.isReleaseSkipped(skippedOlder))
        XCTAssertFalse(service.isReleaseSkipped(newer))
    }
}

private final class UpdateFallbackURLProtocol: URLProtocol {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var handlers: [String: @Sendable (URLRequest) -> (Int, String)] = [:]

    static func register(host: String, handler: @escaping @Sendable (URLRequest) -> (Int, String)) {
        lock.withLock { handlers[host] = handler }
    }

    static func unregister(host: String) {
        lock.withLock { _ = handlers.removeValue(forKey: host) }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let handler = Self.lock.withLock { request.url?.host.flatMap { Self.handlers[$0] } }
        let (status, body) = handler?(request) ?? (500, "")
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
