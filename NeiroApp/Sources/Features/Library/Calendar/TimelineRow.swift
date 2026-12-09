import SwiftUI

/// 展示合并后的收听会话、累计时长与播放状态。
/// 活动会话保持独立，整行提供合并的无障碍描述。
struct TimelineRow: View {
    let session: MergedListeningSession
    @Environment(\.asmrAPI) private var api

    var body: some View {
        HStack(spacing: 12) {
            coverView

            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Text((session.workTitle.isEmpty ? "未知作品" : session.workTitle).neiroLocalized)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(NeiroTheme.textPrimary)
                        .lineLimit(1)
                    if session.completed {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 12))
                            .foregroundStyle(NeiroTheme.successText)
                    }
                    if !session.isClosed {
                        activeBadge
                    }
                }

                if !session.circleName.isEmpty {
                    Text(session.circleName)
                        .font(.caption)
                        .foregroundStyle(NeiroTheme.textTertiary)
                        .lineLimit(1)
                }

                HStack(spacing: 8) {
                    if !session.lastTrackTitle.isEmpty {
                        Text(session.lastTrackTitle)
                            .font(.caption)
                            .foregroundStyle(NeiroTheme.textTertiary)
                            .lineLimit(1)
                    }
                    Text(formatDuration(session.listenSeconds))
                        .font(.caption2)
                        .foregroundStyle(NeiroTheme.accentText)
                }

                if session.sessionCount > 1 {
                    Text("合并 \(session.sessionCount) 次会话")
                        .font(.caption2)
                        .foregroundStyle(NeiroTheme.textTertiary)
                }
            }
            Spacer()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(minHeight: 44)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityLabel)
    }

    // MARK: - 子视图

    private var coverView: some View {
        RemoteImage(
            url: api?.coverURL(workId: session.workID, type: "240x240"),
            contentMode: .fill,
            targetPointSize: CGSize(width: 88, height: 88)
        )
        .frame(width: 44, height: 44)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(NeiroTheme.hairline, lineWidth: 0.5)
        }
    }

    private var activeBadge: some View {
        Text("进行中")
            .neiroSelection(isSelected: true, compact: true)
    }

    // MARK: - 格式化与无障碍

    private func formatDuration(_ seconds: Double) -> String {
        let s = seconds.isFinite ? seconds : 0
        let m = Int(s / 60)
        if m < 60 { return "\(m)分钟" }
        let h = m / 60
        let rem = m % 60
        return "\(h)时\(rem)分"
    }

    /// 拼串后的 String 不会查语言表，各片段必须先解析。
    private var accessibilityLabel: String {
        let title = session.workTitle.isEmpty
            ? NeiroLocalization.string("未知作品") : session.workTitle
        let circle = session.circleName.isEmpty ? "" : "，\(session.circleName)"
        let track = session.lastTrackTitle.isEmpty
            ? "" : String(format: NeiroLocalization.string("，最后收听 %@"), session.lastTrackTitle)
        let dur = formatDuration(session.listenSeconds)
        let merged = session.sessionCount > 1
            ? String(format: NeiroLocalization.string("，合并%lld次会话"), session.sessionCount) : ""
        let completed = session.completed ? NeiroLocalization.string("，已完成") : ""
        let active = !session.isClosed ? NeiroLocalization.string("，进行中") : ""
        return "\(title)\(circle)\(track)，\(dur)\(merged)\(completed)\(active)"
    }
}
