#if DEBUG && NEIRO_INTERACTION_HARNESS
import SwiftUI
import UniformTypeIdentifiers

/// The only test seam observes the real library. Files selection and import use production code.
@MainActor
struct SubtitlePickerInteractionFixture: View {
    private let mode: String
    private let pickerOptions: SubtitleArchivePicker.Options
    @State private var library: SubtitleLibraryStore
    @State private var lyrics = LyricsStore()
    @State private var floatingPanel = FloatingPanelCoordinator()
    @State private var settingsPresented = false
    @State private var importProof = "packages=0;assets=0;entries=0;verified=0;source="

    init() {
        let prefix = "--subtitle-picker-mode="
        let selectedMode = ProcessInfo.processInfo.arguments.first(where: { $0.hasPrefix(prefix) })
            .map { String($0.dropFirst(prefix.count)) } ?? "production"
        mode = selectedMode
        switch selectedMode {
        case "production": pickerOptions = .init()
        case "A": pickerOptions = .init(contentTypes: [.item], asCopy: false)
        case "B": pickerOptions = .init(contentTypes: [.data, .zip, .archive], asCopy: false)
        case "C": pickerOptions = .init(contentTypes: [.item], asCopy: true)
        case "D": pickerOptions = .init(contentTypes: [.data, .zip, .archive], asCopy: true)
        default: preconditionFailure("Unknown subtitle picker diagnostic mode: \(selectedMode)")
        }
        let directory = URL.applicationSupportDirectory
            .appendingPathComponent("SubtitlePickerInteraction", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        _library = State(initialValue: SubtitleLibraryStore(directory: directory))
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 20) {
                Text("字幕文件选择触摸回归").font(.headline)
                Text("冷启动、无播放音轨；系统 Files 使用模拟器本地文件。")
                    .font(.caption).multilineTextAlignment(.center)
                Text(capabilities)
                    .font(.caption2)
                    .accessibilityIdentifier("subtitle-picker-capabilities")
                Text("mode=\(mode);copy=\(pickerOptions.asCopy ? 1 : 0);"
                     + "types=\(pickerOptions.contentTypes.map(\.identifier).joined(separator: ","));directoryHint=none")
                    .font(.caption2)
                    .accessibilityIdentifier("subtitle-picker-mode")
                Button("设置") { settingsPresented = true }
                    .accessibilityIdentifier("subtitle-picker-open-settings")
            }
            .padding(24)
        }
        .sheet(isPresented: $settingsPresented) {
            NavigationStack {
                SubtitleLibraryView(pickerOptions: pickerOptions)
                    .safeAreaInset(edge: .bottom, spacing: 0) { verificationStatus }
            }
            .presentationDetents([.large])
            .presentationDragIndicator(.visible)
            .overlay { FloatingPanelHost() }
            .environment(library)
            .environment(lyrics)
            .environment(floatingPanel)
        }
        .onChange(of: library.revision, initial: true) { _, _ in verifyCommittedAssets() }
    }

    private var verificationStatus: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(importProof)
                .font(.caption2.monospaced())
                .accessibilityIdentifier("subtitle-picker-import-proof")
            Text(library.error ?? "none")
                .font(.caption2)
                .accessibilityIdentifier("subtitle-picker-backend-error")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(.regularMaterial)
        .accessibilityElement(children: .contain)
    }

    private var capabilities: String {
        let sharing = Bundle.main.object(forInfoDictionaryKey: "UIFileSharingEnabled") as? Bool ?? false
        let inPlace = Bundle.main.object(forInfoDictionaryKey: "LSSupportsOpeningDocumentsInPlace") as? Bool ?? false
        return "sharing=\(sharing ? 1 : 0);inplace=\(inPlace ? 1 : 0);player=none"
    }

    private func verifyCommittedAssets() {
        let snapshot = library.snapshot
        var verified = 0
        do {
            let expectedHashes = Set([
                SubtitleContentHash.string(Data("[00:00.00]星の声\n[00:03.20]おやすみ\n".utf8)),
                SubtitleContentHash.string(Data("1\n00:00:01,000 --> 00:00:02,500\nRain\n".utf8))
            ])
            if !snapshot.assets.isEmpty, Set(snapshot.assets.map(\.id)) != expectedHashes {
                throw SubtitleLibraryError.invalid("Imported content is not the two real equivalent.zip fixture subtitles.")
            }
            for asset in snapshot.assets {
                guard case .local(_, let fileURL, _, _) = try library.assetSource(id: asset.id) else {
                    throw SubtitleLibraryError.invalid("Imported fixture did not resolve to a local asset.")
                }
                let bytes = try Data(contentsOf: fileURL)
                guard Int64(bytes.count) == asset.byteCount,
                      SubtitleContentHash.string(bytes) == asset.id,
                      asset.isSynchronized else {
                    throw SubtitleLibraryError.invalid("Imported fixture bytes or parsed subtitle did not match its index.")
                }
                verified += 1
            }
            let source = snapshot.packages.map(\.fileName).sorted().joined(separator: ",")
            importProof = "packages=\(snapshot.packages.count);assets=\(snapshot.assets.count);"
                + "entries=\(snapshot.entries.count);verified=\(verified);source=\(source)"
        } catch {
            importProof = "verification-error:\(error.localizedDescription)"
        }
    }
}
#endif
