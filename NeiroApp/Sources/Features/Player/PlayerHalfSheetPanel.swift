import SwiftUI
import UIKit

/// 播放器半屏操作面板，展示作品信息与操作卡片列表。
struct PlayerHalfSheetPanel: View {
    let snapshot: PlayerMenuSnapshot
    var work: Work? = nil
    var track: AudioTrack? = nil
    var subtitle: String? = nil
    let onViewDetail: () -> Void
    let onViewChapters: () -> Void
    let onShare: (URL) -> Void
    var onViewDirectory: (() -> Void)? = nil
    var onManageSubtitles: (() -> Void)? = nil
    var onExportPoster: (() -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @AppStorage("neiro.player.showInlineSubtitle") private var showInlineSubtitle = false

    private var displayTitle: String {
        if let trackTitle = track?.title, !trackTitle.isEmpty {
            return TrackTitleFormatter.displayTitle(from: trackTitle)
        }
        if let workTitle = work?.title, !workTitle.isEmpty {
            return workTitle
        }
        return NeiroLocalization.string("未在播放")
    }

    private var displaySubtitle: String {
        if let subtitle, !subtitle.isEmpty { return subtitle }
        if let circle = work?.circleTitle, !circle.isEmpty { return circle }
        let did = snapshot.displayID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !did.isEmpty { return did }
        return ""
    }

    private var fallbackArtwork: UIImage? {
        let mount = track?.sourceMount ?? work?.sourceMount
        guard mount != nil || track?.mediaRoute.isExternal == true else { return nil }
        return ExternalFallbackArtwork.image(for: mount)
    }

    private var imageContext: SourceRequestContext {
        if let track { return track.imageRequestContext }
        return work?.sourceMount != nil ? .external : .asmrOne
    }

    var body: some View {
        VStack(spacing: 0) {
            workMiniHeader
                .padding(.horizontal, 20)
                .padding(.top, 18)
                .padding(.bottom, 12)

            Rectangle()
                .fill(NeiroTheme.hairline)
                .frame(height: 0.5)

            ScrollView {
                VStack(spacing: 0) {
                    if let error = snapshot.detailLoadError {
                        errorBanner(error)
                            .padding(.horizontal, 16)
                            .padding(.top, 12)
                    }

                    actionRows
                        .padding(.top, 12)
                        .padding(.bottom, 20)
                }
            }
            .scrollIndicators(.hidden)
            .scrollBounceBehavior(.basedOnSize)
        }
        .background(NeiroTheme.background)
        .neiroSheetSurface()
        .presentationDetents([.fraction(0.58), .medium, .large])
        .presentationDragIndicator(.visible)
    }

    // MARK: - 头部区域

    private var coverURL: URL? {
        if let raw = track?.artworkUrl, let url = URL(string: raw) {
            return url
        }
        return nil
    }

    private var workMiniHeader: some View {
        HStack(spacing: 12) {
            RemoteImage(
                url: coverURL,
                contentMode: .fill,
                targetPointSize: CGSize(width: 144, height: 144),
                fallbackImage: fallbackArtwork
            )
            .environment(\.sourceRequestContext, imageContext)
            .frame(width: 48, height: 48)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(NeiroTheme.hairline, lineWidth: 0.5)
            )

            VStack(alignment: .leading, spacing: 3) {
                Text(displayTitle)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(NeiroTheme.textPrimary)
                    .lineLimit(1)

                if !displaySubtitle.isEmpty {
                    Text(displaySubtitle)
                        .font(.system(size: 12, weight: .regular))
                        .foregroundStyle(NeiroTheme.textSecondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 0)
        }
    }

    private func errorBanner(_ message: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.circle")
                .symbolVariant(.none)
                .font(.system(size: 15))
                .foregroundStyle(NeiroTheme.dangerText)
            Text(message)
                .font(.caption)
                .foregroundStyle(NeiroTheme.dangerText)
                .fixedSize(horizontal: false, vertical: true)
            Spacer()
        }
        .padding(12)
        .background(NeiroTheme.surface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    // MARK: - 操作行列表

    private var actionRows: some View {
        VStack(spacing: 8) {
            if !snapshot.isExternalSource && !snapshot.isFromDirectoryTree && !snapshot.blocksWorkDetailNavigation && snapshot.hasCurrentWork, let onExportPoster {
                panelRow(
                    title: LocalizedStringKey("生成海报"),
                    systemImage: "photo.artframe",
                    action: {
                        dismiss()
                        onExportPoster()
                    }
                )
            }

            panelRow(
                title: showInlineSubtitle ? LocalizedStringKey("关闭字幕") : LocalizedStringKey("开启字幕"),
                systemImage: "captions.bubble",
                action: {
                    showInlineSubtitle.toggle()
                }
            )

            if let onManageSubtitles {
                panelRow(
                    title: LocalizedStringKey("选择字幕"),
                    systemImage: "list.bullet.rectangle",
                    action: {
                        dismiss()
                        onManageSubtitles()
                    }
                )
            }

            if snapshot.canViewDirectory, let onViewDirectory {
                panelRow(
                    title: LocalizedStringKey("查看作品目录"),
                    systemImage: "folder",
                    action: {
                        dismiss()
                        onViewDirectory()
                    }
                )
            } else if !snapshot.blocksWorkDetailNavigation && !snapshot.isFromDirectoryTree {
                panelRow(
                    title: snapshot.detailLoadError == nil
                        ? LocalizedStringKey("查看作品页面")
                        : LocalizedStringKey("重试加载作品页面"),
                    systemImage: "arrow.up.forward.app",
                    action: {
                        dismiss()
                        onViewDetail()
                    },
                    disabled: !snapshot.canViewDetail
                )
            }

            if snapshot.hasAudioChapters {
                panelRow(
                    title: LocalizedStringKey("音频章节"),
                    systemImage: "list.bullet.indent",
                    action: {
                        dismiss()
                        onViewChapters()
                    }
                )
            }

            panelRow(
                title: LocalizedStringKey("复制作品链接"),
                systemImage: "doc.on.doc",
                action: {
                    dismiss()
                    if let url = snapshot.canonicalURL {
                        ClipboardFeedback.copy(url.absoluteString, message: "已复制链接")
                    }
                },
                disabled: !snapshot.canCopy
            )

            panelRow(
                title: LocalizedStringKey("分享网站链接"),
                systemImage: "square.and.arrow.up",
                action: {
                    dismiss()
                    if let url = snapshot.canonicalURL {
                        onShare(url)
                    }
                },
                disabled: !snapshot.canShare
            )

            panelRow(
                title: LocalizedStringKey("在 DLsite 查看"),
                systemImage: "safari",
                action: {
                    dismiss()
                    if let url = snapshot.dlsiteURL {
                        UIApplication.shared.open(url)
                    }
                },
                disabled: !snapshot.canOpenDLSite
            )
        }
        .padding(.horizontal, 16)
    }

    /// 图标前景色，自适应深浅色模式与禁用透明度。
    private func iconColor(disabled: Bool) -> Color {
        let base: Color = colorScheme == .dark ? .white : NeiroTheme.textPrimary
        return disabled ? base.opacity(0.4) : base
    }

    private func panelRow(
        title: LocalizedStringKey,
        systemImage: String,
        action: @escaping () -> Void,
        disabled: Bool = false
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 14) {
                Image(systemName: systemImage)
                    .symbolVariant(.none)
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(iconColor(disabled: disabled))
                    .frame(width: 28, height: 28)

                Text(title)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(disabled ? NeiroTheme.textTertiary.opacity(0.5) : NeiroTheme.textPrimary)

                Spacer()
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .frame(minHeight: 52)
            .background(
                NeiroTheme.surface,
                in: RoundedRectangle(cornerRadius: 12, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(NeiroTheme.hairline, lineWidth: 0.5)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(PlayerHalfSheetRowStyle())
        .disabled(disabled)
    }
}

private struct PlayerHalfSheetRowStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.7 : 1.0)
    }
}
