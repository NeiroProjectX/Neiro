import Darwin
import Observation
import SwiftUI
import UIKit

/// 首次使用须知确认状态；未确认前阻断业务网络初始化，确认后写入本机不再重复弹出。
@MainActor
@Observable
final class FirstLaunchNoticeStore {
    static let shared = FirstLaunchNoticeStore()
    static let acceptedKey = "neiro.firstLaunchNotice.accepted.v1"

    private let defaults: UserDefaults
    private(set) var hasAccepted: Bool

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.hasAccepted = defaults.bool(forKey: Self.acceptedKey)
    }

    func accept() {
        hasAccepted = true
        defaults.set(true, forKey: Self.acceptedKey)
    }

    func resetForTesting() {
        hasAccepted = false
        defaults.removeObject(forKey: Self.acceptedKey)
    }
}

/// 首次启动闸门：未勾选同意须知时在主界面与启动任务外层呈现阻塞式毛玻璃确认卡片。
struct FirstLaunchNoticeGateView<Content: View>: View {
    @Bindable var store: FirstLaunchNoticeStore
    var onExit: () -> Void = { Darwin.exit(0) }
    @ViewBuilder let content: () -> Content

    var body: some View {
        if store.hasAccepted {
            content()
        } else {
            FirstLaunchNoticeView(
                onAccept: { store.accept() },
                onExit: onExit
            )
        }
    }
}

/// 首次使用须知与免责声明全屏遮罩层。
struct FirstLaunchNoticeView: View {
    var showsBackdropPlaceholder: Bool = true
    var blurredBackdropImage: UIImage? = nil
    let onAccept: () -> Void
    let onExit: () -> Void

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @State private var isVisible = false
    @State private var backdropTapCount = 0
    @State private var cachedPlaceholderBackdrop: UIImage?
    @State private var cachedPlaceholderKey = ""

    var body: some View {
        GeometryReader { geo in
            let fullSize = CGSize(
                width: geo.size.width,
                height: geo.size.height + geo.safeAreaInsets.top + geo.safeAreaInsets.bottom
            )
            let renderKey = "\(Int(fullSize.width))x\(Int(fullSize.height))|\(Int(geo.safeAreaInsets.top))|\(colorScheme == .dark)|\(reduceTransparency)"

            ZStack {
                backdropLayer()

                Color.clear
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture {
                        backdropTapCount &+= 1
                    }

                FirstLaunchNoticeCard(
                    availableWidth: geo.size.width,
                    nudgeTrigger: backdropTapCount,
                    onAccept: onAccept,
                    onExit: onExit
                )
                .opacity(isVisible ? 1 : 0)
                .scaleEffect(isVisible ? 1 : 0.96)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            .onAppear {
                refreshPlaceholderIfNeeded(key: renderKey, fullSize: fullSize, topInset: geo.safeAreaInsets.top)
                if reduceMotion {
                    isVisible = true
                } else {
                    withAnimation(.easeOut(duration: 0.18)) {
                        isVisible = true
                    }
                }
            }
            .onChange(of: renderKey) { _, newKey in
                refreshPlaceholderIfNeeded(key: newKey, fullSize: fullSize, topInset: geo.safeAreaInsets.top)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isModal)
    }

    private func refreshPlaceholderIfNeeded(key: String, fullSize: CGSize, topInset: CGFloat) {
        guard blurredBackdropImage == nil, showsBackdropPlaceholder, !reduceTransparency else {
            cachedPlaceholderKey = key
            cachedPlaceholderBackdrop = nil
            return
        }
        guard cachedPlaceholderKey != key || cachedPlaceholderBackdrop == nil else { return }
        cachedPlaceholderKey = key
        cachedPlaceholderBackdrop = FirstLaunchBackdropPlaceholderRenderer.render(
            size: fullSize,
            topInset: topInset,
            colorScheme: colorScheme
        )
    }

    /// 复用作品长按菜单同款 CoreImage 纯高斯模糊快照；冷启动无实景窗口时离屏光栅化一次静态占位再模糊，避免实时 GPU `.blur` 闪烁或色块伪影。
    @ViewBuilder
    private func backdropLayer() -> some View {
        if let activeBlur = (blurredBackdropImage ?? cachedPlaceholderBackdrop), !reduceTransparency {
            Image(uiImage: activeBlur)
                .resizable()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .ignoresSafeArea()
                .opacity(isVisible ? 1 : 0)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        } else if showsBackdropPlaceholder {
            FirstLaunchBackdropPlaceholder()
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            if reduceTransparency {
                Color.black.opacity(0.2)
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        } else {
            Color.black.opacity(0.2)
                .ignoresSafeArea()
                .opacity(isVisible ? 1 : 0)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}

/// 同意须知前用于衬托玻璃材质的轻量静态首页底景；零动画与零网络请求。
private struct FirstLaunchBackdropPlaceholder: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(verbatim: "Neiro")
                    .font(.system(size: 30, weight: .bold))
                    .foregroundStyle(NeiroTheme.textPrimary)
                Spacer()
                HStack(spacing: 10) {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(NeiroTheme.controlFill)
                        .frame(width: 30, height: 30)
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(NeiroTheme.controlFill)
                        .frame(width: 30, height: 30)
                }
            }

            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(NeiroTheme.surface)
                .frame(height: 40)
                .overlay {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(NeiroTheme.hairline, lineWidth: 0.5)
                }

            LazyVGrid(columns: [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)], spacing: 12) {
                ForEach(0..<4, id: \.self) { _ in
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(NeiroTheme.surface)
                        .frame(height: 220)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .padding(.top, 10)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(NeiroTheme.background.ignoresSafeArea())
    }
}

@MainActor
private enum FirstLaunchBackdropPlaceholderRenderer {
    static func render(size: CGSize, topInset: CGFloat, colorScheme: ColorScheme) -> UIImage? {
        guard size.width.isFinite, size.height.isFinite, size.width > 32, size.height > 32 else { return nil }
        let traits = UITraitCollection(userInterfaceStyle: colorScheme == .dark ? .dark : .light)
        let bgColor = UIColor(NeiroTheme.background).resolvedColor(with: traits)
        let surfaceColor = UIColor(NeiroTheme.surface).resolvedColor(with: traits)
        let controlColor = UIColor(NeiroTheme.controlFill).resolvedColor(with: traits)
        let hairlineColor = UIColor(NeiroTheme.hairline).resolvedColor(with: traits)
        let titleColor = UIColor(NeiroTheme.textPrimary).resolvedColor(with: traits)

        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        format.preferredRange = .standard
        let raw = UIGraphicsImageRenderer(size: size, format: format).image { ctx in
            bgColor.setFill()
            ctx.fill(CGRect(origin: .zero, size: size))

            let topY = topInset + 10
            let padding: CGFloat = 16
            let contentWidth = max(0, size.width - padding * 2)

            let title = NSString(string: "Neiro")
            title.draw(
                at: CGPoint(x: padding, y: topY),
                withAttributes: [
                    .font: UIFont.systemFont(ofSize: 30, weight: .bold),
                    .foregroundColor: titleColor
                ]
            )

            controlColor.setFill()
            UIBezierPath(roundedRect: CGRect(x: size.width - padding - 70, y: topY + 3, width: 30, height: 30), cornerRadius: 8).fill()
            UIBezierPath(roundedRect: CGRect(x: size.width - padding - 30, y: topY + 3, width: 30, height: 30), cornerRadius: 8).fill()

            let searchRect = CGRect(x: padding, y: topY + 50, width: contentWidth, height: 40)
            let searchPath = UIBezierPath(roundedRect: searchRect, cornerRadius: 12)
            surfaceColor.setFill()
            searchPath.fill()
            hairlineColor.setStroke()
            searchPath.lineWidth = 0.5
            searchPath.stroke()

            let colGap: CGFloat = 12
            let colWidth = max(0, (contentWidth - colGap) / 2)
            let cardStartY = searchRect.maxY + 22
            let heights: [CGFloat] = [226, 210, 218, 224]
            for index in 0..<4 {
                let col = index % 2
                let row = index / 2
                let x = padding + CGFloat(col) * (colWidth + colGap)
                let y = cardStartY + CGFloat(row) * 238
                guard y < size.height else { continue }
                let cardRect = CGRect(x: x, y: y, width: colWidth, height: heights[index])
                let cardPath = UIBezierPath(roundedRect: cardRect, cornerRadius: 12)
                surfaceColor.setFill()
                cardPath.fill()
                let coverRect = CGRect(x: x, y: y, width: colWidth, height: colWidth * 0.75)
                controlColor.setFill()
                UIBezierPath(roundedRect: coverRect, cornerRadius: 10).fill()
            }
        }
        return (try? WorkMenuPageBackdrop.blur(image: raw)) ?? raw
    }
}

private struct FirstLaunchNoticeCard: View {
    let availableWidth: CGFloat
    var nudgeTrigger: Int = 0
    let onAccept: () -> Void
    let onExit: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isAgreed = false
    @State private var needsAttention = false
    @State private var shakeOffset: CGFloat = 0
    @State private var shakeTask: Task<Void, Never>?

    private static let repositoryURL = URL(string: "https://github.com/NeiroProjectX/Neiro")!

    private static let clauses: [(index: String, titleKey: String, bodyKey: String)] = [
        (
            "1",
            "开源定位与内容边界",
            "**Neiro** 基于 **GNU GPLv3** 协议开源发布，仅作为聚合客户端与本地播放器使用，**不提供、不存储也不分发任何音频、字幕或封面资源**。所有浏览与播放内容均来源于你主动连接的站点或个人导入文件，相关作品版权归原作者及所属平台所有。"
        ),
        (
            "2",
            "数据流向与本机存储",
            "你的收藏、评价、状态标记及播放列表仅同步至所连接的对应服务站点；头像、本地字幕包、播放断点、收听统计、屏蔽规则及界面偏好均保存在**本机应用沙盒**内，**Neiro** 不会采集、追踪或向第三方回传个人使用记录。"
        ),
        (
            "3",
            "外部音源与链接说明",
            "**Neiro** 对外部站点及扩展音源仅提供统一浏览与播放适配，对应站点的访问稳定性、资源可用性与内容安全性均由第三方平台自行维护。请留意网络环境并妥善保管个人账号凭据。"
        ),
        (
            "4",
            "系统权限与隐私控制",
            "**Neiro** 遵循最小化原则，所有权限仅在实际使用相应功能时**按需由系统发起授权**：联网时由系统询问无线数据权限；上传头像采用苹果隐私照片选择器，仅读取你点选的单张图片；剪贴板作品识别与本地文件导入均可在应用「偏好设定」或 iOS 系统「设置 → **Neiro**」随时开关。"
        ),
        (
            "5",
            "适龄访问与使用责任",
            "所连接平台可能包含受年龄分级限制的内容。使用 **Neiro** 即表示你确认自己已达所在地区法定成年年龄，并承诺遵守当地法律法规及来源站点规定；因连接第三方站点或使用外部资源产生的一切风险由使用者自行承担。"
        )
    ]

    private static let licenseClauses: [(index: String, titleKey: String, bodyKey: String)] = [
        (
            "1",
            "使用自由与协议适用",
            "**Neiro** 依据 **GNU GPLv3** 或任何后续更新版本开源发布。你有权自由运行、研究源码、按需修改或重新分发本软件，且不存在任何商业授权或功能捆绑。"
        ),
        (
            "2",
            "源码公开与相同协议",
            "若你对外分发基于 **Neiro** 修改后的衍生版本或编译产物，须一并提供完整对应源代码或合法源码获取途径，并使衍生作品继续遵循 **GNU GPLv3** 或更高版本开源。"
        ),
        (
            "3",
            "版权署名与变更声明",
            "复制、修改或再分发 **Neiro** 时，须完整保留原始版权声明（Copyright © 2026 Aizawa）及许可文本，并在修改文件中明确标注变更说明与修订信息。"
        ),
        (
            "4",
            "按现状提供与无担保声明",
            "依据 **GNU GPLv3** 第 15–16 条，本软件严格按“**现状**”（AS IS）提供，在适用法律允许范围内不附带任何明示或暗示担保（包括适销性或特定用途适用性），使用风险由使用者自行承担。"
        ),
        (
            "5",
            "完整文本与权威说明",
            "本处条款仅为面向中文及多语言用户的核心摘要；如在解释上存在任何歧义，一律以 **GNU GPLv3** 官方英文原文为准。进入应用后可随时前往「设置 → 关于 **Neiro**」查阅完整许可文本。"
        )
    ]

    private var cardWidth: CGFloat {
        min(max(0, availableWidth - 36), NativePanelMetrics.maxCardWidth + 12)
    }

    var body: some View {
        VStack(spacing: 0) {
            formattedMarkdown("欢迎使用 **Neiro**")
                .font(.system(size: 20, weight: .bold))
                .foregroundStyle(NeiroTheme.textPrimary)
                .multilineTextAlignment(.center)
                .padding(.bottom, 5)

            Text("专为同人音声打造的 iOS 聚合播放器")
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(NeiroTheme.textTertiary)
                .multilineTextAlignment(.center)
                .padding(.bottom, 14)

            termsContainer
                .padding(.bottom, 10)

            outsideMetadataRow
                .padding(.bottom, 12)

            agreeRow
                .padding(.bottom, 13)

            HStack(spacing: 10) {
                Button(action: onExit) {
                    Text("退出应用")
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(CompactSecondaryActionStyle())

                Button(action: attemptEnter) {
                    Text("同意并进入")
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(FirstLaunchEnterButtonStyle(isEnabled: isAgreed))
                .accessibilityHint(isAgreed ? "" : NeiroLocalization.string("需先勾选同意以上使用须知"))
            }

            Text(verbatim: "Copyright © 2026 Aizawa")
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(NeiroTheme.textTertiary)
                .padding(.top, 11)
        }
        .padding(.horizontal, 18)
        .padding(.top, 20)
        .padding(.bottom, 14)
        .frame(width: cardWidth)
        .neiroPanelSurface(cornerRadius: NativePanelMetrics.cardCornerRadius)
        .offset(x: shakeOffset)
        .onChange(of: nudgeTrigger) { _, _ in
            if !isAgreed { nudgeUnchecked() }
        }
        .onDisappear {
            shakeTask?.cancel()
            shakeTask = nil
        }
        .accessibilityElement(children: .contain)
    }

    private var termsContainer: some View {
        ViewThatFits(in: .vertical) {
            termsBody
            ScrollView {
                termsBody
            }
            .scrollIndicators(.hidden)
        }
        .frame(maxHeight: 300)
        .background(
            FloatingPanelTheme.fieldFill,
            in: RoundedRectangle(cornerRadius: NeiroLayout.controlCornerRadius, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: NeiroLayout.controlCornerRadius, style: .continuous)
                .strokeBorder(NeiroTheme.hairline, lineWidth: 0.5)
        }
    }

    @ViewBuilder
    private var termsBody: some View {
        VStack(alignment: .leading, spacing: 0) {
            clauseListView(Self.clauses)
            licenseSectionDivider
            clauseListView(Self.licenseClauses)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
    }

    private var licenseSectionDivider: some View {
        HStack(spacing: 8) {
            VStack { Divider() }
            Text("GNU GPLv3 开源许可条款")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(NeiroTheme.textSecondary)
                .fixedSize()
            VStack { Divider() }
        }
        .padding(.top, 14)
        .padding(.bottom, 12)
    }

    private func clauseListView(_ items: [(index: String, titleKey: String, bodyKey: String)]) -> some View {
        ForEach(Array(items.enumerated()), id: \.offset) { idx, clause in
            if idx > 0 {
                Divider()
                    .padding(.vertical, 9)
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(verbatim: clause.index)
                        .font(.system(size: 10.5, weight: .bold))
                        .monospacedDigit()
                        .foregroundStyle(.white)
                        .frame(width: 17, height: 17)
                        .background(
                            NeiroTheme.accentCrimson,
                            in: RoundedRectangle(cornerRadius: 4.5, style: .continuous)
                        )

                    Text(LocalizedStringKey(clause.titleKey))
                        .font(.system(size: 12.5, weight: .bold))
                        .foregroundStyle(NeiroTheme.textPrimary)
                }

                formattedMarkdown(clause.bodyKey)
                    .font(.caption)
                    .foregroundStyle(NeiroTheme.textSecondary)
                    .lineSpacing(3.2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    /// 框外居中开源仓库入口：仅仓库路径本身作为可点击链接，前缀文字保持中性文本。
    private var outsideMetadataRow: some View {
        HStack(spacing: 4) {
            Text(verbatim: "GitHub:")
                .foregroundStyle(NeiroTheme.textTertiary)

            Link(destination: Self.repositoryURL) {
                Text(verbatim: "NeiroProjectX/Neiro")
                    .fontWeight(.semibold)
                    .foregroundStyle(NeiroTheme.accentText)
            }
        }
        .font(.system(size: 11.5))
        .lineLimit(1)
        .minimumScaleFactor(0.85)
        .frame(maxWidth: .infinity, alignment: .center)
        .padding(.horizontal, 4)
    }

    private var agreeRow: some View {
        Button {
            isAgreed.toggle()
            if isAgreed {
                needsAttention = false
                NeiroHaptics.impact(.light)
            }
        } label: {
            HStack(spacing: 8) {
                RoundedRectangle(cornerRadius: 5.5, style: .continuous)
                    .fill(isAgreed ? NeiroTheme.accentCrimson : NeiroTheme.controlFill)
                    .frame(width: 18, height: 18)
                    .overlay {
                        RoundedRectangle(cornerRadius: 5.5, style: .continuous)
                            .strokeBorder(
                                isAgreed
                                    ? NeiroTheme.accentCrimson
                                    : (needsAttention ? NeiroTheme.accentText : NeiroTheme.textTertiary.opacity(0.42)),
                                lineWidth: 1.5
                            )
                    }
                    .overlay {
                        if isAgreed {
                            Image(systemName: "checkmark")
                                .font(.system(size: 10.5, weight: .bold))
                                .foregroundStyle(.white)
                        }
                    }

                Text("我已阅读、理解并同意以上使用须知")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(needsAttention && !isAgreed ? NeiroTheme.accentText : NeiroTheme.textPrimary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.82)
            }
            .frame(maxWidth: .infinity, minHeight: 30, alignment: .center)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isAgreed ? [.isSelected] : [])
    }

    private func attemptEnter() {
        guard isAgreed else {
            nudgeUnchecked()
            return
        }
        NeiroHaptics.notification(.success)
        onAccept()
    }

    private func nudgeUnchecked() {
        needsAttention = true
        NeiroHaptics.notification(.warning)
        guard !reduceMotion else { return }
        shakeTask?.cancel()
        shakeTask = Task { @MainActor in
            for offset in [-7.0, 6.0, -5.0, 4.0, 0.0] {
                guard !Task.isCancelled else { break }
                withAnimation(.easeInOut(duration: 0.065)) {
                    shakeOffset = offset
                }
                try? await Task.sleep(for: .milliseconds(65))
            }
        }
    }

    private func formattedMarkdown(_ key: String) -> Text {
        let localized = NeiroLocalization.string(key)
        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace
        )
        if let attributed = try? AttributedString(markdown: localized, options: options) {
            return Text(attributed)
        }
        return Text(verbatim: localized)
    }
}

private struct FirstLaunchEnterButtonStyle: ButtonStyle {
    let isEnabled: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(isEnabled ? Color.white : NeiroTheme.textTertiary)
            .padding(.vertical, 10)
            .frame(minHeight: 40)
            .background(
                RoundedRectangle(cornerRadius: NeiroLayout.controlCornerRadius, style: .continuous)
                    .fill(isEnabled ? NeiroTheme.accentCrimson : NeiroTheme.controlFill)
            )
            .overlay {
                if !isEnabled {
                    RoundedRectangle(cornerRadius: NeiroLayout.controlCornerRadius, style: .continuous)
                        .strokeBorder(NeiroTheme.hairline, lineWidth: 0.5)
                }
            }
            .contentShape(Rectangle())
            .opacity(isEnabled && configuration.isPressed ? 0.82 : 1)
    }
}
