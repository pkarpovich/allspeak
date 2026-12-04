import Foundation

struct PlaybackSnapshot: Sendable, Equatable, Codable {
    // Auto-sync moves the dub by playing it faster or slower for a while instead
    // of jumping, so no speech is skipped or repeated.
    struct Correction: Sendable, Equatable, Codable {
        static let step = 0.2

        let shift: Double
        let rate: Double
        let endsAt: Date

        init(shift: Double, rate: Double, endsAt: Date) {
            self.shift = shift
            self.rate = rate
            self.endsAt = endsAt
        }

        init(shift: Double, startedAt: Date) {
            let rate = 1 + (shift < 0 ? -Self.step : Self.step)
            self.init(shift: shift, rate: rate, endsAt: startedAt.addingTimeInterval(abs(shift) / Self.step))
        }

        var duration: TimeInterval { abs(shift) / abs(rate - 1) }
        var startedAt: Date { endsAt.addingTimeInterval(-duration) }

        func applied(at now: Date) -> Double {
            (rate - 1) * min(max(now.timeIntervalSince(startedAt), 0), duration)
        }

        func remaining(at now: Date) -> Double {
            shift - applied(at: now)
        }

        // A correction stopped early, as if it had been asked for only the part
        // it applied, so an Undo later takes back that part and no more.
        func stopped(at now: Date) -> Correction {
            Correction(shift: applied(at: now), rate: rate, endsAt: now)
        }
    }

    let sessionID: UUID
    let revision: Int
    let currentTime: Double
    let duration: Double
    let currentIndex: Int
    let isPlaying: Bool
    let serverDate: Date
    let activeTrackID: UUID?
    // Real system output volume on the phone (AVAudioSession.outputVolume) so
    // the watch Crown can start from - and stay in sync with - the one true
    // volume, including changes made via side buttons or the AirPods stem.
    let volume: Float?
    let correction: Correction?

    init(
        sessionID: UUID,
        revision: Int,
        currentTime: Double,
        duration: Double,
        currentIndex: Int,
        isPlaying: Bool,
        serverDate: Date,
        activeTrackID: UUID? = nil,
        volume: Float? = nil,
        correction: Correction? = nil
    ) {
        self.sessionID = sessionID
        self.revision = revision
        self.currentTime = currentTime
        self.duration = duration
        self.currentIndex = currentIndex
        self.isPlaying = isPlaying
        self.serverDate = serverDate
        self.activeTrackID = activeTrackID
        self.volume = volume
        self.correction = correction
    }

    private enum CodingKeys: String, CodingKey {
        case sessionID, revision, currentTime, duration, currentIndex, isPlaying, serverDate, activeTrackID, volume, correction
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.sessionID = try container.decode(UUID.self, forKey: .sessionID)
        self.revision = try container.decode(Int.self, forKey: .revision)
        self.currentTime = try container.decode(Double.self, forKey: .currentTime)
        self.duration = try container.decode(Double.self, forKey: .duration)
        self.currentIndex = try container.decode(Int.self, forKey: .currentIndex)
        self.isPlaying = try container.decode(Bool.self, forKey: .isPlaying)
        self.serverDate = try container.decode(Date.self, forKey: .serverDate)
        self.activeTrackID = try container.decodeIfPresent(UUID.self, forKey: .activeTrackID)
        self.volume = try container.decodeIfPresent(Float.self, forKey: .volume)
        self.correction = try container.decodeIfPresent(Correction.self, forKey: .correction)
    }

    static let empty = PlaybackSnapshot(
        sessionID: UUID(uuidString: "00000000-0000-0000-0000-000000000000")!,
        revision: 0,
        currentTime: 0,
        duration: 0,
        currentIndex: 0,
        isPlaying: false,
        serverDate: Date(timeIntervalSince1970: 0),
        activeTrackID: nil,
        volume: nil,
        correction: nil
    )
}
