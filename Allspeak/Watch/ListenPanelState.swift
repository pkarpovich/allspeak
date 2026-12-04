import Foundation

struct ListenPanelState: Equatable, Sendable {
    enum SourceStatus: Equatable, Sendable {
        case idle
        case listening(since: Date)
        case matched(FingerprintMatch)
        case noMatch
        case timedOut
        case interrupted
        case failed(String)
        case cancelled
    }

    struct ShownMatch: Equatable, Sendable {
        let source: ListenSource
        let match: FingerprintMatch
    }

    enum Outcome: Equatable, Sendable {
        case matched
        case noMatch
    }

    enum Phase: Equatable, Sendable {
        case idle
        case listening
        case match(ShownMatch)
        case applied(ShownMatch)
    }

    private(set) var phone: SourceStatus = .idle
    private(set) var watch: SourceStatus = .idle
    private(set) var shownMatch: ShownMatch?
    private(set) var applying = false
    private(set) var applied = false

    var phase: Phase {
        if let shownMatch {
            return applied ? .applied(shownMatch) : .match(shownMatch)
        }
        return isListening ? .listening : .idle
    }

    var isListening: Bool {
        phone.isListening || watch.isListening
    }

    var outcome: Outcome? {
        if shownMatch != nil { return .matched }
        if isListening { return nil }
        let statuses = [phone, watch]
        if statuses.contains(.cancelled) { return nil }
        guard statuses.contains(where: \.isUnsuccessfulEnd) else { return nil }
        return .noMatch
    }

    func status(for source: ListenSource) -> SourceStatus {
        switch source {
        case .phone: phone
        case .watch: watch
        }
    }

    mutating func start(now: Date) {
        phone = .listening(since: now)
        watch = .listening(since: now)
        shownMatch = nil
        applying = false
        applied = false
    }

    mutating func receive(source: ListenSource, event: ListenEvent, now: Date) {
        guard accepts(event, from: source) else { return }
        let next = Self.status(for: event.phase, listenSeconds: event.listenSeconds, now: now)
        setStatus(next, for: source)
        guard case .matched(let match) = event.phase, shownMatch == nil else { return }
        shownMatch = ShownMatch(source: source, match: match)
    }

    mutating func beginApply() {
        guard shownMatch != nil, !applied else { return }
        applying = true
    }

    mutating func applySucceeded(_ match: ShownMatch) {
        guard shownMatch == match, applying else { return }
        applying = false
        applied = true
    }

    mutating func applyFailed(_ match: ShownMatch) {
        guard shownMatch == match else { return }
        applying = false
        applied = false
    }

    mutating func dismiss() {
        self = ListenPanelState()
    }

    func delta(interpolatedPosition: Double, now: Date) -> Double? {
        guard let match = shownMatch?.match else { return nil }
        return Self.delta(match: match, interpolatedPosition: interpolatedPosition, now: now)
    }

    func statusText(for source: ListenSource, interpolatedPosition: Double, now: Date) -> String {
        switch status(for: source) {
        case .idle:
            return ""
        case .listening(let since):
            return "listening \(Self.elapsedText(now.timeIntervalSince(since)))"
        case .matched(let match):
            let delta = Self.delta(match: match, interpolatedPosition: interpolatedPosition, now: now)
            return "found \(Self.offsetText(delta))"
        case .noMatch, .timedOut:
            return "no match"
        case .interrupted:
            return "interrupted"
        case .failed(let message):
            return "error: \(message)"
        case .cancelled:
            return "stopped"
        }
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

    private func accepts(_ event: ListenEvent, from source: ListenSource) -> Bool {
        let current = status(for: source)
        if current.isListening { return true }
        guard source == .phone, current == .timedOut, case .matched = event.phase else { return false }
        return true
    }

    private mutating func setStatus(_ status: SourceStatus, for source: ListenSource) {
        switch source {
        case .phone: phone = status
        case .watch: watch = status
        }
    }

    private static func status(for phase: ListenEvent.Phase, listenSeconds: Double, now: Date) -> SourceStatus {
        switch phase {
        case .started: .listening(since: now.addingTimeInterval(-listenSeconds))
        case .matched(let match): .matched(match)
        case .noMatch: .noMatch
        case .timedOut: .timedOut
        case .cancelled: .cancelled
        case .interrupted: .interrupted
        case .failed(let message): .failed(message)
        }
    }
}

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

    static func errorText(_ phase: ListenEvent.Phase) -> String? {
        switch phase {
        case .failed(let message): message
        case .interrupted: "interrupted"
        case .timedOut: "timed out"
        case .started, .matched, .noMatch, .cancelled: nil
        }
    }
}

extension ListenPanelState.SourceStatus {
    var isListening: Bool {
        guard case .listening = self else { return false }
        return true
    }

    var isUnsuccessfulEnd: Bool {
        switch self {
        case .noMatch, .timedOut, .interrupted, .failed: true
        case .idle, .listening, .matched, .cancelled: false
        }
    }
}
