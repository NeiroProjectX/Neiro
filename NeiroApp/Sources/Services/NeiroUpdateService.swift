import Foundation
import Observation
import SwiftUI
import UIKit

/// 自动检查更新的自然日历周期。
enum UpdateCheckCycle: String, CaseIterable, Identifiable, Sendable {
    case daily = "1d"
    case threeDays = "3d"
    case weekly = "7d"
    case never = "never"

    var id: String { rawValue }

    var intervalDays: Int? {
        switch self {
        case .daily: 1
        case .threeDays: 3
        case .weekly: 7
        case .never: nil
        }
    }

    var localizationKey: String {
        switch self {
        case .daily: "每天"
        case .threeDays: "三天"
        case .weekly: "每周"
        case .never: "从不"
        }
    }

    var title: LocalizedStringKey { LocalizedStringKey(localizationKey) }
}

/// 可比对的语义版本号（支持 `v0.8.8-2` 或 `1.3.0`）。
struct NeiroSemanticVersion: Comparable, Equatable, Sendable {
    let major: Int
    let minor: Int
    let patch: Int
    let build: Int

    init?(parsing raw: String) {
        let cleaned = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let withoutPrefix = cleaned.hasPrefix("v") ? String(cleaned.dropFirst()) : cleaned
        guard !withoutPrefix.isEmpty else { return nil }

        let hyphenParts = withoutPrefix.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        let coreParts = hyphenParts[0].split(separator: ".", omittingEmptySubsequences: false)
        guard !coreParts.isEmpty, coreParts.count <= 3 else { return nil }

        var nums: [Int] = []
        for part in coreParts {
            guard let value = Int(part), value >= 0 else { return nil }
            nums.append(value)
        }
        while nums.count < 3 { nums.append(0) }

        let parsedBuild: Int
        if hyphenParts.count == 2 {
            // 仅接受纯数字发布构建后缀，过滤 alpha/beta 等预发布标识。
            let suffix = String(hyphenParts[1])
            guard !suffix.isEmpty, suffix.allSatisfy(\.isNumber), let value = Int(suffix) else { return nil }
            parsedBuild = value
        } else {
            parsedBuild = 0
        }

        self.major = nums[0]
        self.minor = nums[1]
        self.patch = nums[2]
        self.build = parsedBuild
    }

    static func < (lhs: NeiroSemanticVersion, rhs: NeiroSemanticVersion) -> Bool {
        if lhs.major != rhs.major { return lhs.major < rhs.major }
        if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
        if lhs.patch != rhs.patch { return lhs.patch < rhs.patch }
        return lhs.build < rhs.build
    }
}

/// 公开仓库正式 Release 信息模型。
struct NeiroReleaseInfo: Equatable, Sendable {
    let tagName: String
    let version: NeiroSemanticVersion
    let releaseNotesMarkdown: String
    let pageURL: URL
}

/// 提纯 GitHub Release 正文，仅保留面向用户的更新要点。
enum NeiroReleaseNotesFormatter {
    struct Section: Identifiable, Equatable, Sendable {
        let id = UUID()
        let title: String?
        let items: [String]

        static func == (lhs: Section, rhs: Section) -> Bool {
            lhs.title == rhs.title && lhs.items == rhs.items
        }
    }

    private static let cutOffHeadingMarkers = [
        "### 安装与许可",
        "### 构建与校验信息",
        "## install",
        "### installation"
    ]

    static func extractUserFacingNotes(from rawBody: String) -> String {
        let normalized = rawBody.replacingOccurrences(of: "\r\n", with: "\n")
        var cutIndex = normalized.endIndex
        for marker in cutOffHeadingMarkers {
            if let range = normalized.range(of: marker, options: [.caseInsensitive]),
               range.lowerBound < cutIndex {
                cutIndex = range.lowerBound
            }
        }
        return String(normalized[..<cutIndex]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func parseSections(from notes: String) -> [Section] {
        let lines = notes.components(separatedBy: .newlines)
        var sections: [Section] = []
        var currentTitle: String? = nil
        var currentItems: [String] = []

        func flush() {
            guard currentTitle != nil || !currentItems.isEmpty else { return }
            sections.append(Section(title: currentTitle, items: currentItems))
            currentTitle = nil
            currentItems = []
        }

        for rawLine in lines {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !isHorizontalRule(line) else { continue }
            if line.hasPrefix("#") {
                flush()
                currentTitle = line.drop(while: { $0 == "#" || $0 == " " }).trimmingCharacters(in: .whitespaces)
            } else if line.hasPrefix("- ") || line.hasPrefix("* ") {
                currentItems.append(String(line.dropFirst(2)).trimmingCharacters(in: .whitespaces))
            } else {
                currentItems.append(line)
            }
        }
        flush()
        return sections
    }

    private static func isHorizontalRule(_ line: String) -> Bool {
        let compact = line.filter { !$0.isWhitespace }
        guard compact.count >= 3, let marker = compact.first,
              marker == "-" || marker == "*" || marker == "_" else {
            return false
        }
        return compact.allSatisfy { $0 == marker }
    }
}

/// 按自然日历天与推迟时间戳判定自动检查触发策略。
enum NeiroUpdateSchedulePolicy {
    static func shouldCheckAutomatically(
        isEnabled: Bool,
        cycle: UpdateCheckCycle,
        lastCheckDay: Date?,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> Bool {
        shouldCheckAutomatically(
            isEnabled: isEnabled,
            cycle: cycle,
            lastCheckDay: lastCheckDay,
            snoozeUntil: nil,
            now: now,
            calendar: calendar
        )
    }

    static func shouldCheckAutomatically(
        isEnabled: Bool,
        cycle: UpdateCheckCycle,
        lastCheckDay: Date?,
        snoozeUntil: Date?,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> Bool {
        guard isEnabled, let intervalDays = cycle.intervalDays else { return false }
        if let snoozeUntil {
            // 处于「稍后提醒」静默期时严格抑制；到期后立即放行以重新触发提醒。
            return now >= snoozeUntil
        }
        let todayStart = calendar.startOfDay(for: now)
        guard let lastCheckDay else { return true }
        let lastStart = calendar.startOfDay(for: lastCheckDay)
        let dayDiff = calendar.dateComponents([.day], from: lastStart, to: todayStart).day ?? 0
        return dayDiff >= intervalDays
    }
}

private struct GitHubLatestReleasePayload: Decodable {
    let tagName: String
    let body: String?
    let htmlUrl: String
    let draft: Bool?
    let prerelease: Bool?

    enum CodingKeys: String, CodingKey {
        case tagName = "tag_name"
        case body
        case htmlUrl = "html_url"
        case draft
        case prerelease
    }
}

/// 面向公开仓 `NeiroProjectX/Neiro` 的正式版更新检测服务。
@MainActor
@Observable
final class NeiroUpdateService {
    static let shared = NeiroUpdateService()
    static let latestReleaseEndpoint = URL(string: "https://api.github.com/repos/NeiroProjectX/Neiro/releases/latest")!
    static let latestReleasesFeedEndpoint = URL(string: "https://github.com/NeiroProjectX/Neiro/releases.atom")!
    static let defaultSnoozeDuration: TimeInterval = 8 * 3600

    private enum Keys {
        static let autoEnabled = "neiro.updates.autoCheckEnabled"
        static let cycle = "neiro.updates.checkCycle"
        static let lastCheckTimestamp = "neiro.updates.lastCheckDayTimestamp"
        static let skippedTag = "neiro.updates.skippedReleaseTag"
        static let snoozedTag = "neiro.updates.snoozedReleaseTag"
        static let snoozeUntilTimestamp = "neiro.updates.snoozeUntilTimestamp"
    }

    var isAutoCheckEnabled: Bool {
        didSet {
            defaults.set(isAutoCheckEnabled, forKey: Keys.autoEnabled)
            if isAutoCheckEnabled {
                if cycle == .never {
                    cycle = .threeDays
                }
                if lastCheckDay() == nil {
                    recordCheckDay(Date())
                }
            } else if cycle != .never {
                cycle = .never
            }
        }
    }

    var cycle: UpdateCheckCycle {
        didSet {
            defaults.set(cycle.rawValue, forKey: Keys.cycle)
            let expectedEnabled = (cycle != .never)
            if isAutoCheckEnabled != expectedEnabled {
                isAutoCheckEnabled = expectedEnabled
            }
        }
    }

    private(set) var isCheckingManually = false

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let session: URLSession
    @ObservationIgnored private var isAutoCheckInFlight = false
    @ObservationIgnored private let logger = NeiroLogger(category: "UpdateCheck")

    var currentVersionDisplay: String {
        Self.resolveInstalledVersionString()
    }

    init(defaults: UserDefaults = .standard, session: URLSession? = nil) {
        self.defaults = defaults
        let storedCycle = defaults.string(forKey: Keys.cycle).flatMap(UpdateCheckCycle.init(rawValue:)) ?? .threeDays
        let hasStoredAutoFlag = defaults.object(forKey: Keys.autoEnabled) != nil
        let storedAutoFlag = hasStoredAutoFlag ? defaults.bool(forKey: Keys.autoEnabled) : true
        if storedCycle == .never || !storedAutoFlag {
            self.cycle = .never
            self.isAutoCheckEnabled = false
        } else {
            self.cycle = storedCycle
            self.isAutoCheckEnabled = true
        }
        if let session {
            self.session = session
        } else {
            let config = URLSessionConfiguration.default
            config.timeoutIntervalForRequest = 12
            config.timeoutIntervalForResource = 20
            self.session = AppNetworkSessions.shared.make(configuration: config)
        }
    }

    /// 到达目标日历天（或「稍后提醒」8 小时到期）且激活应用时执行自动检查；跳过或推迟期内不打扰。
    func performAutomaticCheckIfDue(now: Date = Date()) async {
        guard !isAutoCheckInFlight, !isCheckingManually, !APIClient.isPureOfflineMode else { return }
        guard NeiroUpdateSchedulePolicy.shouldCheckAutomatically(
            isEnabled: isAutoCheckEnabled,
            cycle: cycle,
            lastCheckDay: lastCheckDay(),
            snoozeUntil: activeSnoozeDeadline(),
            now: now
        ) else { return }

        isAutoCheckInFlight = true
        let hadDueSnooze = activeSnoozeDeadline().map { now >= $0 } ?? false
        defer { isAutoCheckInFlight = false }

        do {
            let release = try await fetchLatestRelease()
            // 仅在网络探测实际完成并取得有效响应后消费当日配额与推迟标记，避免断网失败浪费重查窗口。
            recordCheckDay(now)
            if hadDueSnooze {
                clearSnooze()
            }
            guard let release else { return }
            guard !isReleaseSkipped(release) else {
                logger.debug("自动检查命中已跳过版本 \(release.tagName)")
                return
            }
            if isNewerReleaseAvailable(release) {
                logger.info("自动检查发现新版本 \(release.tagName)")
                presentUpdateModal(release)
            } else {
                logger.debug("自动检查完成：已是最新版本 (\(currentVersionDisplay))")
            }
        } catch is CancellationError {
            return
        } catch {
            logger.warning("自动检查更新失败", detail: error.localizedDescription)
        }
    }

    /// 由偏好设定「立即」触发：直接以底部小浮条汇报“已是最新/失败”，发现新版直接在当前页面原地弹窗。
    func checkNowFromPreferences() async {
        guard !isCheckingManually else { return }
        isCheckingManually = true
        defer { isCheckingManually = false }

        do {
            let release = try await fetchLatestRelease()
            recordCheckDay(Date())
            guard let release else {
                ClipboardFeedback.showToast(message: "当前已是最新版本")
                return
            }
            if isNewerReleaseAvailable(release) {
                logger.info("手动检查发现新版本 \(release.tagName)")
                clearSnooze()
                presentUpdateModal(release)
            } else {
                logger.info("手动检查完成：当前已是最新版本 (\(currentVersionDisplay))")
                ClipboardFeedback.showToast(message: "当前已是最新版本")
            }
        } catch {
            logger.warning("手动检查更新失败", detail: error.localizedDescription)
            ClipboardFeedback.showToast(message: "检查更新失败，请稍后重试")
        }
    }

    func skipRelease(tagName: String) {
        defaults.set(tagName, forKey: Keys.skippedTag)
        if defaults.string(forKey: Keys.snoozedTag) == tagName {
            clearSnooze()
        }
        logger.info("用户已跳过版本 \(tagName)")
    }

    func snoozeRelease(tagName: String, duration: TimeInterval = NeiroUpdateService.defaultSnoozeDuration, now: Date = Date()) {
        defaults.set(tagName, forKey: Keys.snoozedTag)
        defaults.set(now.addingTimeInterval(max(60, duration)).timeIntervalSince1970, forKey: Keys.snoozeUntilTimestamp)
        logger.info("用户选择稍后提醒版本 \(tagName)")
    }

    func isReleaseSkipped(_ release: NeiroReleaseInfo) -> Bool {
        guard let skipped = defaults.string(forKey: Keys.skippedTag), !skipped.isEmpty else { return false }
        if release.tagName == skipped { return true }
        if let skippedVersion = NeiroSemanticVersion(parsing: skipped) {
            return release.version <= skippedVersion
        }
        return false
    }

    func isNewerReleaseAvailable(_ remote: NeiroReleaseInfo) -> Bool {
        if let installed = NeiroSemanticVersion(parsing: currentVersionDisplay) {
            return remote.version > installed
        }
        // 开发测试通道（如 `v0.9.0-B`）仅比较基础 `major.minor.patch`，避免对旧正式版误报降级更新。
        guard let installedCore = Self.parseCoreVersionTuple(currentVersionDisplay) else {
            return false
        }
        let remoteCore = (remote.version.major, remote.version.minor, remote.version.patch)
        return remoteCore > installedCore
    }

    private static func parseCoreVersionTuple(_ raw: String) -> (Int, Int, Int)? {
        let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let withoutPrefix = cleaned.hasPrefix("v") ? String(cleaned.dropFirst()) : cleaned
        guard !withoutPrefix.isEmpty else { return nil }
        let core = withoutPrefix.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)[0]
        let parts = core.split(separator: ".", omittingEmptySubsequences: false)
        guard !parts.isEmpty, parts.count <= 3 else { return nil }
        var nums: [Int] = []
        for part in parts {
            guard let value = Int(part), value >= 0 else { return nil }
            nums.append(value)
        }
        while nums.count < 3 { nums.append(0) }
        return (nums[0], nums[1], nums[2])
    }

    func fetchLatestRelease(
        apiURL: URL = NeiroUpdateService.latestReleaseEndpoint,
        feedURL: URL = NeiroUpdateService.latestReleasesFeedEndpoint
    ) async throws -> NeiroReleaseInfo? {
        if APIClient.isPureOfflineMode {
            throw URLError(.notConnectedToInternet)
        }
        let networkSession = try AppNetworkSessions.shared.current(session)
        do {
            return try await fetchReleaseFromGitHubAPI(endpoint: apiURL, using: networkSession)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // api.github.com 在共享代理/移动网络下易触发 403/429（-1011），自动回退到免 API 限流的 releases.atom。
            logger.debug("GitHub API 更新检测未就绪（\(error.localizedDescription)），尝试 Atom 源兜底")
            return try await fetchReleaseFromAtomFeed(endpoint: feedURL, using: networkSession)
        }
    }

    private func fetchReleaseFromGitHubAPI(endpoint: URL, using networkSession: URLSession) async throws -> NeiroReleaseInfo? {
        var req = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
        req.httpMethod = "GET"
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        req.setValue("Neiro-iOS-UpdateCheck", forHTTPHeaderField: "User-Agent")

        let (data, response) = try await networkSession.data(for: req)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw NeiroUpdateHTTPError(statusCode: http.statusCode, url: endpoint)
        }
        let payload = try JSONDecoder().decode(GitHubLatestReleasePayload.self, from: data)
        guard payload.draft != true, payload.prerelease != true,
              let parsedVersion = NeiroSemanticVersion(parsing: payload.tagName),
              let url = URL(string: payload.htmlUrl) else {
            return nil
        }
        let notes = NeiroReleaseNotesFormatter.extractUserFacingNotes(from: payload.body ?? "")
        return NeiroReleaseInfo(
            tagName: payload.tagName,
            version: parsedVersion,
            releaseNotesMarkdown: notes,
            pageURL: url
        )
    }

    private func fetchReleaseFromAtomFeed(endpoint: URL, using networkSession: URLSession) async throws -> NeiroReleaseInfo? {
        var req = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
        req.httpMethod = "GET"
        req.setValue("application/atom+xml, application/xml;q=0.9, */*;q=0.8", forHTTPHeaderField: "Accept")
        req.setValue("Neiro-iOS-UpdateCheck", forHTTPHeaderField: "User-Agent")

        let (data, response) = try await networkSession.data(for: req)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw NeiroUpdateHTTPError(statusCode: http.statusCode, url: endpoint)
        }
        return try NeiroReleaseAtomFeedParser.parseLatestStableRelease(from: data)
    }

    private func presentUpdateModal(_ release: NeiroReleaseInfo) {
        UpdateAvailableWindowPresenter.shared.present(
            release: release,
            currentVersionDisplay: currentVersionDisplay,
            onRemindLater: { [weak self] in
                self?.snoozeRelease(tagName: release.tagName)
            },
            onOpenRelease: { [logger] url in
                logger.info("打开正式版发布页: \(url.absoluteString)")
                UIApplication.shared.open(url)
            },
            onSkipVersion: { [weak self] tag in
                self?.skipRelease(tagName: tag)
            }
        )
    }

    func activeSnoozeDeadline() -> Date? {
        let ts = defaults.double(forKey: Keys.snoozeUntilTimestamp)
        guard ts > 0 else { return nil }
        return Date(timeIntervalSince1970: ts)
    }

    private func clearSnooze() {
        defaults.removeObject(forKey: Keys.snoozedTag)
        defaults.removeObject(forKey: Keys.snoozeUntilTimestamp)
    }

    private func lastCheckDay() -> Date? {
        let ts = defaults.double(forKey: Keys.lastCheckTimestamp)
        guard ts > 0 else { return nil }
        return Date(timeIntervalSince1970: ts)
    }

    private func recordCheckDay(_ date: Date) {
        let start = Calendar.current.startOfDay(for: date)
        defaults.set(start.timeIntervalSince1970, forKey: Keys.lastCheckTimestamp)
    }

    private static func resolveInstalledVersionString() -> String {
        let info = Bundle.main.infoDictionary
        let rawLabel = (info?["NeiroReleaseLabel"] as? String)
            ?? (info?["CFBundleShortVersionString"] as? String)
            ?? "0.8.8"
        let build = (info?["CFBundleVersion"] as? String) ?? "1"
        let normalized = rawLabel.hasPrefix("v") ? rawLabel : "v\(rawLabel)"
        if normalized.contains("-") || build.isEmpty {
            return normalized
        }
        return "\(normalized)-\(build)"
    }
}

private struct NeiroUpdateHTTPError: LocalizedError, Sendable {
    let statusCode: Int
    let url: URL

    var errorDescription: String? {
        "HTTP \(statusCode) (\(url.host ?? "github.com"))"
    }
}

/// 解析 GitHub `releases.atom` 公开订阅源，用于主 API 触发限流（HTTP 403/429）时提取最新正式版。
enum NeiroReleaseAtomFeedParser {
    static func parseLatestStableRelease(from data: Data) throws -> NeiroReleaseInfo? {
        let delegate = FeedParserDelegate()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        guard parser.parse() || delegate.resolvedRelease != nil else {
            throw parser.parserError ?? URLError(.cannotParseResponse)
        }
        return delegate.resolvedRelease
    }

    static func markdownNotes(fromHTML html: String) -> String {
        let normalized = html
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "<h3\\b[^>]*>", with: "\n### ", options: [.regularExpression, .caseInsensitive])
            .replacingOccurrences(of: "</h3>", with: "\n", options: .caseInsensitive)
            .replacingOccurrences(of: "<h2\\b[^>]*>", with: "\n## ", options: [.regularExpression, .caseInsensitive])
            .replacingOccurrences(of: "</h2>", with: "\n", options: .caseInsensitive)
            .replacingOccurrences(of: "<li\\b[^>]*>", with: "- ", options: [.regularExpression, .caseInsensitive])
            .replacingOccurrences(of: "</li>", with: "\n", options: .caseInsensitive)
            .replacingOccurrences(of: "<br\\s*/?>", with: "\n", options: [.regularExpression, .caseInsensitive])
            .replacingOccurrences(of: "</p>", with: "\n", options: .caseInsensitive)
            .replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&#x27;", with: "'")
            .replacingOccurrences(of: "&amp;", with: "&")
        return NeiroReleaseNotesFormatter.extractUserFacingNotes(from: normalized)
    }

    private final class FeedParserDelegate: NSObject, XMLParserDelegate {
        var resolvedRelease: NeiroReleaseInfo?

        private var inEntry = false
        private var currentElement = ""
        private var entryID = ""
        private var entryLink = ""
        private var entryContent = ""

        func parser(_ parser: XMLParser,
                    didStartElement elementName: String,
                    namespaceURI: String?,
                    qualifiedName qName: String?,
                    attributes attributeDict: [String: String] = [:]) {
            currentElement = elementName
            if elementName == "entry" {
                inEntry = true
                entryID = ""
                entryLink = ""
                entryContent = ""
            } else if inEntry, elementName == "link",
                      let href = attributeDict["href"], !href.isEmpty {
                let rel = attributeDict["rel"]
                if rel == nil || rel == "alternate" || entryLink.isEmpty {
                    entryLink = href
                }
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            guard inEntry else { return }
            switch currentElement {
            case "id": entryID += string
            case "content": entryContent += string
            default: break
            }
        }

        func parser(_ parser: XMLParser,
                    didEndElement elementName: String,
                    namespaceURI: String?,
                    qualifiedName qName: String?) {
            if elementName == "entry", inEntry {
                inEntry = false
                if let candidate = buildRelease() {
                    resolvedRelease = candidate
                    parser.abortParsing()
                }
            }
            if currentElement == elementName {
                currentElement = ""
            }
        }

        private func buildRelease() -> NeiroReleaseInfo? {
            let trimmedLink = entryLink.trimmingCharacters(in: .whitespacesAndNewlines)
            let url = URL(string: trimmedLink)
            let tagFromLink = url?.lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let tagFromID = entryID.trimmingCharacters(in: .whitespacesAndNewlines)
                .split(separator: "/").last.map(String.init) ?? ""
            let tagName = tagFromLink.isEmpty ? tagFromID : tagFromLink
            guard !tagName.isEmpty,
                  let version = NeiroSemanticVersion(parsing: tagName),
                  let pageURL = url else {
                return nil
            }
            let notes = NeiroReleaseAtomFeedParser.markdownNotes(fromHTML: entryContent)
            return NeiroReleaseInfo(
                tagName: tagName,
                version: version,
                releaseNotesMarkdown: notes,
                pageURL: pageURL
            )
        }
    }
}
