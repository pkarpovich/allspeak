import Foundation
import Testing
@testable import Allspeak

@Suite("AutoListenState")
struct AutoListenStateTests {
    private let t0 = Date(timeIntervalSince1970: 1_000_000)

    private func match(trackTime: Double, at seconds: TimeInterval) -> FingerprintMatch {
        FingerprintMatch(trackTime: trackTime, matchDate: t0.addingTimeInterval(seconds), chunkStart: 0)
    }

    @Test("delta adds time since the match and subtracts the position")
    func deltaComputation() {
        let delta = AutoListenState.delta(match: match(trackTime: 612.5, at: 4), interpolatedPosition: 611, now: t0.addingTimeInterval(5))
        #expect(abs(delta - 2.5) < 1e-9)
    }

    @Test(
        "offset text has a sign and one decimal",
        arguments: [
            (2.44, "+2.4 s"),
            (2.45, "+2.5 s"),
            (-1.8, "-1.8 s"),
            (-1.75, "-1.8 s"),
            (0, "+0.0 s"),
            (-0.04, "+0.0 s"),
            (0.04, "+0.0 s"),
            (12.0, "+12.0 s"),
        ]
    )
    func offsetText(delta: Double, expected: String) {
        #expect(AutoListenState.offsetText(delta) == expected)
    }

    @Test("a shift up to 3 s is suggested at once and a shift under 1 s clears it")
    func smallShiftsAreImmediate() {
        var state = AutoListenState(isOn: true)

        state.receive(match(trackTime: 100, at: 0), delta: -2.5)
        #expect(state.suggestion == match(trackTime: 100, at: 0))
        #expect(state.pending == nil)

        state.receive(match(trackTime: 105, at: 5), delta: 0.4)
        #expect(state.suggestion == nil)
        #expect(state.lastMatch == match(trackTime: 105, at: 5))
    }

    @Test("a shift over 3 s waits for a second match whose track time advanced with the clock")
    func largeShiftNeedsAgreement() {
        var state = AutoListenState(isOn: true)

        state.receive(match(trackTime: 4775.9, at: 0), delta: 111.4)
        #expect(state.suggestion == nil)
        #expect(state.pending == match(trackTime: 4775.9, at: 0))

        state.receive(match(trackTime: 4774.1, at: 7.4), delta: 102.2)
        #expect(state.suggestion == nil)
        #expect(state.pending == match(trackTime: 4774.1, at: 7.4))

        state.receive(match(trackTime: 3994.9, at: 20), delta: 28.0)
        state.receive(match(trackTime: 4000.1, at: 25.3), delta: 27.9)
        #expect(state.suggestion == match(trackTime: 4000.1, at: 25.3))
        #expect(state.pending == nil)
    }

    @Test("a stale match delivered after a freeze is dropped by the next live one")
    func staleMatchIsDropped() {
        var state = AutoListenState(isOn: true)

        state.receive(match(trackTime: 190.4, at: 0), delta: -20.7)
        #expect(state.suggestion == nil)

        state.receive(match(trackTime: 232.5, at: 19.9), delta: 1.6)
        #expect(state.suggestion == match(trackTime: 232.5, at: 19.9))
        #expect(state.pending == nil)
    }

    @Test("a waiting match expires after 30 s")
    func pendingExpires() {
        var state = AutoListenState(isOn: true)

        state.receive(match(trackTime: 100, at: 0), delta: 10)
        state.receive(match(trackTime: 135, at: 35), delta: 10)
        #expect(state.suggestion == nil)
        #expect(state.pending == match(trackTime: 135, at: 35))
    }

    @Test("agreement tolerates 2 s of drift between the two matches")
    func agreementTolerance() {
        #expect(AutoListenState.agrees(match(trackTime: 100, at: 0), match(trackTime: 111.9, at: 10)))
        #expect(!AutoListenState.agrees(match(trackTime: 100, at: 0), match(trackTime: 112.1, at: 10)))
        #expect(!AutoListenState.agrees(match(trackTime: 100, at: 10), match(trackTime: 90, at: 0)))
    }

    @Test("auto-sync corrects a shift up to 10 s on its own and leaves a bigger one to a prompt")
    func autoSyncLimit() {
        let state = AutoListenState(isOn: true)
        #expect(state.correctsOnItsOwn(delta: 1.2, now: t0))
        #expect(state.correctsOnItsOwn(delta: -10, now: t0))
        #expect(!state.correctsOnItsOwn(delta: 10.1, now: t0))
        #expect(!state.correctsOnItsOwn(delta: -42, now: t0))
    }

    @Test("after an undo auto-sync leaves every shift to a prompt until the pause ends")
    func autoSyncPausedAfterUndo() {
        var state = AutoListenState(isOn: true)
        state.correctionsPausedUntil = t0.addingTimeInterval(AutoListenState.undoPause)
        #expect(!state.correctsOnItsOwn(delta: 2, now: t0))
        #expect(!state.correctsOnItsOwn(delta: 2, now: t0.addingTimeInterval(119)))
        #expect(state.correctsOnItsOwn(delta: 2, now: t0.addingTimeInterval(120)))
    }
}
