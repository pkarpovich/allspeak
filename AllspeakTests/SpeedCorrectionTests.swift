import Foundation
import Testing
@testable import Allspeak

@Suite("Speed correction")
@MainActor
struct SpeedCorrectionTests {
    private let start = Date(timeIntervalSince1970: 1_000_000)

    @Test("a forward shift plays at 1.2x and a backward one at 0.8x, 1 s of shift per 5 s")
    func rateAndDuration() {
        let forward = PlaybackSnapshot.Correction(shift: 2, startedAt: start)
        #expect(forward.rate == 1.2)
        #expect(abs(forward.duration - 10) < 1e-9)
        #expect(forward.endsAt == start.addingTimeInterval(10))

        let backward = PlaybackSnapshot.Correction(shift: -1.5, startedAt: start)
        #expect(abs(backward.rate - 0.8) < 1e-9)
        #expect(abs(backward.duration - 7.5) < 1e-9)
    }

    @Test("the applied part grows with time and stops at the shift")
    func appliedAndRemaining() {
        let correction = PlaybackSnapshot.Correction(shift: -2, startedAt: start)
        #expect(correction.applied(at: start.addingTimeInterval(-3)) == 0)
        #expect(abs(correction.applied(at: start.addingTimeInterval(5)) + 1) < 1e-9)
        #expect(abs(correction.remaining(at: start.addingTimeInterval(5)) + 1) < 1e-9)
        #expect(abs(correction.applied(at: start.addingTimeInterval(60)) + 2) < 1e-9)
        #expect(abs(correction.remaining(at: start.addingTimeInterval(60))) < 1e-9)
    }

    @Test("the watch position gains what a running correction applied since the anchor")
    func interpolationFollowsCorrection() {
        let anchor: WatchSessionClient.ProgressAnchor = (currentTime: 30, serverDate: start, isPlaying: true, duration: 600)
        let correction = PlaybackSnapshot.Correction(shift: 2, startedAt: start)
        let during = WatchSessionClient.interpolatedTime(anchor: anchor, now: start.addingTimeInterval(5), correction: correction)
        let after = WatchSessionClient.interpolatedTime(anchor: anchor, now: start.addingTimeInterval(20), correction: correction)
        #expect(abs(during - 36) < 1e-9)
        #expect(abs(after - 52) < 1e-9)
    }

    @Test("an anchor taken during a correction counts only the part applied after it")
    func interpolationFromMidCorrectionAnchor() {
        let correction = PlaybackSnapshot.Correction(shift: 2, startedAt: start)
        let anchor: WatchSessionClient.ProgressAnchor = (currentTime: 36, serverDate: start.addingTimeInterval(5), isPlaying: true, duration: 600)
        let after = WatchSessionClient.interpolatedTime(anchor: anchor, now: start.addingTimeInterval(20), correction: correction)
        #expect(abs(after - 52) < 1e-9)
    }
}
