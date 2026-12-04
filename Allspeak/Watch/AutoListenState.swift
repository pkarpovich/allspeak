import Foundation

// A shift over `confirmThreshold` is shown only once a second match agrees:
// repeated music inside a scene matches the wrong place of the film with a
// trackTime that stays put while the clock runs (Clayface: +111, +102, +93 s
// over 17 s), and a true match advances with the clock. Smaller shifts show at
// once, because the false ones in the logs were all over 3 s and a third of the
// true small ones had no second match within 30 s.
struct AutoListenState: Equatable, Sendable {
    static let suggestionThreshold = 1.0
    static let confirmThreshold = 3.0
    static let confirmTolerance = 2.0
    static let confirmWindow: TimeInterval = 30
    // Auto-sync corrects a shift up to this size on its own. A bigger one is
    // almost always repeated audio in the film (+42 s on Wild Horse Nine) or the
    // first sync after the ads, so it stays a prompt.
    static let autoSyncLimit = 10.0
    // After an Undo the next false matches tend to come from the same place: on
    // Wild Horse Nine the false series lasted 82 s. Shifts are prompts meanwhile.
    static let undoPause: TimeInterval = 120

    struct Fix: Equatable, Sendable {
        let shift: Double
        let position: Double
    }

    var isOn = false
    var startedAt: Date?
    var lastMatch: FingerprintMatch?
    var suggestion: FingerprintMatch?
    var pending: FingerprintMatch?
    var error: String?
    var resumesOnActivation = false
    var correctionsPausedUntil: Date?
    var lastFix: Fix?

    mutating func receive(_ match: FingerprintMatch, delta: Double) {
        lastMatch = match
        let shift = abs(delta)
        if shift <= Self.suggestionThreshold {
            suggestion = nil
            pending = nil
        } else if shift <= Self.confirmThreshold {
            suggestion = match
            pending = nil
        } else if let pending, Self.agrees(pending, match) {
            suggestion = match
            self.pending = nil
        } else {
            suggestion = nil
            pending = match
        }
    }

    func correctsOnItsOwn(delta: Double, now: Date) -> Bool {
        guard abs(delta) <= Self.autoSyncLimit else { return false }
        guard let correctionsPausedUntil else { return true }
        return now >= correctionsPausedUntil
    }

    static func agrees(_ earlier: FingerprintMatch, _ later: FingerprintMatch) -> Bool {
        let elapsed = later.matchDate.timeIntervalSince(earlier.matchDate)
        guard elapsed >= 0, elapsed <= confirmWindow else { return false }
        return abs((later.trackTime - earlier.trackTime) - elapsed) <= confirmTolerance
    }

    static func delta(match: FingerprintMatch, interpolatedPosition: Double, now: Date) -> Double {
        match.trackTime + now.timeIntervalSince(match.matchDate) - interpolatedPosition
    }

    static func offsetText(_ delta: Double) -> String {
        let rounded = (delta * 10).rounded() / 10
        let normalized = rounded == 0 ? 0 : rounded
        return String(format: "%+.1f s", normalized)
    }

    static func elapsedText(_ seconds: TimeInterval) -> String {
        let total = max(Int(seconds), 0)
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    static func errorText(_ phase: ListenEvent.Phase) -> String? {
        switch phase {
        case .failed(let message): message
        case .interrupted: "interrupted"
        case .timedOut: "timed out"
        case .started, .matched, .noMatch, .cancelled: nil
        }
    }
}
