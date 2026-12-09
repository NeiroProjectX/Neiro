import SwiftUI
import UIKit

enum BlockTarget {
    case work(Work)
    case tag(Tag)
    case searchTag(SearchEntity)
    case circle(id: Int?, name: String)
    case voiceActor(id: String?, name: String)

    var kind: BlockKind {
        switch self {
        case .work: return .work
        case .tag, .searchTag: return .tag
        case .circle: return .circle
        case .voiceActor: return .voiceActor
        }
    }

    var name: String {
        switch self {
        case .work(let work): return work.title
        case .tag(let tag): return tag.name
        case .searchTag(let entity): return entity.name
        case .circle(_, let name), .voiceActor(_, let name): return name
        }
    }

    @MainActor
    func block(in store: BlocklistStore) throws {
        switch self {
        case .work(let work): try store.blockWork(work)
        case .tag(let tag): try store.blockTag(tag)
        case .searchTag(let entity): try store.blockTag(entity)
        case .circle(let id, let name): try store.blockCircle(id: id, name: name)
        case .voiceActor(let id, let name): try store.blockVoiceActor(id: id, name: name)
        }
    }
}

/// 已有上下文菜单复用此按钮；错误由仍在屏幕上的宿主负责呈现。
struct BlockActionMenu: View {
    @Environment(BlocklistStore.self) private var blocklist
    let target: BlockTarget
    let onError: (String) -> Void

    var body: some View {
        // 插值参数本身也要译好：`displayName` 是中文原文，直接插进去会得到 "Block 标签"。
        NeiroMenuButton("屏蔽\(target.kind.localizedDisplayName)", systemImage: "eye.slash", centersLabel: true) {
            do {
                try target.block(in: blocklist)
                UINotificationFeedbackGenerator().notificationOccurred(.success)
            } catch {
                onError(NetworkErrorText.message(for: error, fallback: "本地数据读写失败，请重试"))
            }
        }
    }
}

private struct BlockContextMenuModifier: ViewModifier {
    let target: BlockTarget
    let onOpen: (() -> Void)?
    @State private var errorMessage: String?

    private var copyButton: some View {
        NeiroMenuButton("复制文字", systemImage: "doc.on.doc", centersLabel: true) {
            ClipboardFeedback.copy(target.name, message: "已复制")
        }
    }

    func body(content: Content) -> some View {
        content
            .neiroCompactContextMenu(onOpen: onOpen, appearance: .compactActions) {
                copyButton
                Divider()
                BlockActionMenu(target: target) { errorMessage = $0 }
            } preview: {
                NeiroMenuNamePreview(target.name)
            }
            .accessibilityActions {
                copyButton
                BlockActionMenu(target: target) { errorMessage = $0 }
            }
            .floatingConfirmation(
                "无法修改屏蔽规则",
                isPresented: Binding(
                    get: { errorMessage != nil },
                    set: { if !$0 { errorMessage = nil } }
                ),
                message: errorMessage ?? "",
                confirmTitle: "好",
                cancelTitle: ""
            ) {}
    }
}

extension View {
    @ViewBuilder
    func blockContextMenu(target: BlockTarget?, onOpen: (() -> Void)? = nil) -> some View {
        if let target {
            modifier(BlockContextMenuModifier(target: target, onOpen: onOpen))
        } else if let onOpen {
            Button(action: onOpen) { self }.buttonStyle(.plain)
        } else {
            self
        }
    }
}
