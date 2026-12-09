import Foundation

/// 按音轨身份、完成状态和播放位置判断是否适合续播。
/// 无音轨 hash、已完成、播放不足五秒或距结尾不足十秒时不恢复；多项条件按固定优先级判定。
struct ResumeEligibilityPolicy: Sendable {
    static let minPosition: Double = 5
    static let minRemaining: Double = 10

    /// 按固定优先级判定当前播放是否具备续播资格，返回 `.eligible` 或首个命中的 `.ineligible(reason)`。
    /// 判定顺序：已完成 > 缺失 `trackHash` > 位置不足 5 秒（`minPosition`） > 距结尾不足 10 秒（`minRemaining`）。
    /// `duration <= 0` 视为未知总长，跳过末尾余量判定。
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
