import Foundation

enum SleepTimerState: Equatable {
    case inactive
    case countdown(deadline: Date, finishCurrentTrack: Bool)
    case waitingForTrackEnd(trackID: String, deadlineElapsed: Bool)

    enum ExpirationAction {
        case none, waitForTrackEnd, stop
    }

    var deadline: Date? {
        if case .countdown(let deadline, _) = self { return deadline }
        return nil
    }

    var finishCurrentTrack: Bool {
        switch self {
        case .inactive: return false
        case .countdown(_, let finish): return finish
        case .waitingForTrackEnd: return true
        }
    }

    var isWaitingForTrackEnd: Bool {
        if case .waitingForTrackEnd = self { return true }
        return false
    }

    /// 计算睡眠淡出音量增益（人耳对数曲线：最后 60 秒从 1.0 平滑衰减至 0.01 / -40dB）。
    /// 若不处于最后 60 秒或已开启播完当前曲目，返回 1.0。
    func fadeGain(at now: Date) -> Double {
        guard case .countdown(let deadline, let finish) = self, !finish else { return 1.0 }
        let remaining = deadline.timeIntervalSince(now)
        guard remaining < 60.0 else { return 1.0 }
        guard remaining > 0 else { return 0.01 }
        return pow(10.0, (-40.0 * (1.0 - remaining / 60.0)) / 20.0)
    }

    mutating func expire(at now: Date, currentTrackID: String?) -> ExpirationAction {
        guard case .countdown(let deadline, let finish) = self, now >= deadline else { return .none }
        if finish, let currentTrackID {
            self = .waitingForTrackEnd(trackID: currentTrackID, deadlineElapsed: true)
            return .waitForTrackEnd
        }
        self = .inactive
        return .stop
    }

    func shouldStopAtTrackEnd(trackID: String) -> Bool {
        if case .waitingForTrackEnd(let targetID, _) = self { return targetID == trackID }
        return false
    }

    mutating func trackWillChange(at now: Date) {
        if isWaitingForTrackEnd || deadline.map({ $0 <= now }) == true {
            self = .inactive
        }
    }
}
