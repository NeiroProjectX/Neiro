import SwiftUI

/// 在首次布局中测量固有尺寸并限制视口，避免依赖上一帧高度。
struct FittingViewportLayout: Layout {
    let maximumWidth: CGFloat
    let maximumHeight: CGFloat
    var minimumWidth: CGFloat = 0
    var minimumHeight: CGFloat = 0

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let content = subviews.first else { return .zero }
        let proposedWidth = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? maximumWidth
        let width = max(minimumWidth, min(maximumWidth, proposedWidth))
        let natural = content.sizeThatFits(ProposedViewSize(width: width, height: nil))
        let heightLimit = maximumHeight.isFinite ? max(minimumHeight, maximumHeight) : .infinity
        return CGSize(width: natural.width, height: min(natural.height, heightLimit))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, anchor: .topLeading, proposal: ProposedViewSize(bounds.size))
    }
}
