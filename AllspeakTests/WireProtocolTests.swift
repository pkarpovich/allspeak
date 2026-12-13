import Foundation
import Testing
@testable import Allspeak

private let testListenID = UUID(uuidString: "5E5E5E5E-0000-4000-8000-000000000001")!

@Suite("WireProtocol")
struct WireProtocolTests {

    @Test("WatchCommand round-trips via property list", arguments: [
        WatchCommand.play,
        WatchCommand.pause,
        WatchCommand.togglePlayPause,
        WatchCommand.skip(seconds: 0.5),
        WatchCommand.skip(seconds: -2.5),
        WatchCommand.seek(time: 123.456),
        WatchCommand.switchTrack(id: UUID(uuidString: "D8C7A5C2-7C5B-4D52-9F2A-1F0B58F6A111")!),
        WatchCommand.setVolume(0.0),
        WatchCommand.setVolume(0.5),
        WatchCommand.setVolume(1.0),
        WatchCommand.watchDownload(WatchDownloadEvent(kind: .subtitle, phase: .start, sha256: "c6534d42", attempt: 1)),
        WatchCommand.watchDownload(WatchDownloadEvent(kind: .fingerprint, phase: .done, sha256: "885815be", attempt: 2, bytes: 3_220_498, seconds: 4.5)),
        WatchCommand.watchDownload(WatchDownloadEvent(kind: .fingerprint, phase: .failed, sha256: "885815be", attempt: 3, error: "offline")),
        WatchCommand.watchDownload(WatchDownloadEvent(kind: .subtitle, phase: .done, sha256: "c6534d42", attempt: 1, eventDate: Date(timeIntervalSince1970: 1_000_000))),
        WatchCommand.watchSamples(WatchListenTelemetry(listenID: testListenID, startedAt: Date(timeIntervalSince1970: 1_000_000), samples: [
            WatchSample(date: Date(timeIntervalSince1970: 1_000_005), listenSeconds: 5, virtualMB: 400.5, footprintMB: 61, availableMB: 20,
                        appState: "inactive", thermalState: "nominal", lowPower: false, battery: nil),
        ])),
        WatchCommand.watchAborted(WatchListenTelemetry(listenID: testListenID, startedAt: Date(timeIntervalSince1970: 1_000_000), samples: [])),
        WatchCommand.syncMark(SyncMark(eventDate: Date(timeIntervalSince1970: 1_000_000.5), position: 4321.25)),
        WatchCommand.syncMark(SyncMark(eventDate: Date(timeIntervalSince1970: 1_000_000.5), position: 4321.25, kind: .audio)),
        WatchCommand.watchState(WatchStateEvent(kind: .app, state: "inactive", eventDate: Date(timeIntervalSince1970: 1_000_001.25))),
        WatchCommand.watchState(WatchStateEvent(kind: .runtime, state: "didInvalidate:suppressedBySystem", eventDate: Date(timeIntervalSince1970: 1_000_002))),
        WatchCommand.requestSession,
        WatchCommand.requestFile(kind: .fingerprint, sha256: "885815be"),
        WatchCommand.watchDownload(WatchDownloadEvent(kind: .fingerprint, phase: .done, sha256: "885815be", attempt: 0, bytes: 3_220_498, seconds: 41, source: .phone)),
        WatchCommand.watchDownload(WatchDownloadEvent(kind: .subtitle, phase: .cached, sha256: "c6534d42", attempt: 0)),
        WatchCommand.listenEvent(ListenUpdate(listenID: testListenID, source: .watch, phase: .start, listenSeconds: 0)),
        WatchCommand.listenEvent(ListenUpdate(
            listenID: testListenID,
            source: .watch,
            phase: .match,
            trackTime: 612.5,
            matchDate: Date(timeIntervalSince1970: 1_700_000_000.25),
            chunkStart: 600,
            listenSeconds: 14.5
        )),
        WatchCommand.listenEvent(ListenUpdate(
            listenID: testListenID,
            source: .watch,
            phase: .match,
            trackTime: 612.5,
            matchDate: Date(timeIntervalSince1970: 1_700_000_000.25),
            chunkStart: 600,
            listenSeconds: 14.5,
            frequencySkew: -0.0125,
            spread: 89.5,
            eventDate: Date(timeIntervalSince1970: 1_700_000_001.5)
        )),
        WatchCommand.listenEvent(ListenUpdate(listenID: testListenID, source: .watch, phase: .failed, listenSeconds: 2, error: "mic permission")),
        WatchCommand.applySync(sessionID: UUID(uuidString: "5E7A1C2B-0000-4000-8000-000000000001")!, trackTime: 612.5, matchDate: Date(timeIntervalSince1970: 1_700_000_000.25), source: .phone, sha256: "abc123"),
        WatchCommand.applySync(sessionID: UUID(uuidString: "5E7A1C2B-0000-4000-8000-000000000002")!, trackTime: 30, matchDate: Date(timeIntervalSince1970: 1_700_000_000), source: .watch, sha256: "def456"),
        WatchCommand.applySync(sessionID: UUID(uuidString: "5E7A1C2B-0000-4000-8000-000000000003")!, trackTime: 45, matchDate: Date(timeIntervalSince1970: 1_700_000_000), source: .watch, sha256: "def456", listenID: testListenID),
        WatchCommand.autoSync(sessionID: UUID(uuidString: "5E7A1C2B-0000-4000-8000-000000000004")!, trackTime: 47.5, matchDate: Date(timeIntervalSince1970: 1_700_000_000.5), sha256: "def456", listenID: testListenID, sentAt: Date(timeIntervalSince1970: 1_700_000_001.25)),
        WatchCommand.autoSync(sessionID: UUID(uuidString: "5E7A1C2B-0000-4000-8000-000000000005")!, trackTime: 47.5, matchDate: Date(timeIntervalSince1970: 1_700_000_000.5), sha256: "def456", listenID: nil, sentAt: Date(timeIntervalSince1970: 1_700_000_001)),
        WatchCommand.contextReceipt(ContextReceipt(serverDate: Date(timeIntervalSince1970: 1_700_000_000), receivedAt: Date(timeIntervalSince1970: 1_700_000_000.75))),
        WatchCommand.undoSync(sessionID: UUID(uuidString: "5E7A1C2B-0000-4000-8000-000000000006")!),
    ])
    func watchCommandRoundTrip(command: WatchCommand) throws {
        let plist = try command.toPropertyList()
        let decoded = try WatchCommand(propertyList: plist)
        #expect(decoded == command)
    }

    @Test("a mark from an older watch build, without a kind, decodes as out of sync")
    func syncMarkWithoutKind() throws {
        var plist = try WatchCommand.syncMark(SyncMark(eventDate: Date(timeIntervalSince1970: 1_000_000.5), position: 4321.25, kind: .audio)).toPropertyList()
        let payload = try #require(plist[WirePayloadKey.payload] as? Data)
        var json = try #require(try JSONSerialization.jsonObject(with: payload) as? [String: Any])
        var mark = try #require(json["mark"] as? [String: Any])
        mark.removeValue(forKey: "kind")
        json["mark"] = mark
        plist[WirePayloadKey.payload] = try JSONSerialization.data(withJSONObject: json)

        #expect(try WatchCommand(propertyList: plist) == .syncMark(SyncMark(eventDate: Date(timeIntervalSince1970: 1_000_000.5), position: 4321.25)))
    }

    @Test("WatchCommand rejects wrong kind discriminator")
    func watchCommandKindMismatch() throws {
        let snapshot = PlaybackSnapshot(
            sessionID: UUID(),
            revision: 1,
            currentTime: 0,
            duration: 1,
            currentIndex: 0,
            isPlaying: false,
            serverDate: Date(timeIntervalSince1970: 1_700_000_000)
        )
        let plist = try snapshot.toPropertyList()
        #expect(throws: WireCodingError.self) {
            _ = try WatchCommand(propertyList: plist)
        }
    }

    @Test("file transfer metadata round-trips and lowercases the sha")
    func fileTransferMetadata() {
        let transfer = WatchFileTransfer(kind: .fingerprint, sha256: "885815BE", queuedAt: Date(timeIntervalSince1970: 1_800_000_000))

        #expect(transfer.sha256 == "885815be")
        #expect(WatchFileTransfer(metadata: transfer.metadata) == transfer)
        #expect(WatchFileTransfer(metadata: nil) == nil)
        #expect(WatchFileTransfer(metadata: ["kind": "poster", "sha256": "885815be", "queuedAt": Date()]) == nil)
    }

    @Test("watchDownload payload without the event fails to decode")
    func watchDownloadMissingEvent() throws {
        let payload = #"{"kind": "watchDownload"}"#.data(using: .utf8)!
        let plist: [String: Any] = [
            WirePayloadKey.kind: WirePayloadKind.command.rawValue,
            WirePayloadKey.payload: payload,
        ]
        #expect(throws: DecodingError.self) {
            _ = try WatchCommand(propertyList: plist)
        }
    }

    @Test("WatchCommand rejects a retired command kind", arguments: ["deadReckonSeek", "requestCueChunk", "requestFingerprintChunk"])
    func watchCommandRetiredKind(kind: String) throws {
        let payload = Data(#"{"kind": "\#(kind)", "sessionID": "AA00BB00-CC00-DD00-EE00-FF0000000001", "index": 0}"#.utf8)
        let plist: [String: Any] = [
            WirePayloadKey.kind: WirePayloadKind.command.rawValue,
            WirePayloadKey.payload: payload,
        ]
        #expect(throws: DecodingError.self) {
            _ = try WatchCommand(propertyList: plist)
        }
    }

    @Test("WatchCommand rejects missing payload")
    func watchCommandMissingPayload() throws {
        let plist: [String: Any] = [WirePayloadKey.kind: WirePayloadKind.command.rawValue]
        #expect(throws: WireCodingError.self) {
            _ = try WatchCommand(propertyList: plist)
        }
    }

    @Test("PlaybackSnapshot round-trips via property list")
    func playbackSnapshotRoundTrip() throws {
        let snapshot = PlaybackSnapshot(
            sessionID: UUID(),
            revision: 7,
            currentTime: 42.5,
            duration: 7200.0,
            currentIndex: 12,
            isPlaying: true,
            serverDate: Date(timeIntervalSince1970: 1_700_000_000)
        )
        let plist = try snapshot.toPropertyList()
        let decoded = try PlaybackSnapshot(propertyList: plist)
        #expect(decoded == snapshot)
    }

    @Test("PlaybackSnapshot round-trips the system volume")
    func playbackSnapshotVolumeRoundTrip() throws {
        let snapshot = PlaybackSnapshot(
            sessionID: UUID(),
            revision: 1,
            currentTime: 1.0,
            duration: 10.0,
            currentIndex: 0,
            isPlaying: false,
            serverDate: Date(timeIntervalSince1970: 1_700_000_000),
            volume: 0.62
        )
        let decoded = try PlaybackSnapshot(propertyList: try snapshot.toPropertyList())
        #expect(decoded.volume == 0.62)
    }

    @Test("PlaybackSnapshot round-trips a running correction")
    func playbackSnapshotCorrectionRoundTrip() throws {
        let correction = PlaybackSnapshot.Correction(shift: -1.5, startedAt: Date(timeIntervalSince1970: 1_700_000_000))
        let snapshot = PlaybackSnapshot(
            sessionID: UUID(),
            revision: 1,
            currentTime: 1.0,
            duration: 10.0,
            currentIndex: 0,
            isPlaying: true,
            serverDate: Date(timeIntervalSince1970: 1_700_000_001),
            correction: correction
        )
        let decoded = try PlaybackSnapshot(propertyList: try snapshot.toPropertyList())
        #expect(decoded.correction == correction)
    }

    @Test("PlaybackSnapshot decodes a payload without volume (older phone build)")
    func playbackSnapshotMissingVolume() throws {
        let snapshot = PlaybackSnapshot(
            sessionID: UUID(),
            revision: 1,
            currentTime: 1.0,
            duration: 10.0,
            currentIndex: 0,
            isPlaying: false,
            serverDate: Date(timeIntervalSince1970: 1_700_000_000)
        )
        let decoded = try PlaybackSnapshot(propertyList: try snapshot.toPropertyList())
        #expect(decoded.volume == nil)
        #expect(decoded.correction == nil)
    }

    @Test("SessionMetadata round-trips via property list")
    func sessionMetadataRoundTrip() throws {
        let meta = SessionMetadata(
            sessionID: UUID(),
            revision: 3,
            title: "Top Gun: Maverick",
            duration: 7320.0,
            cueCount: 1840,
            isPlaying: false,
            currentTime: 0
        )
        let plist = try meta.toPropertyList()
        let decoded = try SessionMetadata(propertyList: plist)
        #expect(decoded == meta)
    }

    @Test("SessionMetadata round-trips with tracks and activeTrackID")
    func sessionMetadataRoundTripWithTracks() throws {
        let trackA = TrackInfo(id: UUID(), label: "Original")
        let trackB = TrackInfo(id: UUID(), label: "DFN v3")
        let meta = SessionMetadata(
            sessionID: UUID(),
            revision: 5,
            title: "The Mandalorian & Grogu",
            duration: 5400.0,
            cueCount: 1234,
            isPlaying: true,
            currentTime: 678.9,
            tracks: [trackA, trackB],
            activeTrackID: trackB.id
        )
        let plist = try meta.toPropertyList()
        let decoded = try SessionMetadata(propertyList: plist)
        #expect(decoded == meta)
        #expect(decoded.tracks.count == 2)
        #expect(decoded.activeTrackID == trackB.id)
    }

    @Test("SessionMetadata decodes legacy payload without tracks fields")
    func sessionMetadataLegacyDecode() throws {
        let legacyJSON = """
        {
            "sessionID": "11111111-1111-1111-1111-111111111111",
            "revision": 1,
            "title": "Legacy",
            "duration": 100,
            "cueCount": 5,
            "isPlaying": false,
            "currentTime": 0
        }
        """.data(using: .utf8)!
        let plist: [String: Any] = [
            WirePayloadKey.kind: WirePayloadKind.metadata.rawValue,
            WirePayloadKey.payload: legacyJSON,
        ]
        let decoded = try SessionMetadata(propertyList: plist)
        #expect(decoded.tracks.isEmpty)
        #expect(decoded.activeTrackID == nil)
        #expect(decoded.fingerprintSHA == nil)
        #expect(decoded.catalogID == nil)
        #expect(decoded.subtitleSHA == nil)
    }

    @Test("SessionMetadata round-trips the fingerprint fields")
    func sessionMetadataFingerprintRoundTrip() throws {
        let meta = SessionMetadata(
            sessionID: UUID(),
            revision: 3,
            title: "Digger",
            duration: 7200,
            cueCount: 1500,
            isPlaying: true,
            currentTime: 12,
            fingerprintSHA: "0f1e2d3c"
        )
        let decoded = try SessionMetadata(propertyList: try meta.toPropertyList())
        #expect(decoded == meta)
        #expect(decoded.fingerprintSHA == "0f1e2d3c")
    }

    @Test("SessionMetadata round-trips the catalog identity fields")
    func sessionMetadataCatalogRoundTrip() throws {
        let catalogID = UUID()
        let meta = SessionMetadata(
            sessionID: UUID(),
            revision: 2,
            title: "Verity",
            duration: 6669,
            cueCount: 1200,
            isPlaying: true,
            currentTime: 30,
            catalogID: catalogID,
            subtitleSHA: "c6534d42"
        )
        let decoded = try SessionMetadata(propertyList: try meta.toPropertyList())
        #expect(decoded == meta)
        #expect(decoded.catalogID == catalogID)
        #expect(decoded.subtitleSHA == "c6534d42")
    }

    @Test("SessionMetadata without a fingerprint round-trips with nil fields")
    func sessionMetadataWithoutFingerprintRoundTrip() throws {
        let meta = SessionMetadata(
            sessionID: UUID(),
            revision: 1,
            title: "Plain",
            duration: 100,
            cueCount: 5,
            isPlaying: false,
            currentTime: 0
        )
        let decoded = try SessionMetadata(propertyList: try meta.toPropertyList())
        #expect(decoded == meta)
        #expect(decoded.fingerprintSHA == nil)
    }

    @Test("SessionMetadata round-trips the serverDate anchor")
    func sessionMetadataServerDateRoundTrip() throws {
        let anchor = Date(timeIntervalSince1970: 1_700_000_000)
        let meta = SessionMetadata(
            sessionID: UUID(),
            revision: 6,
            title: "Dune: Part Two",
            duration: 9960.0,
            cueCount: 2100,
            isPlaying: true,
            currentTime: 982.5,
            serverDate: anchor
        )
        let decoded = try SessionMetadata(propertyList: try meta.toPropertyList())
        #expect(decoded == meta)
        #expect(decoded.serverDate == anchor)
    }

    @Test("SessionMetadata round-trips a running correction and decodes nil without one")
    func sessionMetadataCorrectionRoundTrip() throws {
        let correction = PlaybackSnapshot.Correction(shift: 2.5, startedAt: Date(timeIntervalSince1970: 1_700_000_000))
        let meta = SessionMetadata(sessionID: UUID(), revision: 1, title: "T", duration: 10, cueCount: 0, isPlaying: true, currentTime: 1, correction: correction)
        #expect(try SessionMetadata(propertyList: try meta.toPropertyList()).correction == correction)
        let plain = SessionMetadata(sessionID: UUID(), revision: 1, title: "T", duration: 10, cueCount: 0, isPlaying: true, currentTime: 1)
        #expect(try SessionMetadata(propertyList: try plain.toPropertyList()).correction == nil)
    }

    @Test("SessionMetadata round-trips the command ack to the millisecond and decodes nil without one")
    func sessionMetadataAckRoundTrip() throws {
        let ack = CommandAck(sentAt: Date(timeIntervalSinceReferenceDate: 786_543_210.123_456_7), applied: true)
        let meta = SessionMetadata(sessionID: UUID(), revision: 1, title: "T", duration: 10, cueCount: 0, isPlaying: true, currentTime: 1, ack: ack)
        let decoded = try #require(try SessionMetadata(propertyList: try meta.toPropertyList()).ack)
        #expect(abs(decoded.sentAt.timeIntervalSince(ack.sentAt)) < 0.001)
        #expect(decoded.applied)
        let plain = SessionMetadata(sessionID: UUID(), revision: 1, title: "T", duration: 10, cueCount: 0, isPlaying: true, currentTime: 1)
        #expect(try SessionMetadata(propertyList: try plain.toPropertyList()).ack == nil)
    }

    @Test("SessionMetadata decodes a payload without serverDate (older phone build)")
    func sessionMetadataMissingServerDate() throws {
        let meta = SessionMetadata(
            sessionID: UUID(),
            revision: 1,
            title: "Legacy",
            duration: 100,
            cueCount: 5,
            isPlaying: false,
            currentTime: 0
        )
        let decoded = try SessionMetadata(propertyList: try meta.toPropertyList())
        #expect(decoded.serverDate == nil)
    }

    @Test("PlaybackSnapshot payload is property-list safe")
    func playbackSnapshotPlistSafe() throws {
        let snapshot = PlaybackSnapshot(
            sessionID: UUID(),
            revision: 1,
            currentTime: 1.0,
            duration: 2.0,
            currentIndex: 0,
            isPlaying: true,
            serverDate: Date(timeIntervalSince1970: 1_700_000_000)
        )
        let plist = try snapshot.toPropertyList() as NSDictionary
        let data = try PropertyListSerialization.data(
            fromPropertyList: plist,
            format: .binary,
            options: 0
        )
        let restored = try PropertyListSerialization.propertyList(
            from: data,
            options: [],
            format: nil
        ) as? [String: Any]
        let restoredSnapshot = try PlaybackSnapshot(propertyList: try #require(restored))
        #expect(restoredSnapshot == snapshot)
    }

    private static let listenDate = Date(timeIntervalSince1970: 1_700_000_000.5)

    @Test("ListenUpdate round-trips inside a listenEvent command with and without optional fields", arguments: [
        ListenUpdate(listenID: testListenID, source: .watch, phase: .start, listenSeconds: 0),
        ListenUpdate(listenID: testListenID, source: .watch, phase: .failed, listenSeconds: 1, error: "no built-in mic"),
        ListenUpdate(listenID: testListenID, source: .watch, phase: .nomatch, listenSeconds: 15, compute: 0.125),
        ListenUpdate(
            listenID: testListenID, source: .watch, phase: .match, trackTime: 373.5, matchDate: listenDate, chunkStart: 366.41, listenSeconds: 357,
            watchDelta: -4.5, alternatives: [FingerprintMatch.Alternative(trackTime: 463.5, chunkStart: 453.138)]
        ),
        ListenUpdate(listenID: testListenID, source: .watch, phase: .prompt, trackTime: 373.5, matchDate: listenDate, chunkStart: 366.41, listenSeconds: 357, watchDelta: -4.5),
        ListenUpdate(listenID: testListenID, source: .watch, phase: .dismiss, trackTime: 373.5, matchDate: listenDate, chunkStart: 366.41, listenSeconds: 362, watchDelta: -4.5),
        ListenUpdate(listenID: testListenID, source: .watch, phase: .correct, trackTime: 373.5, matchDate: listenDate, chunkStart: 366.41, listenSeconds: 357, watchDelta: 2.5),
        ListenUpdate(listenID: testListenID, source: .watch, phase: .undo, listenSeconds: 400),
    ])
    func listenUpdateRoundTrip(update: ListenUpdate) throws {
        let decoded = try WatchCommand(propertyList: try WatchCommand.listenEvent(update).toPropertyList())
        #expect(decoded == .listenEvent(update))
    }

    @Test("ListenUpdate built from an event carries its compute time")
    func listenUpdateCarriesCompute() {
        let event = ListenEvent(phase: .noMatch, listenSeconds: 15, compute: 0.125)
        #expect(ListenUpdate(listenID: testListenID, source: .watch, event: event).compute == 0.125)
    }

    @Test("ListenUpdate omits nil optional fields from the JSON payload")
    func listenUpdateOmitsNilFields() throws {
        let plist = try WatchCommand.listenEvent(ListenUpdate(listenID: testListenID, source: .watch, phase: .cancel, listenSeconds: 3)).toPropertyList()
        let data = try #require(plist[WirePayloadKey.payload] as? Data)
        let command = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let json = try #require(command["update"] as? [String: Any])
        #expect(Set(json.keys) == ["listenID", "source", "phase", "listenSeconds"])
        #expect(json["phase"] as? String == "cancel")
        #expect(json["source"] as? String == "watch")
    }

    @Test("ListenUpdate maps every listener event to its phase", arguments: [
        (ListenEvent(phase: .started, listenSeconds: 0), ListenUpdate.Phase.start),
        (ListenEvent(phase: .matched(FingerprintMatch(trackTime: 612.5, matchDate: listenDate, chunkStart: 600)), listenSeconds: 12), .match),
        (ListenEvent(phase: .noMatch, listenSeconds: 5), .nomatch),
        (ListenEvent(phase: .timedOut, listenSeconds: 120), .timeout),
        (ListenEvent(phase: .cancelled, listenSeconds: 7), .cancel),
        (ListenEvent(phase: .interrupted, listenSeconds: 9), .interrupted),
        (ListenEvent(phase: .failed("mic permission"), listenSeconds: 0), .failed),
    ])
    func listenUpdateEventMapping(event: ListenEvent, phase: ListenUpdate.Phase) {
        let update = ListenUpdate(listenID: testListenID, source: .watch, event: event)
        #expect(update.phase == phase)
        #expect(update.listenSeconds == event.listenSeconds)
    }

    @Test("ListenUpdate phase raw values are the wire strings")
    func listenUpdatePhaseStrings() {
        let phases: [ListenUpdate.Phase] = [.start, .match, .nomatch, .timeout, .cancel, .interrupted, .failed]
        #expect(phases.map(\.rawValue) == ["start", "match", "nomatch", "timeout", "cancel", "interrupted", "failed"])
    }
}
