import Foundation

// MARK: - Wire protocol contract
//
// This file is the contract between the iOS host (`Allspeak`) and the
// watchOS remote (`AllspeakWatch`). The types and their property-list
// encodings MUST stay binary-compatible between the two targets that share
// this source file — if you change a type here, both apps need to be
// reinstalled together. The in-payload `revision` field on SessionMetadata
// orders snapshots against the metadata they belong to.
//
// Commands (Watch -> iPhone):
//
//   .play, .pause, .togglePlayPause   transport-style controls
//   .skip(seconds:)                   ±0.5s / ±3s coalesced taps
//   .seek(time:)                      tap-on-cue jumps
//   .switchTrack(id:)                 swap active AudioTrack on the host
//                                     session (preserves currentTime +
//                                     isPlaying; ~100-300ms reload gap)
//   .setVolume(Float)                 watch Digital Crown -> AVAudioPlayer
//                                     volume (0...1, clamped); throttled
//                                     trailing-edge on the watch side
//   .requestSession                   sent by the watch when its session
//                                     activates (a relaunch after a crash
//                                     included): the phone re-sends the active
//                                     session's metadata context, or the
//                                     session-ended signal when it has none,
//                                     and replies with the current snapshot
//   .listenEvent(ListenUpdate)        a phase of the watch's own listener
//                                     (source watch); the phone only logs it
//   .applySync(sessionID:,            seek to a match: the phone computes
//              trackTime:,            trackTime + (now - matchDate) +
//              matchDate:, source:,   outputLatency and seeks with the sync
//              sha256:, listenID:)    source, only when sessionID is still the
//                                     active session and sha256 its fingerprint;
//                                     listenID (optional) names the watch listen
//                                     whose match is applied, for the log
//   .autoSync(sessionID:, trackTime:,  the same target, reached by playing the
//             matchDate:, sha256:,     dub at 1.2x or 0.8x until the shift is
//             listenID:, sentAt:)      made up; replaces a running correction.
//                                     The phone drops one older than 15 s or
//                                     not newer than the last it processed,
//                                     and judges the shift itself (1-10 s)
//   .undoSync(sessionID:)              jump back by what the last correction
//                                     applied
//   .watchDownload(WatchDownloadEvent) a step of getting the subtitle or the
//                                     fingerprint on the watch; the phone logs
//                                     it and drops its transfer of a file the
//                                     watch already has
//   .requestFile(kind:, sha256:)      the watch lacks this file: the phone sends
//                                     it with transferFile
//   .watchSamples(WatchListenTelemetry) memory and device samples taken during
//                                     one watch listen; the phone only logs them
//   .watchAborted(WatchListenTelemetry) a watch listen whose process died before
//                                     it finished, found on the next launch
//   .syncMark(SyncMark)               the user marked the dub on the watch as out
//                                     of sync or as a bad stretch of the track
//                                     (kind), at the flag tap; the phone only
//                                     logs it
//   .watchState(WatchStateEvent)      a watch app state change or an extended
//                                     runtime session callback during listen all
//                                     film; the phone only logs it
//   .contextReceipt(ContextReceipt)   the watch received a metadata context;
//                                     the phone logs how long it took
//
// Metadata (iPhone -> Watch) carries the full track list so the watch
// can render its TrackListView without a separate request:
//
//   SessionMetadata.tracks: [TrackInfo]   (id + label, ordered by sortOrder)
//   SessionMetadata.activeTrackID: UUID?  (nil only for legacy single-track
//                                          sessions still on the v1 store)
//   SessionMetadata.serverDate: Date?     (wall-clock anchor for the watch's
//                                          progress extrapolation; decodeIfPresent,
//                                          nil from older builds without an anchor)
//   SessionMetadata.fingerprintSHA: String?  (sha256 of the session's ShazamKit
//                                             catalog; decodeIfPresent, nil when
//                                             the session has none or the build
//                                             predates cinema listen)
//   SessionMetadata.catalogID: UUID?         (allspeak-catalog session id and the
//   SessionMetadata.subtitleSHA: String?      sha256 of its subtitle; the watch
//                                             gets the subtitle and the
//                                             fingerprint by these, see
//                                             WatchCatalogDownloader)
//   SessionMetadata.correction: Correction?  (the running auto-sync correction,
//                                             as in PlaybackSnapshot; nil when none)
//   SessionMetadata.ack: CommandAck?         (sentAt of the last autoSync the
//                                             phone processed and whether it
//                                             started a correction; the answer
//                                             to a command that has no reply)
//
// Transports (one-way arrows reflect actual reachability semantics):
//
//   iPhone --updateApplicationContext--> Watch   SessionMetadata
//       small, latest-state-wins; replaces any previously delivered context.
//       Rebroadcast on every switchTrack so the watch checkmark stays in
//       sync with the iPhone-side selection, and on playback state changes
//       (play/pause/seek/skip) so the latest-wins serverDate anchor is
//       fresh on the watch's next wake; also after each autoSync and once a
//       minute while playing.
//
//   iPhone --sendMessage (no reply)-----> Watch   PlaybackSnapshot
//       fire-and-forget, 1Hz while reachable + playing; dropped silently
//       when watch is asleep or out of range
//
//   Watch  --transferUserInfo-----------> iPhone  WatchCommand
//       .autoSync and the log-only .listenEvent, .watchDownload,
//       .watchSamples, .watchAborted, .syncMark, .watchState,
//       .contextReceipt; queued while the phone is unreachable and delivered
//       in order later, so each carries its own date. The one channel that
//       works with the wrist down: on Violent Night 2 it delivered all 2628
//       reports, p99 0.25 s, while sendMessage reached 8 of 578 autoSyncs.
//       The queue can also hold items for days, hence the age checks.
//
//   Watch  --sendMessage (with reply)---> iPhone  WatchCommand
//       user taps only: the watch app is on screen, so the phone is
//       reachable. The watch is reachable only in the foreground or a
//       workout, never in our wrist-down background, so nothing the watch
//       sends on its own may use it. The reply payload is a
//       PlaybackSnapshot so the watch stays fresh after every user action;
//       applySync and undoSync reply with PlaybackSnapshot.empty when they
//       did nothing
//
// Wrapper dictionary shape (see WirePayloadKey / WirePayloadKind):
//
//   ["kind": "<command|snapshot|metadata>", "payload": <Data: JSON>]
//
// The JSON-inside-Data wrapper exists because WCSession dictionaries are
// property-list-only (no nested Codable), and a single discriminator key
// lets the receiver route to the correct decoder without sniffing fields.
//
//   iPhone --transferFile--------------> Watch   subtitle, fingerprint
//       whole files with WatchFileTransfer metadata, at import and on
//       requestFile; the system picks the delivery moment
//
// Adding a new command:
//   1. Add a case to `WatchCommand` + its `Kind` discriminator.
//   2. Extend the encode/decode switches above with the new associated
//      values and CodingKeys.
//   3. Extend `WatchSessionHost.dispatch(_:)` (iOS) to dispatch it to the
//      `PlaybackCoordinator`.
//   4. Pick the channel by whether a user tap sends it: a tap goes through
//      `WatchSessionClient.send(_:)` (sendMessage), anything the watch sends
//      on its own goes through `report(_:)` (transferUserInfo) with its own
//      date, and the phone answers it in the metadata context.
//   5. Old binaries will throw `DecodingError` on the unknown kind, which
//      is acceptable — the watch retries on next user tap.

enum WatchCommand: Codable, Equatable, Sendable {
    case play
    case pause
    case togglePlayPause
    case skip(seconds: Double)
    case seek(time: Double)
    case switchTrack(id: UUID)
    case setVolume(Float)
    case requestSession
    case listenEvent(ListenUpdate)
    case applySync(sessionID: UUID, trackTime: Double, matchDate: Date, source: ListenSource, sha256: String, listenID: UUID? = nil)
    case autoSync(sessionID: UUID, trackTime: Double, matchDate: Date, sha256: String, listenID: UUID?, sentAt: Date)
    case undoSync(sessionID: UUID)
    case watchDownload(WatchDownloadEvent)
    case requestFile(kind: WatchDownloadEvent.Kind, sha256: String)
    case watchSamples(WatchListenTelemetry)
    case watchAborted(WatchListenTelemetry)
    case syncMark(SyncMark)
    case watchState(WatchStateEvent)
    case contextReceipt(ContextReceipt)

    private enum CodingKeys: String, CodingKey {
        case kind
        case seconds
        case time
        case trackID
        case volume
        case sessionID
        case sha256
        case update
        case trackTime
        case matchDate
        case source
        case listenID
        case download
        case telemetry
        case mark
        case state
        case fileKind
        case sentAt
        case receipt
    }

    private enum Kind: String, Codable {
        case play
        case pause
        case togglePlayPause
        case skip
        case seek
        case switchTrack
        case setVolume
        case requestSession
        case listenEvent
        case applySync
        case autoSync
        case undoSync
        case watchDownload
        case requestFile
        case watchSamples
        case watchAborted
        case syncMark
        case watchState
        case contextReceipt
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .play:
            try container.encode(Kind.play, forKey: .kind)
        case .pause:
            try container.encode(Kind.pause, forKey: .kind)
        case .togglePlayPause:
            try container.encode(Kind.togglePlayPause, forKey: .kind)
        case .skip(let seconds):
            try container.encode(Kind.skip, forKey: .kind)
            try container.encode(seconds, forKey: .seconds)
        case .seek(let time):
            try container.encode(Kind.seek, forKey: .kind)
            try container.encode(time, forKey: .time)
        case .switchTrack(let id):
            try container.encode(Kind.switchTrack, forKey: .kind)
            try container.encode(id, forKey: .trackID)
        case .setVolume(let volume):
            try container.encode(Kind.setVolume, forKey: .kind)
            try container.encode(volume, forKey: .volume)
        case .requestSession:
            try container.encode(Kind.requestSession, forKey: .kind)
        case .listenEvent(let update):
            try container.encode(Kind.listenEvent, forKey: .kind)
            try container.encode(update, forKey: .update)
        case .applySync(let sessionID, let trackTime, let matchDate, let source, let sha256, let listenID):
            try container.encode(Kind.applySync, forKey: .kind)
            try container.encode(sessionID, forKey: .sessionID)
            try container.encode(trackTime, forKey: .trackTime)
            try container.encode(matchDate, forKey: .matchDate)
            try container.encode(source, forKey: .source)
            try container.encode(sha256, forKey: .sha256)
            try container.encodeIfPresent(listenID, forKey: .listenID)
        case .autoSync(let sessionID, let trackTime, let matchDate, let sha256, let listenID, let sentAt):
            try container.encode(Kind.autoSync, forKey: .kind)
            try container.encode(sessionID, forKey: .sessionID)
            try container.encode(trackTime, forKey: .trackTime)
            try container.encode(matchDate, forKey: .matchDate)
            try container.encode(sha256, forKey: .sha256)
            try container.encodeIfPresent(listenID, forKey: .listenID)
            try container.encode(sentAt, forKey: .sentAt)
        case .undoSync(let sessionID):
            try container.encode(Kind.undoSync, forKey: .kind)
            try container.encode(sessionID, forKey: .sessionID)
        case .watchDownload(let event):
            try container.encode(Kind.watchDownload, forKey: .kind)
            try container.encode(event, forKey: .download)
        case .requestFile(let kind, let sha256):
            try container.encode(Kind.requestFile, forKey: .kind)
            try container.encode(kind, forKey: .fileKind)
            try container.encode(sha256, forKey: .sha256)
        case .watchSamples(let telemetry):
            try container.encode(Kind.watchSamples, forKey: .kind)
            try container.encode(telemetry, forKey: .telemetry)
        case .watchAborted(let telemetry):
            try container.encode(Kind.watchAborted, forKey: .kind)
            try container.encode(telemetry, forKey: .telemetry)
        case .syncMark(let mark):
            try container.encode(Kind.syncMark, forKey: .kind)
            try container.encode(mark, forKey: .mark)
        case .watchState(let event):
            try container.encode(Kind.watchState, forKey: .kind)
            try container.encode(event, forKey: .state)
        case .contextReceipt(let receipt):
            try container.encode(Kind.contextReceipt, forKey: .kind)
            try container.encode(receipt, forKey: .receipt)
        }
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(Kind.self, forKey: .kind)
        switch kind {
        case .play:
            self = .play
        case .pause:
            self = .pause
        case .togglePlayPause:
            self = .togglePlayPause
        case .skip:
            self = .skip(seconds: try container.decode(Double.self, forKey: .seconds))
        case .seek:
            self = .seek(time: try container.decode(Double.self, forKey: .time))
        case .switchTrack:
            self = .switchTrack(id: try container.decode(UUID.self, forKey: .trackID))
        case .setVolume:
            self = .setVolume(try container.decode(Float.self, forKey: .volume))
        case .requestSession:
            self = .requestSession
        case .listenEvent:
            self = .listenEvent(try container.decode(ListenUpdate.self, forKey: .update))
        case .applySync:
            self = .applySync(
                sessionID: try container.decode(UUID.self, forKey: .sessionID),
                trackTime: try container.decode(Double.self, forKey: .trackTime),
                matchDate: try container.decode(Date.self, forKey: .matchDate),
                source: try container.decode(ListenSource.self, forKey: .source),
                sha256: try container.decode(String.self, forKey: .sha256),
                listenID: try container.decodeIfPresent(UUID.self, forKey: .listenID)
            )
        case .autoSync:
            self = .autoSync(
                sessionID: try container.decode(UUID.self, forKey: .sessionID),
                trackTime: try container.decode(Double.self, forKey: .trackTime),
                matchDate: try container.decode(Date.self, forKey: .matchDate),
                sha256: try container.decode(String.self, forKey: .sha256),
                listenID: try container.decodeIfPresent(UUID.self, forKey: .listenID),
                sentAt: try container.decode(Date.self, forKey: .sentAt)
            )
        case .undoSync:
            self = .undoSync(sessionID: try container.decode(UUID.self, forKey: .sessionID))
        case .watchDownload:
            self = .watchDownload(try container.decode(WatchDownloadEvent.self, forKey: .download))
        case .requestFile:
            self = .requestFile(
                kind: try container.decode(WatchDownloadEvent.Kind.self, forKey: .fileKind),
                sha256: try container.decode(String.self, forKey: .sha256)
            )
        case .watchSamples:
            self = .watchSamples(try container.decode(WatchListenTelemetry.self, forKey: .telemetry))
        case .watchAborted:
            self = .watchAborted(try container.decode(WatchListenTelemetry.self, forKey: .telemetry))
        case .syncMark:
            self = .syncMark(try container.decode(SyncMark.self, forKey: .mark))
        case .watchState:
            self = .watchState(try container.decode(WatchStateEvent.self, forKey: .state))
        case .contextReceipt:
            self = .contextReceipt(try container.decode(ContextReceipt.self, forKey: .receipt))
        }
    }
}

struct TrackInfo: Codable, Equatable, Sendable, Hashable, Identifiable {
    let id: UUID
    let label: String
}

struct SessionMetadata: Codable, Equatable, Sendable {
    let sessionID: UUID
    let revision: Int
    let title: String
    let duration: Double
    let cueCount: Int
    let isPlaying: Bool
    let currentTime: Double
    let tracks: [TrackInfo]
    let activeTrackID: UUID?
    let serverDate: Date?
    let fingerprintSHA: String?
    let catalogID: UUID?
    let subtitleSHA: String?
    let correction: PlaybackSnapshot.Correction?
    let ack: CommandAck?

    init(
        sessionID: UUID,
        revision: Int,
        title: String,
        duration: Double,
        cueCount: Int,
        isPlaying: Bool,
        currentTime: Double,
        tracks: [TrackInfo] = [],
        activeTrackID: UUID? = nil,
        serverDate: Date? = nil,
        fingerprintSHA: String? = nil,
        catalogID: UUID? = nil,
        subtitleSHA: String? = nil,
        correction: PlaybackSnapshot.Correction? = nil,
        ack: CommandAck? = nil
    ) {
        self.sessionID = sessionID
        self.revision = revision
        self.title = title
        self.duration = duration
        self.cueCount = cueCount
        self.isPlaying = isPlaying
        self.currentTime = currentTime
        self.tracks = tracks
        self.activeTrackID = activeTrackID
        self.serverDate = serverDate
        self.fingerprintSHA = fingerprintSHA
        self.catalogID = catalogID
        self.subtitleSHA = subtitleSHA
        self.correction = correction
        self.ack = ack
    }

    private enum CodingKeys: String, CodingKey {
        case sessionID, revision, title, duration, cueCount, isPlaying, currentTime, tracks, activeTrackID, serverDate
        case fingerprintSHA, catalogID, subtitleSHA, correction, ack
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.sessionID = try container.decode(UUID.self, forKey: .sessionID)
        self.revision = try container.decode(Int.self, forKey: .revision)
        self.title = try container.decode(String.self, forKey: .title)
        self.duration = try container.decode(Double.self, forKey: .duration)
        self.cueCount = try container.decode(Int.self, forKey: .cueCount)
        self.isPlaying = try container.decode(Bool.self, forKey: .isPlaying)
        self.currentTime = try container.decode(Double.self, forKey: .currentTime)
        self.tracks = try container.decodeIfPresent([TrackInfo].self, forKey: .tracks) ?? []
        self.activeTrackID = try container.decodeIfPresent(UUID.self, forKey: .activeTrackID)
        self.serverDate = try container.decodeIfPresent(Date.self, forKey: .serverDate)
        self.fingerprintSHA = try container.decodeIfPresent(String.self, forKey: .fingerprintSHA)
        self.catalogID = try container.decodeIfPresent(UUID.self, forKey: .catalogID)
        self.subtitleSHA = try container.decodeIfPresent(String.self, forKey: .subtitleSHA)
        self.correction = try container.decodeIfPresent(PlaybackSnapshot.Correction.self, forKey: .correction)
        self.ack = try container.decodeIfPresent(CommandAck.self, forKey: .ack)
    }
}

struct CommandAck: Codable, Equatable, Sendable {
    let sentAt: Date
    let applied: Bool
}

struct ContextReceipt: Codable, Equatable, Sendable {
    let serverDate: Date
    let receivedAt: Date
}

struct WatchDownloadEvent: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable {
        case subtitle
        case fingerprint
    }

    enum Phase: String, Codable, Sendable {
        case start
        case done
        case failed
        case cached
    }

    enum Source: String, Codable, Sendable {
        case catalog
        case phone
    }

    let kind: Kind
    let phase: Phase
    let sha256: String
    let attempt: Int
    let bytes: Int?
    let seconds: Double?
    let error: String?
    var source: Source? = nil
    var eventDate: Date?

    init(kind: Kind, phase: Phase, sha256: String, attempt: Int, bytes: Int? = nil, seconds: Double? = nil, error: String? = nil, source: Source? = nil, eventDate: Date? = nil) {
        self.kind = kind
        self.phase = phase
        self.sha256 = sha256
        self.attempt = attempt
        self.bytes = bytes
        self.seconds = seconds
        self.error = error
        self.source = source
        self.eventDate = eventDate
    }
}

struct WatchFileTransfer: Equatable, Sendable {
    let kind: WatchDownloadEvent.Kind
    let sha256: String
    let queuedAt: Date

    private enum Key {
        static let kind = "kind"
        static let sha256 = "sha256"
        static let queuedAt = "queuedAt"
    }

    init(kind: WatchDownloadEvent.Kind, sha256: String, queuedAt: Date) {
        self.kind = kind
        self.sha256 = sha256.lowercased()
        self.queuedAt = queuedAt
    }

    init?(metadata: [String: Any]?) {
        guard let raw = metadata?[Key.kind] as? String,
              let kind = WatchDownloadEvent.Kind(rawValue: raw),
              let sha256 = metadata?[Key.sha256] as? String,
              let queuedAt = metadata?[Key.queuedAt] as? Date else { return nil }
        self.init(kind: kind, sha256: sha256, queuedAt: queuedAt)
    }

    var metadata: [String: Any] {
        [Key.kind: kind.rawValue, Key.sha256: sha256, Key.queuedAt: queuedAt]
    }
}

struct WatchSample: Codable, Equatable, Sendable {
    let date: Date
    let listenSeconds: Double
    let virtualMB: Double
    let footprintMB: Double
    let availableMB: Double
    let appState: String
    let thermalState: String
    let lowPower: Bool
    let battery: Double?
    var runtime: String? = nil
    var runtimeLeft: Double? = nil
    var uptime: Double? = nil
}

struct WatchStateEvent: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable {
        case app
        case runtime
    }

    let kind: Kind
    let state: String
    let eventDate: Date
}

enum MarkKind: String, Codable, Sendable {
    case desync
    case audio
}

struct SyncMark: Codable, Equatable, Sendable {
    let eventDate: Date
    let position: Double
    var kind: MarkKind = .desync
}

extension SyncMark {
    private enum CodingKeys: String, CodingKey {
        case eventDate, position, kind
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        eventDate = try container.decode(Date.self, forKey: .eventDate)
        position = try container.decode(Double.self, forKey: .position)
        kind = try container.decodeIfPresent(MarkKind.self, forKey: .kind) ?? .desync
    }
}

struct WatchListenTelemetry: Codable, Equatable, Sendable {
    let listenID: UUID
    let startedAt: Date
    var samples: [WatchSample]
}

struct ListenUpdate: Codable, Equatable, Sendable {
    enum Phase: String, Codable, Sendable {
        case start
        case match
        case nomatch
        case timeout
        case cancel
        case interrupted
        case failed
        case prompt
        case dismiss
        case correct
        case undo
    }

    let listenID: UUID
    let source: ListenSource
    let phase: Phase
    let trackTime: Double?
    let matchDate: Date?
    let chunkStart: Double?
    let listenSeconds: Double
    let error: String?
    let frequencySkew: Double?
    var spread: Double? = nil
    var compute: Double? = nil
    var watchDelta: Double? = nil
    var alternatives: [FingerprintMatch.Alternative]? = nil
    var eventDate: Date?

    init(
        listenID: UUID,
        source: ListenSource,
        phase: Phase,
        trackTime: Double? = nil,
        matchDate: Date? = nil,
        chunkStart: Double? = nil,
        listenSeconds: Double,
        error: String? = nil,
        frequencySkew: Double? = nil,
        spread: Double? = nil,
        compute: Double? = nil,
        watchDelta: Double? = nil,
        alternatives: [FingerprintMatch.Alternative]? = nil,
        eventDate: Date? = nil
    ) {
        self.listenID = listenID
        self.source = source
        self.phase = phase
        self.trackTime = trackTime
        self.matchDate = matchDate
        self.chunkStart = chunkStart
        self.listenSeconds = listenSeconds
        self.error = error
        self.frequencySkew = frequencySkew
        self.spread = spread
        self.compute = compute
        self.watchDelta = watchDelta
        self.alternatives = alternatives
        self.eventDate = eventDate
    }

    init(listenID: UUID, source: ListenSource, event: ListenEvent) {
        switch event.phase {
        case .started:
            self.init(listenID: listenID, source: source, phase: .start, listenSeconds: event.listenSeconds)
        case .matched(let match):
            self.init(
                listenID: listenID,
                source: source,
                phase: .match,
                trackTime: match.trackTime,
                matchDate: match.matchDate,
                chunkStart: match.chunkStart,
                listenSeconds: event.listenSeconds,
                frequencySkew: match.frequencySkew,
                spread: match.alternatives.isEmpty ? nil : match.spread,
                alternatives: match.alternatives.isEmpty ? nil : match.alternatives
            )
        case .noMatch:
            self.init(listenID: listenID, source: source, phase: .nomatch, listenSeconds: event.listenSeconds)
        case .timedOut:
            self.init(listenID: listenID, source: source, phase: .timeout, listenSeconds: event.listenSeconds)
        case .cancelled:
            self.init(listenID: listenID, source: source, phase: .cancel, listenSeconds: event.listenSeconds)
        case .interrupted:
            self.init(listenID: listenID, source: source, phase: .interrupted, listenSeconds: event.listenSeconds)
        case .failed(let message):
            self.init(listenID: listenID, source: source, phase: .failed, listenSeconds: event.listenSeconds, error: message)
        }
        compute = event.compute
    }
}

enum WirePayloadKey {
    static let payload = "payload"
    static let kind = "kind"
}

enum WirePayloadKind: String {
    case command
    case snapshot
    case metadata
    case sessionEnded
}

enum SessionEndedSignal {
    static func propertyList() -> [String: Any] {
        [WirePayloadKey.kind: WirePayloadKind.sessionEnded.rawValue]
    }

    static func isSessionEnded(_ context: [String: Any]) -> Bool {
        (context[WirePayloadKey.kind] as? String) == WirePayloadKind.sessionEnded.rawValue
    }
}

enum WireCodingError: Error {
    case missingPayload
    case kindMismatch
    case compressionFailed
}

nonisolated(unsafe) private let wireDateFormatter: ISO8601DateFormatter = {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return formatter
}()

private let wireJSONEncoder: JSONEncoder = {
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .custom { date, encoder in
        var container = encoder.singleValueContainer()
        try container.encode(wireDateFormatter.string(from: date))
    }
    return encoder
}()

private let wireJSONDecoder: JSONDecoder = {
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .custom { decoder in
        let container = try decoder.singleValueContainer()
        let string = try container.decode(String.self)
        guard let date = wireDateFormatter.date(from: string) else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Invalid ISO 8601 date with fractional seconds: \(string)"
            )
        }
        return date
    }
    return decoder
}()

extension WatchCommand {
    func toPropertyList() throws -> [String: Any] {
        let data = try wireJSONEncoder.encode(self)
        return [
            WirePayloadKey.kind: WirePayloadKind.command.rawValue,
            WirePayloadKey.payload: data,
        ]
    }

    init(propertyList: [String: Any]) throws {
        guard (propertyList[WirePayloadKey.kind] as? String) == WirePayloadKind.command.rawValue else {
            throw WireCodingError.kindMismatch
        }
        guard let data = propertyList[WirePayloadKey.payload] as? Data else {
            throw WireCodingError.missingPayload
        }
        self = try wireJSONDecoder.decode(WatchCommand.self, from: data)
    }
}

extension PlaybackSnapshot {
    func toPropertyList() throws -> [String: Any] {
        let data = try wireJSONEncoder.encode(self)
        return [
            WirePayloadKey.kind: WirePayloadKind.snapshot.rawValue,
            WirePayloadKey.payload: data,
        ]
    }

    init(propertyList: [String: Any]) throws {
        guard (propertyList[WirePayloadKey.kind] as? String) == WirePayloadKind.snapshot.rawValue else {
            throw WireCodingError.kindMismatch
        }
        guard let data = propertyList[WirePayloadKey.payload] as? Data else {
            throw WireCodingError.missingPayload
        }
        self = try wireJSONDecoder.decode(PlaybackSnapshot.self, from: data)
    }
}

extension SessionMetadata {
    func toPropertyList() throws -> [String: Any] {
        let data = try wireJSONEncoder.encode(self)
        return [
            WirePayloadKey.kind: WirePayloadKind.metadata.rawValue,
            WirePayloadKey.payload: data,
        ]
    }

    init(propertyList: [String: Any]) throws {
        guard (propertyList[WirePayloadKey.kind] as? String) == WirePayloadKind.metadata.rawValue else {
            throw WireCodingError.kindMismatch
        }
        guard let data = propertyList[WirePayloadKey.payload] as? Data else {
            throw WireCodingError.missingPayload
        }
        self = try wireJSONDecoder.decode(SessionMetadata.self, from: data)
    }
}


