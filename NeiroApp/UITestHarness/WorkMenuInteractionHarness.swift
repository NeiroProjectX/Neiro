#if DEBUG && NEIRO_INTERACTION_HARNESS
import SwiftUI
import UIKit
import Observation

/// 独立测试 App 不构造 NeiroApp，其 bundle 和偏好域均与生产应用分离。
@main @MainActor
struct WorkMenuInteractionHarnessApp: App {
    private let blocklist: BlocklistStore

    init() {
        let suite = "com.neiro.interaction-harness.fixture"
        guard let defaults = UserDefaults(suiteName: suite) else { preconditionFailure("Cannot create fixture defaults") }
        defaults.removePersistentDomain(forName: suite)
        blocklist = BlocklistStore(defaults: defaults)
    }

    var body: some Scene {
        WindowGroup {
            Group {
                if ProcessInfo.processInfo.arguments.contains("--video-preview") {
                    VideoPreviewInteractionFixture()
                } else if ProcessInfo.processInfo.arguments.contains("--audio-effects") {
                    AudioEffectsInteractionFixture()
                } else if ProcessInfo.processInfo.arguments.contains("--subtitle-picker") {
                    SubtitlePickerInteractionFixture()
                } else if ProcessInfo.processInfo.arguments.contains("--subtitle-library") {
                    SubtitleLibraryInteractionFixture()
                } else {
                    WorkMenuInteractionFixture()
                }
            }
                .environment(blocklist)
                .environment(LanguagePreference.shared)
                .environment(\.locale, Locale(identifier: "zh-Hans"))
                .environment(\.dynamicTypeSize, .large)
                .preferredColorScheme(ProcessInfo.processInfo.arguments.contains("--dark") ? .dark : .light)
        }
    }
}

@MainActor
private struct WorkMenuInteractionFixture: View {
    @Environment(BlocklistStore.self) private var blocklist
    @State private var path: [Int] = []
    @State private var floatingPanel = FloatingPanelCoordinator()
    @State private var opens = 0
    @State private var actions = 0
    @State private var clipboardValue = "未读取"
    @State private var section = "works"
    @State private var probe = WorkMenuTouchProbe()
    @State private var artworkReady = false
    private let works: [Work]
    private let files: [TrackNode]
    private let tag = Tag(id: 9001, name: "交互测试标签", upvote: nil, downvote: nil, myVote: nil, voteStatus: nil)
    private let circle = Work.Circle(id: 9002, title: "交互测试社团")
    private let voiceActorName = "交互测试声优"
    private let voiceActorID = "fixture-voice-actor"

    init() {
        let circleName = "社团开头｜这是一段用于实际验证横向滚动的完整长名称｜社团结尾"
        let records: [[String: Any]] = (101...112).map { id in
            ["id": id, "title": "测试作品 \(id)｜雨后森林与海边夜色，一段用于核对完整标题预览的长名称", "source_id": "RJ\(100000 + id)",
             "name": circleName,
             "duration": 3600, "rate_average_2dp": 4.5, "age": "general"]
        }
        do {
            let decodedWorks = try JSONDecoder().decode([Work].self, from: JSONSerialization.data(withJSONObject: records))
            precondition(decodedWorks.allSatisfy { $0.circleTitle == circleName }, "Long metadata must survive production Work decoding")
            works = decodedWorks
            // 每次启动使用不同文件名，旧剪贴板内容不能使复制动作测试误通过。
            let filename = "fixture-note-\(UUID().uuidString).txt"
            let file: [String: Any] = ["type": "text", "title": filename, "hash": "fixture-note", "size": 128]
            files = try JSONDecoder().decode([TrackNode].self, from: JSONSerialization.data(withJSONObject: [file]))
        }
        catch { preconditionFailure("Invalid interaction fixture: \(error)") }
    }

    var body: some View {
        NavigationStack(path: $path) {
            VStack(spacing: 8) {
                HStack {
                    Text("打开次数：\(opens)").accessibilityIdentifier("open-count")
                    Text("动作次数：\(actions)").accessibilityIdentifier("action-count")
                }
                HStack {
                    Button("作品") { section = "works" }.accessibilityIdentifier("fixture-works")
                    Button("标题") { section = "titles" }.accessibilityIdentifier("fixture-titles")
                    Button("文件") { section = "files" }.accessibilityIdentifier("fixture-files")
                    Button("标签") { section = "tags" }.accessibilityIdentifier("fixture-tags")
                    Button("社团") { section = "circles" }.accessibilityIdentifier("fixture-circles")
                    Button("声优") { section = "voiceActors" }.accessibilityIdentifier("fixture-voice-actors")
                    Button("刷新") { section = "refresh" }.accessibilityIdentifier("fixture-refresh")
                }
                .font(.caption)
                if artworkReady {
                    Text("彩色封面已就绪").font(.caption2).accessibilityIdentifier("fixture-artwork-ready")
                }
                if section == "refresh" {
                    RefreshInteractionFixture()
                } else {
                    if section == "works" {
                        Button("读取横向滚动位置") { probe.captureMetadata() }
                            .accessibilityIdentifier("capture-metadata")
                        Text(probe.metadata).font(.caption2).lineLimit(1)
                            .accessibilityIdentifier("metadata-geometry")
                    } else if section == "files" || section == "titles" {
                        if section == "files" {
                            Text(files[0].title).font(.caption2).lineLimit(1)
                                .accessibilityIdentifier("fixture-file-expected")
                        } else {
                            Text(works[0].title).font(.caption2).lineLimit(1)
                                .accessibilityIdentifier("fixture-title-expected")
                            Text(works[0].sourceId ?? "").font(.caption2)
                                .accessibilityIdentifier("fixture-rj-expected")
                        }
                        Button("读取剪贴板") { clipboardValue = UIPasteboard.general.string ?? "空剪贴板" }
                            .accessibilityIdentifier("capture-clipboard")
                        Text(clipboardValue).font(.caption2).lineLimit(1)
                            .accessibilityIdentifier("clipboard-value")
                    } else {
                        Text("屏蔽规则：\(blocklist.rules.count)").accessibilityIdentifier("blocklist-count")
                        Text(blocklist.rules.isEmpty ? "无屏蔽规则" : blocklist.rules.map {
                            "\($0.kind.rawValue)|\($0.entityID ?? "")|\($0.displayName)"
                        }.joined(separator: ";"))
                        .font(.caption2).accessibilityIdentifier("blocklist-rules")
                    }
                    ScrollView {
                        if section == "files" {
                            FileBrowserView(nodes: files, onPlay: { _, _ in opens += 1 }, onOpenFile: { _ in opens += 1 })
                        } else if section == "titles" {
                            titleSource
                        } else if section == "tags" {
                            blockingSource(tag.name, target: .tag(tag), identifier: "fixture-tag-source")
                        } else if section == "circles" {
                            blockingSource(circle.title, target: .circle(id: circle.id, name: circle.title), identifier: "fixture-circle-source")
                        } else if section == "voiceActors" {
                            blockingSource(voiceActorName, target: .voiceActor(id: voiceActorID, name: voiceActorName), identifier: "fixture-voice-actor-source")
                        } else if artworkReady {
                            MasonryLayout(columns: 2, spacing: 12) {
                                ForEach(works) { work in
                                    WorkCard(work: work, coverURL: WorkMenuArtworkFixture.url, onTap: { opens += 1; path.append(work.id) },
                                             onContextAction: { _, action in
                                                 actions += 1
                                                 if action == .mark {
                                                     floatingPanel.present(LoginPromptFloatingCard(
                                                         onLogin: { floatingPanel.dismiss() },
                                                         onCancel: { floatingPanel.dismiss() }))
                                                 }
                                             },
                                             favouriteLabel: { work in ("收藏作品", "heart", work.id == 103) })
                                        .disabled(work.id == 102)
                                }
                            }
                            .padding(16)
                        }
                    }
                    .accessibilityIdentifier("fixture-grid")
                }
            }
            .background(WorkMenuTouchProbeAnchor(probe: probe))
            .navigationDestination(for: Int.self) { id in
                VStack {
                    Text("作品详情 \(id)").accessibilityIdentifier("fixture-detail")
                    Button("返回作品") { path.removeLast() }.accessibilityIdentifier("fixture-detail-back")
                }
            }
            .overlay { FloatingPanelHost().environment(floatingPanel) }
        }
        .task {
            await WorkMenuArtworkFixture.prepare()
            artworkReady = true
        }
    }

    private var titleSource: some View {
        Text(works[0].title)
            .font(.system(size: 17).weight(.semibold))
            .multilineTextAlignment(.leading)
            .lineSpacing(2)
            .fixedSize(horizontal: false, vertical: true)
            .neiroMenuSourceAnchor()
            .frame(maxWidth: .infinity, alignment: .leading)
            .neiroWorkTitleContextMenu(title: works[0].title, sourceID: works[0].sourceId)
            .accessibilityIdentifier("fixture-title-source")
            .padding(.horizontal, 20)
    }

    private func blockingSource(_ name: String, target: BlockTarget, identifier: String) -> some View {
        Text(name)
            .neiroMenuSourceAnchor()
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .blockContextMenu(target: target, onOpen: { opens += 1 })
            .accessibilityIdentifier(identifier)
    }
}

/// 离线封面复用生产图片缓存与解码链路。
@MainActor
private enum WorkMenuArtworkFixture {
    static let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("neiro-interaction-colour-cover.png")

    static func prepare() async {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let image = UIGraphicsImageRenderer(size: CGSize(width: 480, height: 360), format: format).image { context in
            let colors = [UIColor(red: 0.08, green: 0.42, blue: 0.58, alpha: 1).cgColor,
                          UIColor(red: 0.72, green: 0.30, blue: 0.52, alpha: 1).cgColor,
                          UIColor(red: 0.98, green: 0.73, blue: 0.32, alpha: 1).cgColor]
            guard let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors as CFArray,
                                            locations: [0, 0.55, 1]) else {
                preconditionFailure("Cannot create fixture colour gradient")
            }
            context.cgContext.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: 480, y: 360), options: [])
            UIColor.white.withAlphaComponent(0.55).setFill()
            context.cgContext.fillEllipse(in: CGRect(x: 290, y: 40, width: 115, height: 115))
            UIColor(red: 0.05, green: 0.23, blue: 0.31, alpha: 0.8).setFill()
            let land = UIBezierPath()
            land.move(to: CGPoint(x: 0, y: 290))
            land.addCurve(to: CGPoint(x: 480, y: 250), controlPoint1: CGPoint(x: 150, y: 120), controlPoint2: CGPoint(x: 330, y: 400))
            land.addLine(to: CGPoint(x: 480, y: 360))
            land.addLine(to: CGPoint(x: 0, y: 360))
            land.close()
            land.fill()
        }
        guard let data = image.pngData() else { preconditionFailure("Cannot encode fixture artwork") }
        do { try data.write(to: url, options: .atomic) }
        catch { preconditionFailure("Cannot write fixture artwork: \(error)") }
        let epoch = await ImageDiskCache.shared.currentWriteEpoch()
        await ImageDiskCache.shared.write(url, data: data, expectedEpoch: epoch)
        let cached = await ImageDiskCache.shared.read(url)
        precondition(cached == data, "Fixture artwork must be cached before production cards are displayed")
    }
}

/// 只读取真实 UIScrollView 的位置供外部触摸测试定位，不代理或注入触摸。
@MainActor @Observable
private final class WorkMenuTouchProbe {
    @ObservationIgnored weak var anchor: UIView?
    var metadata = "未读取"
    private var captureRevision = 0

    func captureMetadata() {
        guard let window = anchor?.window else { metadata = "missing-window"; return }
        let scrolls = horizontalScrolls(in: window).filter {
            !$0.isHidden && $0.alpha > 0 && $0.convert($0.bounds, to: window).intersects(window.bounds)
        }.sorted { left, right in
            let a = left.convert(left.bounds, to: window)
            let b = right.convert(right.bounds, to: window)
            return abs(a.minY - b.minY) < 1 ? a.minX < b.minX : a.minY < b.minY
        }
        guard let scroll = scrolls.first else { metadata = "missing-metadata"; return }
        let frame = scroll.convert(scroll.bounds, to: window)
        captureRevision += 1
        metadata = "\(captureRevision)|\(frame.minX)|\(frame.minY)|\(frame.width)|\(frame.height)|\(scroll.contentOffset.x)"
    }

    private func horizontalScrolls(in root: UIView) -> [UIScrollView] {
        let own = (root as? UIScrollView).map { scroll in
            scroll.contentSize.width > scroll.bounds.width + 1 ? [scroll] : []
        } ?? []
        return own + root.subviews.flatMap { horizontalScrolls(in: $0) }
    }
}

private struct WorkMenuTouchProbeAnchor: UIViewRepresentable {
    let probe: WorkMenuTouchProbe
    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        probe.anchor = view
        return view
    }
    func updateUIView(_ view: UIView, context: Context) { probe.anchor = view }
}
#endif
