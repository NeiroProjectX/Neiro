#if DEBUG && NEIRO_INTERACTION_HARNESS
import SwiftUI

/// Isolated synthetic records exercise the production views and their real mutations.
@MainActor
struct SubtitleLibraryInteractionFixture: View {
    @State private var library: SubtitleLibraryStore
    @State private var lyrics = LyricsStore()
    @State private var floatingPanel = FloatingPanelCoordinator()
    @State private var previewPresented = false
    private let readerAssetID: String
    private let previewNode: TrackNode
    private let mode: String

    init() {
        let arguments = ProcessInfo.processInfo.arguments
        mode = arguments.contains("--subtitle-reader") ? "reader"
            : arguments.contains("--subtitle-preview") ? "preview" : "library"
        do {
            let directory = URL.applicationSupportDirectory
                .appendingPathComponent("SubtitleUIFixtures", isDirectory: true)
                .appendingPathComponent(UUID().uuidString, isDirectory: true)
            let seeded = try SubtitleLibraryInteractionData.makeStore(
                in: directory, scrolling: arguments.contains("--subtitle-scrolling"))
            _library = State(initialValue: seeded.store)
            readerAssetID = seeded.readerAssetID
            previewNode = try JSONDecoder().decode(TrackNode.self, from: JSONSerialization.data(withJSONObject: [
                "type": "text", "title": SubtitleLibraryInteractionData.longFileName,
                "hash": "synthetic-subtitle-preview", "size": SubtitleLibraryInteractionData.diagnosticData.count
            ]))
        } catch {
            preconditionFailure("Cannot prepare the synthetic subtitle UI fixture: \(error)")
        }
    }

    var body: some View {
        NavigationStack {
            Group {
                switch mode {
                case "reader":
                    SubtitleAssetView(assetID: readerAssetID, title: SubtitleLibraryInteractionData.longFileName)
                case "preview":
                    Button("打开合成字幕预览") { previewPresented = true }
                        .accessibilityIdentifier("subtitle-ui.open-preview")
                        .sheet(isPresented: $previewPresented) {
                            FilePreviewView(node: previewNode, api: AsmrAPI(),
                                            previewData: SubtitleLibraryInteractionData.diagnosticData)
                                .accessibilityElement(children: .contain)
                                .accessibilityIdentifier("subtitle-ui.preview-content")
                        }
                default:
                    SubtitleLibraryView()
                }
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            Text("works=\(SubtitleLibraryBrowseProjection(snapshot: library.snapshot).folders.count);"
                 + "entries=\(library.snapshot.entries.count);assets=\(library.snapshot.assets.count)")
                .font(.caption2.monospaced())
                .padding(6)
                .frame(maxWidth: .infinity)
                .background(NeiroTheme.background)
                .accessibilityIdentifier("subtitle-ui.library-state")
        }
        .environment(library)
        .environment(lyrics)
        .environment(floatingPanel)
        .overlay { FloatingPanelHost().environment(floatingPanel) }
    }
}

@MainActor
private enum SubtitleLibraryInteractionData {
    static let longFileName = "01-合成字幕-" + String(repeating: "用于核对长标题与完整内容", count: 5) + ".srt"
    static let readerData = Data("""
    1
    00:00:01,000 --> 00:00:03,000
    合成字幕第一行

    2
    00:00:04,000 --> 00:00:06,000
    合成字幕第二行
    """.utf8)
    static let diagnosticData = Data(((1...240).map { index in
        "\(index)\n00:99:00,000 --> 00:99:01,000\n合成无效时间行 \(index)"
    }.joined(separator: "\n\n") + "\n\n" + String(decoding: readerData, as: UTF8.self)).utf8)

    static func makeStore(in directory: URL, scrolling: Bool) throws -> (store: SubtitleLibraryStore, readerAssetID: String) {
        let manager = FileManager.default
        for component in ["Index", "Assets", "Imports"] {
            try manager.createDirectory(at: directory.appendingPathComponent(component), withIntermediateDirectories: true)
        }
        let packageID = SubtitleContentHash.identity(["subtitle-ui-package"])
        let works = [
            SubtitleWorkReference(workID: 810001, sourceID: "RJ00810001",
                title: "合成作品甲 " + String(repeating: "超长作品标题应保持单行", count: 8)),
            SubtitleWorkReference(workID: 810002, sourceID: "RJ00810002", title: "合成作品乙")
        ]
        var snapshot = SubtitleLibrarySnapshot(
            packages: [.init(id: packageID, fileName: "合成字幕合集.zip",
                             importedAt: Date(timeIntervalSince1970: 1_700_000_000), byteCount: 128)],
            verifiedWorks: works)
        var firstAssetID = ""
        for (workIndex, work) in works.enumerated() {
            let sourceID = work.sourceID!
            let groupID = SubtitleContentHash.identity([packageID, sourceID])
            snapshot.groups.append(.init(id: groupID, packageID: packageID, scopePath: sourceID,
                detectedSourceID: sourceID, recognitionIssue: nil, resolvedWork: work))
            let fileCount = scrolling && workIndex == 0 ? 12 : 2
            for fileIndex in 0..<fileCount {
                let isReader = workIndex == 0 && fileIndex == 0
                let name = isReader ? longFileName : "\(fileIndex + 1)-合成字幕\(workIndex).lrc"
                let bytes = isReader ? readerData : Data("[00:01.00]合成作品\(workIndex)字幕\(fileIndex)\n".utf8)
                let assetID = SubtitleContentHash.string(bytes)
                let format = isReader ? "srt" : "lrc"
                let storage = "Assets/\(assetID).\(format)"
                try bytes.write(to: directory.appendingPathComponent(storage), options: .atomic)
                snapshot.assets.append(.init(id: assetID, relativeStoragePath: storage,
                    byteCount: Int64(bytes.count), format: format, isSynchronized: true))
                snapshot.entries.append(.init(id: SubtitleLibraryEntry.stableID(
                    packageID: packageID, originalPath: "\(sourceID)/\(name)"),
                    packageID: packageID, groupID: groupID, assetID: assetID,
                    originalPath: "\(sourceID)/\(name)", relativeTrackPath: name))
                if isReader { firstAssetID = assetID }
            }
        }
        try JSONEncoder().encode(snapshot).write(to: directory.appendingPathComponent("Index/library.json"), options: .atomic)
        let store = SubtitleLibraryStore(directory: directory)
        let expectedCount = scrolling ? 14 : 4
        guard store.error == nil, store.snapshot.entries.count == expectedCount else {
            throw SubtitleLibraryError.invalid(store.error ?? "Synthetic fixture did not load all \(expectedCount) subtitles.")
        }
        return (store, firstAssetID)
    }
}
#endif
