import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// 播放器时间轴纵向精细拖拽档位：手指垂直偏离轨道越多，水平灵敏度越精细，便于在长音频中秒级定位。
enum TimelineScrubPrecision: Equatable, Sendable {
    case normal
    case half
    case fine

    static let halfThreshold: CGFloat = 36
    static let fineThreshold: CGFloat = 76

    var speedMultiplier: Double {
        switch self {
        case .normal: return 1.0
        case .half: return 0.5
        case .fine: return 0.25
        }
    }

    static func precision(forVerticalDistance distance: CGFloat) -> TimelineScrubPrecision {
        let absDistance = abs(distance)
        if absDistance >= fineThreshold {
            return .fine
        }
        if absDistance >= halfThreshold {
            return .half
        }
        return .normal
    }
}

/// 跨时间轴复用的增量拖拽会话，确保切入精细档位时不发生进度条跳变。
struct TimelineScrubSession: Equatable, Sendable {
    private(set) var ratio: Double = 0
    private(set) var precision: TimelineScrubPrecision = .normal
    private var lastLocationX: CGFloat = 0
    private var anchorY: CGFloat = 0
    private var isActive = false

    mutating func begin(at point: CGPoint, initialRatio: Double, range: ClosedRange<Double> = 0...1) {
        let clamped = min(max(range.lowerBound, initialRatio), range.upperBound)
        ratio = clamped
        precision = .normal
        lastLocationX = point.x
        anchorY = point.y
        isActive = true
    }

    @discardableResult
    mutating func update(
        location: CGPoint,
        width: CGFloat,
        range: ClosedRange<Double> = 0...1
    ) -> (ratio: Double, precisionChanged: Bool) {
        guard isActive else {
            let initial = width > 0 ? Double(location.x / width) : 0
            begin(at: location, initialRatio: initial, range: range)
            return (ratio, false)
        }
        let nextPrecision = TimelineScrubPrecision.precision(forVerticalDistance: location.y - anchorY)
        let precisionChanged = nextPrecision != precision
        precision = nextPrecision
        if width > 0 {
            let deltaRatio = Double((location.x - lastLocationX) / width) * nextPrecision.speedMultiplier
            ratio = min(max(range.lowerBound, ratio + deltaRatio), range.upperBound)
        }
        lastLocationX = location.x
        return (ratio, precisionChanged)
    }

    mutating func reset() {
        ratio = 0
        precision = .normal
        lastLocationX = 0
        anchorY = 0
        isActive = false
    }
}

@MainActor
enum TimelineScrubHaptics {
    #if canImport(UIKit)
    private static let feedback = UISelectionFeedbackGenerator()
    #endif

    static func prepare() {
        #if canImport(UIKit)
        feedback.prepare()
        #endif
    }

    static func notifyPrecisionChanged() {
        #if canImport(UIKit)
        feedback.selectionChanged()
        feedback.prepare()
        #endif
    }
}
