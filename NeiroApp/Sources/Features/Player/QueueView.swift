import SwiftUI

/// 播放队列，支持点击切换、左滑或编辑删除及拖拽排序（编辑按钮与拖柄在编辑态显示）。
struct QueueView: View {
    private let player = AudioPlayerService.shared
    @Environment(\.dismiss) private var dismiss
    @Environment(\.asmrAPI) private var api
    @State private var editMode: EditMode = .inactive

    var body: some View {
        Group {
            if player.queue.isEmpty {
                EmptyStateView(
                    title: "播放队列为空",
                    systemImage: "list.bullet",
                    message: "从作品详情页添加音频到队列"
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(.top, 54)
            } else {
                queueList
            }
        }
        .background(NeiroTheme.background, ignoresSafeAreaEdges: .bottom)
        .neiroSheetHeader(
            title: NeiroLocalization.string("播放队列"),
            leading: {
                if !player.queue.isEmpty {
                    Button(NeiroLocalization.string(editMode == .active ? "完成" : "编辑")) {
                        editMode = (editMode == .active) ? .inactive : .active
                    }
                    .buttonStyle(NeiroTextActionStyle())
                }
            },
            trailing: {
                Button("完成") { dismiss() }
                    .buttonStyle(NeiroTextActionStyle())
            }
        )
        .neiroSheetSurface()
        .task {
            if player.queue.count <= 1, player.currentTrack?.workId != nil {
                await player.hydrateQueueUsingTrackSelectionPolicy(api: api)
            }
        }
    }

    private var queueEntries: [QueueEntry] {
        var counts: [String: Int] = [:]
        return player.queue.enumerated().map { index, track in
            let occurrence = counts[track.id, default: 0]
            counts[track.id] = occurrence + 1
            return QueueEntry(id: "\(track.id)#\(occurrence)", index: index, track: track)
        }
    }

    private var queueList: some View {
        List {
            ForEach(queueEntries) { entry in
                let isCurrent = entry.index == player.currentIndex
                QueueRow(
                    track: entry.track,
                    isCurrent: isCurrent,
                    onTap: { player.play(at: entry.index) }
                )
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background {
                    QueueRowSurface(
                        isCurrent: isCurrent,
                        isPlaying: isCurrent && player.isPlaying,
                        isEditing: editMode == .active
                    )
                }
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .contentShape(.dragPreview, RoundedRectangle(cornerRadius: 12, style: .continuous))
                .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
                .listRowSeparator(.hidden)
                // 编辑态的系统删除和排序控件留在卡片外。
                .listRowBackground(Color.clear)
            }
            .onMove { source, destination in
                player.moveQueue(from: source, to: destination)
            }
            .onDelete { indexSet in
                for index in indexSet.sorted(by: >) {
                    player.removeFromQueue(at: index)
                }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .scrollIndicators(.hidden)
        .contentMargins(.bottom, NeiroLayout.pageBottomSpacing, for: .scrollContent)
        .background(NeiroTheme.background, ignoresSafeAreaEdges: .bottom)
        .environment(\.editMode, $editMode)
    }
}

/// 队列条目的稳定身份，按音轨出现次序区分重复项以保证排序动画稳定。
private struct QueueEntry: Identifiable {
    let id: String
    let index: Int
    let track: AudioTrack
}

/// 队列行的玻璃底板与播放状态描边，不参与行交互。
private struct QueueRowSurface: View {
    let isCurrent: Bool
    let isPlaying: Bool
    let isEditing: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Color.clear
            .neiroGlassSurface(cornerRadius: 12, interactive: true)
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(NeiroTheme.accentCrimson.opacity(isCurrent ? 0.4 : 0), lineWidth: 1)
                    .phaseAnimator(isPlaying && !isEditing && !reduceMotion ? [0.08, 0.22] : [0.12]) { edge, opacity in
                        edge.shadow(color: NeiroTheme.accentCrimson.opacity(isCurrent ? opacity : 0), radius: 6)
                    } animation: { _ in
                        .easeInOut(duration: 1.8)
                    }
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

/// 展示曲目封面、标题与当前播放状态的队列行。
private struct QueueRow: View {
    let track: AudioTrack
    let isCurrent: Bool
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 12) {
                RemoteImage(
                    url: URL(string: track.artworkUrl ?? ""),
                    contentMode: .fill,
                    targetPointSize: CGSize(width: 156, height: 156),
                    fallbackImage: (track.mediaRoute.isExternal || track.sourceMount != nil)
                        ? ExternalFallbackArtwork.image(for: track.sourceMount)
                        : nil
                )
                .environment(\.sourceRequestContext, track.imageRequestContext)
                .frame(width: 52, height: 52)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

                VStack(alignment: .leading, spacing: 4) {
                    Text(TrackTitleFormatter.displayTitle(from: track.title))
                        .font(.subheadline.weight(isCurrent ? .bold : .medium))
                        .foregroundStyle(isCurrent ? NeiroTheme.accentText : NeiroTheme.textPrimary)
                        .lineLimit(1)

                    if let duration = track.duration, duration > 0 {
                        Text(formatDuration(duration))
                            .font(.caption2)
                            .foregroundStyle(NeiroTheme.textSecondary)
                    }
                }

                Spacer(minLength: 0)
            }
            .frame(minHeight: 60)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isCurrent ? .isSelected : [])
    }

    private func formatDuration(_ seconds: Double) -> String {
        let total = Int(seconds)
        let m = total / 60
        let s = total % 60
        return String(format: "%d:%02d", m, s)
    }
}

#Preview {
    QueueView()
}
