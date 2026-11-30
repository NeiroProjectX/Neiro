import Foundation

/// 按音轨身份、完成状态和播放位置判断是否适合续播。
/// 无音轨 hash、已完成、播放不足五秒或距结尾不足十秒时不恢复；多项条件按固定优先级判定。
struct ResumeEligibilityPolicy: Sendable {
    static let minPosition: Double = 5
    static let minRemaining: Double = 10

    /// 判定继续收听资格。
    ///
    /// - Parameters:
    ///   - position: 当前播放位置（秒）。
    ///   - duration: 音轨总时长（秒）；<=0 视为未知，跳过 nearEnd 判定。
    ///   - trackHash: 音轨 hash；nil 或空视为缺失。
    ///   - isCompleted: 是否已完成（接近结尾清除断点后的标记）。
    /// - Returns: `.eligible` 或 `.ineligible(reason)`。
    func evaluate(position: Double,
                  duration: Double,
                  trackHash: String?,
                  isCompleted: Bool) -> ResumeEligibility {
        if isCompleted {
            return .ineligible(reason: .completed)
        }
        if trackHash == nil || trackHash?.isEmpty == true {
            return .ineligible(reason: .missingTrackHash)
        }
        if position < Self.minPosition {
            return .ineligible(reason: .positionTooShort)
        }
        if duration > 0, duration - position < Self.minRemaining, duration - position >= 0 {
            return .ineligible(reason: .nearEnd)
        }
        return .eligible
    }
}

/// 继续收听资格结果。
enum ResumeEligibility: Sendable, Equatable {
    case eligible
    case ineligible(reason: IneligibilityReason)
}

/// 不符合继续收听资格的原因。
enum IneligibilityReason: Sendable, Equatable {
    case completed
    case missingTrackHash
    case positionTooShort
    case nearEnd
}
