import CoreGraphics
import SwiftUI

/// 全屏播放器大封面至迷你头栏缩略图的插值几何模型。
struct PlayerArtworkMorphGeometry: Equatable {
    /// 大封面未施加任何变换时的布局框（在播放器命名坐标系中测量）。
    let heroFrame: CGRect
    /// 迷你头栏缩略图槽位的布局框（同一坐标系）。
    let slotFrame: CGRect
    /// 形变进度 0...1；0 为纯大封面态，1 为已贴合槽位。
    let progress: CGFloat

    /// 大封面起始圆角（与 `artwork(metrics:morph:)` 的 12 一致）。
    static let heroCornerRadius: CGFloat = 12
    /// 迷你头栏槽位圆角（与 `miniArtworkHeader` 的 8 一致）。
    static let slotCornerRadius: CGFloat = 8
    /// 头栏整体滑入量：大封面的横向插值终点与它对齐，保证硬交接点 x 完全一致。
    static let headerSlideIn: CGFloat = 16

    private static let minDimension: CGFloat = 1

    init(hero: CGRect, slot: CGRect, progress: CGFloat) {
        self.heroFrame = hero
        self.slotFrame = slot
        self.progress = min(1, max(0, progress))
        self.scale = Self.resolveScale(hero: hero, slot: slot, progress: self.progress)
    }

    /// 当前缩放（构造时算好，避免每帧重复求商）。`offset` 在 SwiftUI 中不受
    /// `scaleEffect` 影响（作用于父坐标系），因此「缩放 + 位移」两个插值正好把
    /// 中心点线性送到槽位中心。
    let scale: CGFloat

    /// 几何是否可用于形变。任一框无效时保持原位静止。
    var isUsable: Bool {
        heroFrame.width > Self.minDimension && heroFrame.height > Self.minDimension
            && slotFrame.width > Self.minDimension && slotFrame.height > Self.minDimension
    }

    /// 起点与终点中心的位移差。
    private var centerDelta: CGSize {
        CGSize(width: slotFrame.midX - heroFrame.midX,
               height: slotFrame.midY - heroFrame.midY)
    }

    /// 终点缩放：按宽高比取较小者，保证形变末段大封面的可视框**完整落入**槽位内
    /// （大封面是 4:3、槽位是 1:1 正方形，只按宽度比会在高度上超出）。
    private static func resolveScale(hero: CGRect, slot: CGRect, progress: CGFloat) -> CGFloat {
        let usable = hero.width > minDimension && hero.height > minDimension
            && slot.width > minDimension && slot.height > minDimension
        guard usable else { return 1 }
        let endScale = min(slot.width / hero.width, slot.height / hero.height)
        return 1 - (1 - endScale) * progress
    }

    /// 终点状态下大封面的显示尺寸。
    var finalContentSize: CGSize {
        guard isUsable else { return heroFrame.size }
        let endScale = min(slotFrame.width / heroFrame.width, slotFrame.height / heroFrame.height)
        return CGSize(width: heroFrame.width * endScale, height: heroFrame.height * endScale)
    }

    /// 当前位移。几何不可用时恒为零位移，避免测量未就绪时把封面甩到屏幕外。
    var offset: CGSize {
        guard isUsable else { return .zero }
        return CGSize(width: centerDelta.width * progress,
                      height: centerDelta.height * progress)
    }

    /// 当前圆角：12pt → 8pt，让形变末段的卡片感与头栏一致。
    var cornerRadius: CGFloat {
        Self.heroCornerRadius
            - (Self.heroCornerRadius - Self.slotCornerRadius) * progress
    }

    /// 硬交接阈值：进度到 1 才切换可见性，此时两框已重合。
    var hasReachedSlot: Bool { progress >= 1 }
}

// MARK: - 形变基准框的偏好键

/// 大封面布局框（测量点必须放在 `scaleEffect/offset` 之前，否则量到的是变换后的框）。
struct HeroArtworkFrameKey: PreferenceKey {
    static let defaultValue: CGRect = .zero
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
        let next = nextValue()
        if next != .zero { value = next }
    }
}

/// 迷你头栏缩略图槽位的布局框。
struct MiniArtworkSlotFrameKey: PreferenceKey {
    static let defaultValue: CGRect = .zero
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
        let next = nextValue()
        if next != .zero { value = next }
    }
}
