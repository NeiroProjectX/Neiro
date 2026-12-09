import SwiftUI

/// 原生关于页保留开放式章节；装饰与两组入口均以页面几何中线对齐。
struct AboutView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var showFullLicense = false
    @ScaledMetric(relativeTo: .largeTitle) private var brandSize: CGFloat = 34
    @ScaledMetric(relativeTo: .title3) private var headingSize: CGFloat = 20
    @ScaledMetric(relativeTo: .body) private var bodySize: CGFloat = 16
    @ScaledMetric(relativeTo: .footnote) private var versionSize: CGFloat = 14
    @ScaledMetric(relativeTo: .title3) private var actionSize: CGFloat = 20

    private static let repositoryURL = URL(string: "https://github.com/NeiroProjectX/Neiro")!
    private static let telegramURL = URL(string: "https://t.me/+kwwQcfxFvU9kZjhi")!

    private func bundleValue(_ key: String) -> String {
        guard let value = Bundle.main.object(forInfoDictionaryKey: key) as? String, !value.isEmpty else { return "未知" }
        return value
    }

    private func highlightedBodyText(_ key: String) -> Text {
        var attributed = AttributedString(NeiroLocalization.string(key))
        if let range = attributed.range(of: "ASMR.ONE") {
            attributed[range].foregroundColor = NeiroTheme.accentText
        }
        return Text(attributed)
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                heroSection
                crimsonDivider
                    .padding(.top, 32)
                    .padding(.bottom, 34)

                VStack(alignment: .leading, spacing: 34) {
                    openSection("简介") {
                        highlightedBodyText("连接 ASMR.ONE 的原生 iOS ASMR 播放器")
                    }
                    openSection("数据与隐私") {
                        highlightedBodyText("收藏、评价、进度与播放列表同步至 ASMR.ONE ；头像、播放断点与偏好保存在 Neiro")
                    }
                    openSection("第三方内容") {
                        Text("Neiro 为非官方客户端，相关内容版权归平台及作者所有")
                    }
                    openSection("开源许可") {
                        Text("Neiro 以 GNU GPL V3 或更新版本发布")
                        sourceActions.padding(.top, 5)
                    }
                }
                footer.padding(.top, 18)
            }
            .padding(.horizontal, 28)
            // 无标题栏只避让返回按钮；头像在装饰容器内另有 20pt 顶部留白。
            .padding(.top, TransparentHeaderStyle.backOnly.contentHeight + 4)
            .miniPlayerContentPadding()
        }
        .scrollIndicators(.hidden)
        .transparentHeader(.backOnly, "") { dismiss() }
        .background(NeiroTheme.background)
        .navigationDestination(isPresented: $showFullLicense) { LicenseFullView() }
    }

    private var heroSection: some View {
        VStack(spacing: 0) {
            ZStack {
                Circle()
                    .stroke(NeiroTheme.accentText.opacity(0.55),
                            style: StrokeStyle(lineWidth: 0.8, dash: [72, 46, 14, 56, 72, 148]))
                    .frame(width: 130, height: 130)
                    .rotationEffect(.degrees(-40))
                Circle().stroke(NeiroTheme.accentText.opacity(0.19), lineWidth: 0.6)
                    .frame(width: 116, height: 116)
                Circle().fill(NeiroTheme.accentText.opacity(0.55))
                    .frame(width: 4, height: 4).offset(x: 52, y: -39)
                Circle().fill(NeiroTheme.accentText.opacity(0.55))
                    .frame(width: 3, height: 3).offset(x: -52, y: 39)
                Image("NeiroLogo")
                    .resizable().scaledToFill()
                    .frame(width: 104, height: 104)
                    .clipShape(Circle())
                    .overlay(Circle().stroke(NeiroTheme.accentText.opacity(0.14), lineWidth: 1))
                    .shadow(color: .black.opacity(0.13), radius: 12, y: 8)
            }
            .frame(width: 144, height: 144)
            .accessibilityHidden(true)
            .padding(.bottom, 16)

            Text("Neiro")
                .font(.system(size: brandSize, weight: .bold))
                .foregroundStyle(NeiroTheme.textPrimary)
                .accessibilityAddTraits(.isHeader)

            AboutCenteredPair(gap: 16) {
                versionGroup(NeiroLocalization.string("版本"), value: bundleValue("NeiroReleaseLabel"))
            } trailing: {
                versionGroup(NeiroLocalization.string("构建"), value: bundleValue("CFBundleVersion"))
            } ornament: {
                Text("·").foregroundStyle(NeiroTheme.accentText.opacity(0.6))
            }
            .font(.system(size: versionSize))
            .padding(.top, 14)
        }
        .frame(maxWidth: .infinity)
    }

    private func versionGroup(_ label: String, value: String) -> some View {
        (Text("\(label) ").foregroundStyle(NeiroTheme.textSecondary)
         + Text(value).foregroundStyle(NeiroTheme.accentText).font(.system(size: versionSize + 1, weight: .medium)))
            .monospacedDigit()
            .lineLimit(1)
            .minimumScaleFactor(0.65)
    }

    private var crimsonDivider: some View {
        HStack(spacing: 14) {
            fadingLine(towardCenter: true)
            AboutFourPointStar().fill(NeiroTheme.accentText)
                .frame(width: 22, height: 22)
            fadingLine(towardCenter: false)
        }
        .accessibilityHidden(true)
    }

    private func fadingLine(towardCenter: Bool, opacity: Double = 0.65) -> some View {
        Rectangle()
            .fill(LinearGradient(colors: towardCenter ? [.clear, NeiroTheme.accentText] : [NeiroTheme.accentText, .clear],
                                 startPoint: .leading, endPoint: .trailing))
            .frame(height: 1)
            .opacity(opacity)
    }

    private func openSection<Content: View>(_ title: LocalizedStringKey, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 13) {
            HStack(spacing: 10) {
                Text("✦")
                    .font(.system(size: 15))
                    .foregroundStyle(NeiroTheme.accentText.opacity(0.9))
                    .frame(width: 14)
                    .accessibilityHidden(true)
                Text(title)
                    .font(.system(size: headingSize, weight: .bold))
                    .foregroundStyle(NeiroTheme.textPrimary)
                    .accessibilityAddTraits(.isHeader)
            }
            .frame(minHeight: headingSize * 1.4)
            content()
                .font(.system(size: bodySize))
                .foregroundStyle(NeiroTheme.textSecondary)
                .lineSpacing(bodySize * 0.7)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var sourceActions: some View {
        ViewThatFits(in: .horizontal) {
            AboutCenteredTrio(gap: 12) {
                licenseAction
            } center: {
                repositoryAction
            } trailing: {
                telegramAction
            } ornament: {
                actionSeparator
            }

            VStack(spacing: 4) {
                AboutCenteredPair(gap: 16) {
                    licenseAction
                } trailing: {
                    repositoryAction
                } ornament: {
                    actionSeparator
                }
                telegramAction
            }
        }
        .font(.system(size: actionSize, weight: .bold))
        .foregroundStyle(NeiroTheme.accentText)
        .tint(NeiroTheme.accentText)
        .frame(maxWidth: .infinity)
    }

    // 底部入口固定显示原名，不随界面语言翻译（`Text(verbatim:)` 绕开语言表）。
    private var licenseAction: some View {
        Button { showFullLicense = true } label: {
            Text(verbatim: "License")
        }
        .buttonStyle(.plain)
        .frame(minHeight: 44)
        .accessibilityLabel(NeiroLocalization.string("查看完整 GNU GPL V3 许可证"))
    }

    private var repositoryAction: some View {
        Link(destination: Self.repositoryURL) {
            Text(verbatim: "NeiroX")
        }
        .frame(minHeight: 44)
        .accessibilityLabel(NeiroLocalization.string("NeiroX 项目仓库"))
    }

    private var telegramAction: some View {
        Link(destination: Self.telegramURL) {
            Text(verbatim: "Telegram")
        }
        .frame(minHeight: 44)
        .accessibilityLabel(NeiroLocalization.string("Telegram 交流群组"))
    }

    private var actionSeparator: some View {
        Rectangle()
            .fill(NeiroTheme.accentText.opacity(0.3))
            .frame(width: 1, height: 14)
            .accessibilityHidden(true)
    }

    private var footer: some View {
        VStack(spacing: 16) {
            HStack(spacing: 12) {
                fadingLine(towardCenter: true, opacity: 1).frame(width: 28)
                AboutWaveform().stroke(NeiroTheme.accentText, style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
                    .frame(width: 26, height: 18)
                fadingLine(towardCenter: false, opacity: 1).frame(width: 28)
            }
            .opacity(0.48)
            .accessibilityHidden(true)
            Text("© 2026 Aizawa")
                .font(.footnote.weight(.bold))
                .foregroundStyle(NeiroTheme.accentText)
        }
        .frame(maxWidth: .infinity)
        .padding(.bottom, 8)
    }
}

/// 左右两侧自适应等宽展开，确保中间项及两侧竖线与页面中轴严格对称，不被两端词长推移。
private struct AboutCenteredTrio<Leading: View, Center: View, Trailing: View, Ornament: View>: View {
    let gap: CGFloat
    @ViewBuilder let leading: Leading
    @ViewBuilder let center: Center
    @ViewBuilder let trailing: Trailing
    @ViewBuilder let ornament: Ornament

    var body: some View {
        HStack(spacing: gap) {
            leading
                .fixedSize(horizontal: true, vertical: false)
                .frame(maxWidth: .infinity, alignment: .trailing)
            ornament
            center
                .fixedSize(horizontal: true, vertical: false)
            ornament
            trailing
                .fixedSize(horizontal: true, vertical: false)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// 左右各占相同宽度，装饰独立叠放在中线，不被两侧字符串长度推移。
private struct AboutCenteredPair<Leading: View, Trailing: View, Ornament: View>: View {
    let gap: CGFloat
    @ViewBuilder let leading: Leading
    @ViewBuilder let trailing: Trailing
    @ViewBuilder let ornament: Ornament

    var body: some View {
        HStack(spacing: 0) {
            leading.frame(maxWidth: .infinity, alignment: .trailing).padding(.trailing, gap)
            trailing.frame(maxWidth: .infinity, alignment: .leading).padding(.leading, gap)
        }
        .overlay { ornament.accessibilityHidden(true).allowsHitTesting(false) }
    }
}

private struct AboutFourPointStar: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: 12, y: 1))
        path.addCurve(to: CGPoint(x: 23, y: 12), control1: CGPoint(x: 13.25, y: 8.3), control2: CGPoint(x: 15.7, y: 10.75))
        path.addCurve(to: CGPoint(x: 12, y: 23), control1: CGPoint(x: 15.7, y: 13.25), control2: CGPoint(x: 13.25, y: 15.7))
        path.addCurve(to: CGPoint(x: 1, y: 12), control1: CGPoint(x: 10.75, y: 15.7), control2: CGPoint(x: 8.3, y: 13.25))
        path.addCurve(to: CGPoint(x: 12, y: 1), control1: CGPoint(x: 8.3, y: 10.75), control2: CGPoint(x: 10.75, y: 8.3))
        path.closeSubpath()
        return path.applying(CGAffineTransform(scaleX: rect.width / 24, y: rect.height / 24))
    }
}

private struct AboutWaveform: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        for (index, height) in [CGFloat(2), 8, 14, 8, 2].enumerated() {
            let x = (3 + CGFloat(index) * 6) * rect.width / 30
            path.move(to: CGPoint(x: x, y: (10 - height / 2) * rect.height / 20))
            path.addLine(to: CGPoint(x: x, y: (10 + height / 2) * rect.height / 20))
        }
        return path
    }
}

/// 展示应用许可协议原文，支持文本选择与动态字号。
struct LicenseFullView: View {
    @Environment(\.dismiss) private var dismiss
    var title: String = "GNU GPL V3"

    private var licenseText: String {
        if let url = Bundle.main.url(forResource: "LICENSE", withExtension: "txt"),
           let data = try? String(contentsOf: url, encoding: .utf8) {
            return data
        }
        return "无法加载许可文件。"
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                licenceHeading

                Rectangle()
                    .fill(NeiroTheme.accentText.opacity(0.3))
                    .frame(width: 28, height: 1)
                    .accessibilityHidden(true)
                    .padding(.vertical, 18)

                Text(licenseText)
                    .font(.system(.body, design: .monospaced))
                    .foregroundStyle(NeiroTheme.textPrimary)
                    .textSelection(.enabled)
                    .lineSpacing(4)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 20)
            .padding(.top, TransparentHeaderStyle.primary.slotHeight)
            .miniPlayerContentPadding()
        }
        .scrollIndicators(.hidden)
        .transparentHeader(.primary, title) { dismiss() }
        .background(NeiroTheme.background)
    }

    private var licenceHeading: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Copyright © 2026 Aizawa")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(NeiroTheme.textPrimary)

            Text("本程序为自由软件：你可以依据自由软件基金会发布的 GNU 通用公共许可证条款重新分发和／或修改它，可以采用第 3 版或（按你的选择）任何更新版本。")
                .font(.system(size: 15))
                .foregroundStyle(NeiroTheme.textSecondary)
                .lineSpacing(7)
                .fixedSize(horizontal: false, vertical: true)

            Text("本程序不提供任何担保，在法律允许的范围内按“原样”提供。")
                .font(.system(size: 15))
                .foregroundStyle(NeiroTheme.textSecondary)
                .lineSpacing(7)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
