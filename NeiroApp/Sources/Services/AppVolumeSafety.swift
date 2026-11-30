import Foundation

enum GainChangeResult: Equatable {
    case applied
    case requiresConfirmation
    case rejected
}

/// Session-only consent for positive PCM gain, independent of the input gesture.
/// This is an interaction safeguard, not a claim about headphone sound pressure.
struct AppVolumeSafety {
    private(set) var confirmedPositiveGain = false

    func requiresConfirmation(gainDB: Float) -> Bool {
        gainDB.isFinite && gainDB > 0 && !confirmedPositiveGain
    }

    mutating func confirmPositiveGain() {
        confirmedPositiveGain = true
    }
}
