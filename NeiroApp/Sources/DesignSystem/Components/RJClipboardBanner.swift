import SwiftUI
import Observation

/// 剪贴板中检测到的作品跳转协调器。
@MainActor @Observable
final class ClipboardWorkCoordinator {
    static let shared = ClipboardWorkCoordinator()
    static let settingsKey = "clipboardDetectionEnabled"

    var detectedWork: Work?
    var detectedMatch: RJMatchResult?
    var isBannerVisible = false

    @ObservationIgnored private var dismissTask: Task<Void, Never>?
    @ObservationIgnored private var lastCheckedToken: String?
    @ObservationIgnored private var lastObservedChangeCount: Int = -1

    func checkClipboard(api: AsmrAPI) {
        let isEnabled = UserDefaults.standard.object(forKey: Self.settingsKey) as? Bool ?? true
        guard isEnabled else { return }

        let currentChangeCount = UIPasteboard.general.changeCount
        guard currentChangeCount != lastObservedChangeCount else { return }
        lastObservedChangeCount = currentChangeCount

        guard UIPasteboard.general.hasStrings else { return }
        guard let text = UIPasteboard.general.string else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 4096 else { return }
        if self.lastCheckedToken == trimmed { return }
        self.lastCheckedToken = trimmed

        guard let match = RJClipboardMatcher.match(trimmed) else { return }

        // 立即展示悬浮面板！无需等待网络请求，零延迟呈现
        self.present(match: match)

        // 后台异步预取完整作品元数据（若成功则无缝升级）
        Task { @MainActor in
            do {
                let work = try await api.getWork(id: match.id)
                guard self.detectedMatch?.id == match.id else { return }
                self.detectedWork = work
            } catch {
                // 弱网或外源作品无感知，不影响提示条呈现
            }
        }
    }

    func present(match: RJMatchResult) {
        dismissTask?.cancel()
        detectedWork = nil
        detectedMatch = match
        withAnimation(.easeInOut(duration: 0.2)) {
            isBannerVisible = true
        }
        dismissTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 4_500_000_000)
            guard !Task.isCancelled else { return }
            dismiss()
        }
    }

    func present(work: Work) {
        dismissTask?.cancel()
        detectedWork = work
        detectedMatch = RJMatchResult(id: work.id, rjCode: work.displayId, rawMatched: work.displayId)
        withAnimation(.easeInOut(duration: 0.2)) {
            isBannerVisible = true
        }
        dismissTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 4_500_000_000)
            guard !Task.isCancelled else { return }
            dismiss()
        }
    }

    func dismiss() {
        dismissTask?.cancel()
        withAnimation(.easeInOut(duration: 0.2)) {
            isBannerVisible = false
        }
        dismissTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 200_000_000)
            guard !Task.isCancelled else { return }
            if !isBannerVisible {
                detectedWork = nil
                detectedMatch = nil
                lastCheckedToken = nil
            }
        }
    }
}

/// 剪贴板 RJ 智能感知内嵌提示条（8pt 方形连续倒角，自适应浅色与深色材质）。
struct RJClipboardBanner: View {
    let rjCode: String
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 8) {
                // 左侧 14pt 绯红小图钉图标 + 等宽加粗 RJ 号
                HStack(spacing: 6) {
                    Image(systemName: "pin.fill")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(NeiroTheme.accentCrimson)

                    Text(rjCode)
                        .font(.system(size: 13, weight: .bold, design: .monospaced))
                        .foregroundStyle(NeiroTheme.textPrimary)
                }

                Spacer(minLength: 12)

                // 右侧提示文字固定为「打开」
                HStack(spacing: 4) {
                    Text(NeiroLocalization.string("打开"))
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(NeiroTheme.accentText)

                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(NeiroTheme.textTertiary)
                }
            }
            .padding(.horizontal, 14)
            .frame(height: 38)
            .frame(maxWidth: .infinity)
            .background(
                NeiroTheme.surface,
                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(NeiroTheme.hairline, lineWidth: 0.8)
            )
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
    }
}
