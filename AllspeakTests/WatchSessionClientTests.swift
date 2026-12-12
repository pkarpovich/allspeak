import Foundation
import Testing
@testable import Allspeak

private let testListenID = UUID(uuidString: "5E5E5E5E-0000-4000-8000-000000000001")!

@Suite("WatchSessionClient", .serialized)
@MainActor
struct WatchSessionClientTests {

    final class MockSender: WatchMessageSender, @unchecked Sendable {
        var isReachable: Bool = true
        var sentMessages: [[String: Any]] = []
        var nextReply: [String: Any]?
        var nextError: Error?
        // Computes a reply per outgoing message (used to serve cue chunks by
        // index). Takes precedence over nextReply when it returns non-nil.
        var replyProvider: (@Sendable ([String: Any]) -> [String: Any]?)?
        var holdsReplies = false
        var heldReplies: [(message: [String: Any], reply: @Sendable ([String: Any]) -> Void)] = []

        func send(
            message: [String: Any],
            replyHandler: @escaping @Sendable ([String: Any]) -> Void,
            errorHandler: @escaping @Sendable (Error) -> Void
        ) {
            sentMessages.append(message)
            if holdsReplies {
                heldReplies.append((message, replyHandler))
            } else if let reply = replyProvider?(message) {
                replyHandler(reply)
            } else if let nextReply {
                replyHandler(nextReply)
            } else if let nextError {
                errorHandler(nextError)
            }
        }

        var transferredUserInfo: [[String: Any]] = []

        func transferUserInfo(_ userInfo: [String: Any]) {
            transferredUserInfo.append(userInfo)
        }
    }

    private func makeClient() throws -> (WatchSessionClient, MockSender, URL) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("client-\(UUID().uuidString)", isDirectory: true)
        let sender = MockSender()
        let client = WatchSessionClient(sender: sender)
        return (client, sender, dir)
    }

    private static let cues: [Subtitle] = [
        Subtitle(index: 1, start: 0, end: 1, text: "first"),
        Subtitle(index: 2, start: 1, end: 2, text: "second"),
        Subtitle(index: 3, start: 2, end: 3, text: "third"),
    ]

    @Test("metadata changes are reported to the complication hook")
    func metadataChangeHook() async throws {
        let (client, _, dir) = try makeClient()
        defer { try? FileManager.default.removeItem(at: dir) }

        var reported: [SessionMetadata?] = []
        client.onMetadataChange = { reported.append($0) }
        let meta = SessionMetadata(
            sessionID: UUID(), revision: 1, title: "Pressure",
            duration: 3600, cueCount: 0, isPlaying: true, currentTime: 10
        )
        client.handleReceivedApplicationContext(try meta.toPropertyList())
        client.handleReceivedApplicationContext(SessionEndedSignal.propertyList())
        #expect(reported == [meta, nil])
    }

    private static let relaunchMeta = SessionMetadata(
        sessionID: UUID(uuidString: "6D0D2A11-0000-4000-8000-000000000001")!,
        revision: 3, title: "Godzilla", duration: 7500, cueCount: 0,
        isPlaying: true, currentTime: 1550, serverDate: Date(timeIntervalSince1970: 1_800_000_000)
    )

    @Test("a relaunched watch applies the stored session context once activation completes and asks the phone for the session")
    func activationRestoresStoredContext() throws {
        let (client, sender, _) = try makeClient()
        sender.holdsReplies = true

        client.activationCompleted(state: .activated, reachable: true, storedContext: try Self.relaunchMeta.toPropertyList())

        #expect(client.metadata == Self.relaunchMeta)
        #expect(client.isConnected)
        #expect(Self.sentCommands(sender.sentMessages) == [.requestSession])
    }

    @Test("a stored session-ended context leaves the relaunched watch without a session")
    func activationWithEndedContext() throws {
        let (client, sender, _) = try makeClient()
        sender.holdsReplies = true

        client.activationCompleted(state: .activated, reachable: true, storedContext: SessionEndedSignal.propertyList())

        #expect(client.metadata == nil)
        #expect(Self.sentCommands(sender.sentMessages) == [.requestSession])
    }

    @Test("activation that did not complete applies nothing and asks for nothing")
    func activationNotActivated() throws {
        let (client, sender, _) = try makeClient()

        client.activationCompleted(state: .inactive, reachable: false, storedContext: try Self.relaunchMeta.toPropertyList())

        #expect(client.metadata == nil)
        #expect(sender.sentMessages.isEmpty)
    }

    @Test("a session request answered with no session on the phone drops the restored session")
    func sessionRequestWithoutPhoneSessionDropsRestoredSession() async throws {
        let (client, sender, _) = try makeClient()
        sender.nextReply = try PlaybackSnapshot.empty.toPropertyList()

        client.activationCompleted(state: .activated, reachable: true, storedContext: try Self.relaunchMeta.toPropertyList())
        for _ in 0..<200 where client.metadata != nil {
            try await Task.sleep(for: .milliseconds(5))
        }

        #expect(client.metadata == nil)
    }

    @Test("a session request that fails, gets no reply, or gets an undecodable reply keeps the restored session")
    func sessionRequestFailuresKeepRestoredSession() async throws {
        let replies: [(String, (MockSender) throws -> Void)] = [
            ("error reply", { $0.nextError = WatchMessageError.notReachable }),
            ("no reply", { $0.holdsReplies = true }),
            ("old phone build", { $0.nextReply = [:] }),
        ]
        for (name, configure) in replies {
            let (client, sender, _) = try makeClient()
            try configure(sender)

            client.activationCompleted(state: .activated, reachable: true, storedContext: try Self.relaunchMeta.toPropertyList())
            try await Task.sleep(for: .milliseconds(50))

            #expect(client.metadata == Self.relaunchMeta, "\(name)")
            #expect(client.lastSnapshot == nil, "\(name)")
        }
    }

    @Test("a session request that failed while unreachable goes out again when the phone becomes reachable")
    func sessionRequestRetriedOnReachability() async throws {
        let (client, sender, _) = try makeClient()
        sender.nextError = WatchMessageError.notReachable

        client.activationCompleted(state: .activated, reachable: false, storedContext: try Self.relaunchMeta.toPropertyList())
        sender.nextError = nil
        sender.nextReply = try PlaybackSnapshot.empty.toPropertyList()
        client.reachabilityChanged(true)
        try await Task.sleep(for: .milliseconds(50))

        #expect(Self.sentCommands(sender.sentMessages) == [.requestSession, .requestSession])
        #expect(client.isConnected)
    }

    @Test("a reply to the session request stops later reachability changes from sending it again")
    func sessionRequestNotResentAfterReply() async throws {
        let (client, sender, _) = try makeClient()
        sender.nextReply = [:]

        client.activationCompleted(state: .activated, reachable: true, storedContext: [:])
        try await Task.sleep(for: .milliseconds(50))
        client.reachabilityChanged(false)
        client.reachabilityChanged(true)
        try await Task.sleep(for: .milliseconds(50))

        #expect(Self.sentCommands(sender.sentMessages) == [.requestSession])
    }

    @Test("the snapshot the phone replies with refreshes the restored session's position")
    func sessionRequestReplyRefreshesPosition() async throws {
        let (client, sender, _) = try makeClient()
        let live = PlaybackSnapshot(
            sessionID: Self.relaunchMeta.sessionID, revision: 3,
            currentTime: 1610, duration: 7500, currentIndex: 0,
            isPlaying: true, serverDate: Date(timeIntervalSince1970: 1_800_000_060)
        )
        sender.nextReply = try live.toPropertyList()

        client.activationCompleted(state: .activated, reachable: true, storedContext: try Self.relaunchMeta.toPropertyList())
        try await Task.sleep(for: .milliseconds(50))

        #expect(client.lastSnapshot == live)
        #expect(client.metadata?.currentTime == 1610)
    }

    @Test("send(.togglePlayPause) writes encoded command to sender")
    func sendCommandEncodesToSender() async throws {
        let (client, sender, dir) = try makeClient()
        defer { try? FileManager.default.removeItem(at: dir) }

        client.send(.togglePlayPause)
        #expect(sender.sentMessages.count == 1)
        let decoded = try WatchCommand(propertyList: sender.sentMessages[0])
        #expect(decoded == .togglePlayPause)
    }

    @Test("send(.skip) encodes skip delta correctly")
    func sendSkipEncodesDelta() async throws {
        let (client, sender, dir) = try makeClient()
        defer { try? FileManager.default.removeItem(at: dir) }

        client.send(.skip(seconds: 0.5))
        let decoded = try WatchCommand(propertyList: sender.sentMessages[0])
        #expect(decoded == .skip(seconds: 0.5))
    }

    @Test("send updates lastSnapshot when reply is a valid snapshot")
    func sendStoresReplySnapshot() async throws {
        let (client, sender, dir) = try makeClient()
        defer { try? FileManager.default.removeItem(at: dir) }

        let expected = PlaybackSnapshot(
            sessionID: UUID(),
            revision: 1,
            currentTime: 42.0,
            duration: 100.0,
            currentIndex: 3,
            isPlaying: true,
            serverDate: Date(timeIntervalSince1970: 1_700_000_000)
        )
        sender.nextReply = try expected.toPropertyList()

        client.send(.play)

        try await Task.sleep(for: .milliseconds(50))
        #expect(client.lastSnapshot == expected)
    }

    @Test("send ignores invalid reply payloads")
    func sendIgnoresInvalidReply() async throws {
        let (client, sender, dir) = try makeClient()
        defer { try? FileManager.default.removeItem(at: dir) }

        sender.nextReply = ["nonsense": "value"]
        client.send(.pause)

        try await Task.sleep(for: .milliseconds(50))
        #expect(client.lastSnapshot == nil)
    }

    @Test("handleReceivedApplicationContext decodes metadata")
    func receiveApplicationContextDecodesMetadata() async throws {
        let (client, _, dir) = try makeClient()
        defer { try? FileManager.default.removeItem(at: dir) }

        let meta = SessionMetadata(
            sessionID: UUID(),
            revision: 2,
            title: "Top Gun",
            duration: 7200,
            cueCount: 1840,
            isPlaying: false,
            currentTime: 0
        )
        client.handleReceivedApplicationContext(try meta.toPropertyList())
        #expect(client.metadata == meta)
    }

    @Test("handleReceivedApplicationContext clears cues and snapshot when sessionID changes")
    func receiveApplicationContextClearsOnSessionChange() async throws {
        let (client, sender, dir) = try makeClient()
        defer { try? FileManager.default.removeItem(at: dir) }

        let sessionA = UUID()
        let metaA = SessionMetadata(
            sessionID: sessionA,
            revision: 1,
            title: "A",
            duration: 60,
            cueCount: Self.cues.count,
            isPlaying: true,
            currentTime: 5
        )
        client.handleReceivedApplicationContext(try metaA.toPropertyList())

        let snapshotA = PlaybackSnapshot(
            sessionID: sessionA,
            revision: 1,
            currentTime: 5,
            duration: 60,
            currentIndex: 1,
            isPlaying: true,
            serverDate: Date()
        )
        sender.nextReply = try snapshotA.toPropertyList()
        client.send(.play)
        try await Task.sleep(for: .milliseconds(50))
        #expect(client.lastSnapshot != nil)

        let metaB = SessionMetadata(
            sessionID: UUID(),
            revision: 1,
            title: "B",
            duration: 120,
            cueCount: 0,
            isPlaying: false,
            currentTime: 0
        )
        client.handleReceivedApplicationContext(try metaB.toPropertyList())

        #expect(client.cues == [])
        #expect(client.lastSnapshot == nil)
        #expect(client.metadata?.sessionID == metaB.sessionID)
    }

    @Test("handleReceivedApplicationContext clears lastSnapshot on revision bump for same session")
    func receiveApplicationContextClearsSnapshotOnRevisionBump() async throws {
        let (client, sender, dir) = try makeClient()
        defer { try? FileManager.default.removeItem(at: dir) }

        let sessionID = UUID()
        let metaR1 = SessionMetadata(
            sessionID: sessionID,
            revision: 1,
            title: "Stable",
            duration: 60,
            cueCount: Self.cues.count,
            isPlaying: true,
            currentTime: 5
        )
        client.handleReceivedApplicationContext(try metaR1.toPropertyList())
        let snapshotR1 = PlaybackSnapshot(
            sessionID: sessionID,
            revision: 1,
            currentTime: 5,
            duration: 60,
            currentIndex: 1,
            isPlaying: true,
            serverDate: Date()
        )
        sender.nextReply = try snapshotR1.toPropertyList()
        client.send(.play)
        try await Task.sleep(for: .milliseconds(50))
        #expect(client.lastSnapshot != nil)

        let metaR2 = SessionMetadata(
            sessionID: sessionID,
            revision: 2,
            title: "Stable",
            duration: 60,
            cueCount: Self.cues.count,
            isPlaying: false,
            currentTime: 0
        )
        client.handleReceivedApplicationContext(try metaR2.toPropertyList())

        #expect(client.lastSnapshot == nil)
        #expect(client.metadata?.revision == 2)
    }

    @Test("handleReceivedApplicationContext sessionEnded clears state")
    func receiveSessionEndedClearsState() async throws {
        let (client, _, dir) = try makeClient()
        defer { try? FileManager.default.removeItem(at: dir) }

        let activeID = UUID()
        let activeMeta = SessionMetadata(
            sessionID: activeID,
            revision: 1,
            title: "Active",
            duration: 60,
            cueCount: Self.cues.count,
            isPlaying: true,
            currentTime: 5
        )
        client.handleReceivedApplicationContext(try activeMeta.toPropertyList())
        #expect(client.metadata != nil)

        client.handleReceivedApplicationContext(SessionEndedSignal.propertyList())

        #expect(client.metadata == nil)
        #expect(client.cues == [])
        #expect(client.lastSnapshot == nil)
    }

    @Test("handleReceivedSnapshot stores snapshot when sessionID matches metadata")
    func receiveSnapshotStoresWhenSessionMatches() async throws {
        let (client, _, dir) = try makeClient()
        defer { try? FileManager.default.removeItem(at: dir) }

        let sessionID = UUID()
        let meta = SessionMetadata(
            sessionID: sessionID,
            revision: 1,
            title: "Active",
            duration: 60,
            cueCount: 0,
            isPlaying: false,
            currentTime: 0
        )
        client.handleReceivedApplicationContext(try meta.toPropertyList())

        let snapshot = PlaybackSnapshot(
            sessionID: sessionID,
            revision: 1,
            currentTime: 12.5,
            duration: 60,
            currentIndex: 0,
            isPlaying: true,
            serverDate: Date(timeIntervalSince1970: 1_700_000_000)
        )
        client.handleReceivedSnapshot(try snapshot.toPropertyList())
        #expect(client.lastSnapshot == snapshot)
        #expect(client.metadata?.isPlaying == true)
        #expect(abs((client.metadata?.currentTime ?? 0) - 12.5) < 0.01)
        #expect(client.metadata?.serverDate == snapshot.serverDate)
    }

    @Test("handleReceivedSnapshot stores snapshot when metadata is absent")
    func receiveSnapshotStoresWhenMetadataNil() async throws {
        let (client, _, dir) = try makeClient()
        defer { try? FileManager.default.removeItem(at: dir) }

        let snapshot = PlaybackSnapshot(
            sessionID: UUID(),
            revision: 1,
            currentTime: 1,
            duration: 60,
            currentIndex: 0,
            isPlaying: true,
            serverDate: Date(timeIntervalSince1970: 1_700_000_000)
        )
        client.handleReceivedSnapshot(try snapshot.toPropertyList())
        #expect(client.lastSnapshot == snapshot)
    }

    @Test("handleReceivedSnapshot ignores snapshots for a different sessionID than current metadata")
    func receiveSnapshotIgnoresMismatchedSession() async throws {
        let (client, _, dir) = try makeClient()
        defer { try? FileManager.default.removeItem(at: dir) }

        let activeID = UUID()
        let meta = SessionMetadata(
            sessionID: activeID,
            revision: 1,
            title: "Active",
            duration: 60,
            cueCount: 0,
            isPlaying: false,
            currentTime: 0
        )
        client.handleReceivedApplicationContext(try meta.toPropertyList())

        let stale = PlaybackSnapshot(
            sessionID: UUID(),
            revision: 1,
            currentTime: 5,
            duration: 60,
            currentIndex: 0,
            isPlaying: true,
            serverDate: Date()
        )
        client.handleReceivedSnapshot(try stale.toPropertyList())
        #expect(client.lastSnapshot == nil)
    }

    @Test("handleReceivedSnapshot rejects stale-revision snapshot for same session")
    func receiveSnapshotRejectsStaleRevision() async throws {
        let (client, _, dir) = try makeClient()
        defer { try? FileManager.default.removeItem(at: dir) }

        let sessionID = UUID()
        let metaR2 = SessionMetadata(
            sessionID: sessionID,
            revision: 2,
            title: "Active",
            duration: 60,
            cueCount: 0,
            isPlaying: false,
            currentTime: 0
        )
        client.handleReceivedApplicationContext(try metaR2.toPropertyList())

        let staleR1 = PlaybackSnapshot(
            sessionID: sessionID,
            revision: 1,
            currentTime: 42,
            duration: 60,
            currentIndex: 1,
            isPlaying: true,
            serverDate: Date()
        )
        client.handleReceivedSnapshot(try staleR1.toPropertyList())

        #expect(client.lastSnapshot == nil)
        #expect(client.metadata?.revision == 2)
        #expect(client.metadata?.currentTime == 0)
        #expect(client.metadata?.isPlaying == false)
    }

    @Test("handleReceivedSnapshot rejects higher-revision snapshot for same session")
    func receiveSnapshotRejectsHigherRevision() async throws {
        let (client, _, dir) = try makeClient()
        defer { try? FileManager.default.removeItem(at: dir) }

        let sessionID = UUID()
        let metaR1 = SessionMetadata(
            sessionID: sessionID,
            revision: 1,
            title: "Active",
            duration: 60,
            cueCount: Self.cues.count,
            isPlaying: false,
            currentTime: 0
        )
        client.handleReceivedApplicationContext(try metaR1.toPropertyList())

        let aheadR2 = PlaybackSnapshot(
            sessionID: sessionID,
            revision: 2,
            currentTime: 42,
            duration: 60,
            currentIndex: 1,
            isPlaying: true,
            serverDate: Date()
        )
        client.handleReceivedSnapshot(try aheadR2.toPropertyList())

        #expect(client.lastSnapshot == nil)
        #expect(client.metadata?.revision == 1)
    }

    @Test("send reply rejects stale-revision snapshot for same session")
    func sendReplyRejectsStaleRevision() async throws {
        let (client, sender, dir) = try makeClient()
        defer { try? FileManager.default.removeItem(at: dir) }

        let sessionID = UUID()
        let metaR2 = SessionMetadata(
            sessionID: sessionID,
            revision: 2,
            title: "Active",
            duration: 60,
            cueCount: 0,
            isPlaying: false,
            currentTime: 0
        )
        client.handleReceivedApplicationContext(try metaR2.toPropertyList())

        let staleR1 = PlaybackSnapshot(
            sessionID: sessionID,
            revision: 1,
            currentTime: 42,
            duration: 60,
            currentIndex: 1,
            isPlaying: true,
            serverDate: Date()
        )
        sender.nextReply = try staleR1.toPropertyList()
        client.send(.play)
        try await Task.sleep(for: .milliseconds(50))

        #expect(client.lastSnapshot == nil)
        #expect(client.metadata?.revision == 2)
    }

    @Test("handleReceivedSnapshot rejects older serverDate at same revision")
    func receiveSnapshotRejectsStaleServerDate() async throws {
        let (client, _, dir) = try makeClient()
        defer { try? FileManager.default.removeItem(at: dir) }

        let sessionID = UUID()
        let meta = SessionMetadata(
            sessionID: sessionID,
            revision: 1,
            title: "Active",
            duration: 60,
            cueCount: 0,
            isPlaying: false,
            currentTime: 0
        )
        client.handleReceivedApplicationContext(try meta.toPropertyList())

        let newer = PlaybackSnapshot(
            sessionID: sessionID,
            revision: 1,
            currentTime: 30,
            duration: 60,
            currentIndex: 0,
            isPlaying: true,
            serverDate: Date(timeIntervalSince1970: 1_700_000_010)
        )
        let older = PlaybackSnapshot(
            sessionID: sessionID,
            revision: 1,
            currentTime: 5,
            duration: 60,
            currentIndex: 0,
            isPlaying: false,
            serverDate: Date(timeIntervalSince1970: 1_700_000_000)
        )

        client.handleReceivedSnapshot(try newer.toPropertyList())
        client.handleReceivedSnapshot(try older.toPropertyList())

        #expect(client.lastSnapshot == newer)
        #expect(client.metadata?.isPlaying == true)
        #expect(client.metadata?.currentTime == 30)
    }

    @Test("handleReceivedSnapshot accepts equal serverDate at same revision")
    func receiveSnapshotAcceptsEqualServerDate() async throws {
        let (client, _, dir) = try makeClient()
        defer { try? FileManager.default.removeItem(at: dir) }

        let sessionID = UUID()
        let meta = SessionMetadata(
            sessionID: sessionID,
            revision: 1,
            title: "Active",
            duration: 60,
            cueCount: 0,
            isPlaying: false,
            currentTime: 0
        )
        client.handleReceivedApplicationContext(try meta.toPropertyList())

        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let first = PlaybackSnapshot(
            sessionID: sessionID,
            revision: 1,
            currentTime: 5,
            duration: 60,
            currentIndex: 0,
            isPlaying: true,
            serverDate: date
        )
        let second = PlaybackSnapshot(
            sessionID: sessionID,
            revision: 1,
            currentTime: 5,
            duration: 60,
            currentIndex: 0,
            isPlaying: false,
            serverDate: date
        )

        client.handleReceivedSnapshot(try first.toPropertyList())
        client.handleReceivedSnapshot(try second.toPropertyList())

        #expect(client.lastSnapshot == second)
    }

    @Test("snapshot older than the metadata anchor does not erase the fresher anchor")
    func snapshotOlderThanMetadataAnchorPreservesAnchor() async throws {
        let (client, _, dir) = try makeClient()
        defer { try? FileManager.default.removeItem(at: dir) }

        let sessionID = UUID()
        let anchorDate = Date(timeIntervalSince1970: 1_700_000_060)
        // A metadata context (updateApplicationContext) lands carrying a fresh
        // anchor while playing.
        let meta = SessionMetadata(
            sessionID: sessionID,
            revision: 1,
            title: "Active",
            duration: 600,
            cueCount: 0,
            isPlaying: true,
            currentTime: 90,
            serverDate: anchorDate
        )
        client.handleReceivedApplicationContext(try meta.toPropertyList())

        // An older snapshot (sendMessage) arrives afterward over its separate
        // transport - it must not overwrite the newer metadata anchor.
        let older = PlaybackSnapshot(
            sessionID: sessionID,
            revision: 1,
            currentTime: 30,
            duration: 600,
            currentIndex: 0,
            isPlaying: false,
            serverDate: Date(timeIntervalSince1970: 1_700_000_000)
        )
        client.handleReceivedSnapshot(try older.toPropertyList())

        #expect(client.metadata?.serverDate == anchorDate)
        #expect(client.metadata?.currentTime == 90)
        #expect(client.metadata?.isPlaying == true)
        // progressAnchor still resolves to the fresher metadata source, so the
        // Always-On readout cannot regress to the stale snapshot.
        let anchor = WatchSessionClient.progressAnchor(
            snapshot: client.lastSnapshot,
            metadata: client.metadata
        )
        #expect(anchor?.serverDate == anchorDate)
        #expect(anchor?.currentTime == 90)
    }

    @Test("handleReceivedSnapshot ignores invalid payloads")
    func receiveSnapshotIgnoresInvalid() async throws {
        let (client, _, dir) = try makeClient()
        defer { try? FileManager.default.removeItem(at: dir) }

        client.handleReceivedSnapshot(["nonsense": "value"])
        #expect(client.lastSnapshot == nil)
    }

    @Test("handleReceivedSnapshot rejects the empty sentinel snapshot")
    func receiveSnapshotRejectsEmptySentinel() async throws {
        let (client, _, dir) = try makeClient()
        defer { try? FileManager.default.removeItem(at: dir) }

        client.handleReceivedSnapshot(try PlaybackSnapshot.empty.toPropertyList())
        #expect(client.lastSnapshot == nil)
    }

    @Test("tracks and activeTrackID reflect received metadata")
    func tracksAndActiveTrackIDReflectMetadata() async throws {
        let (client, _, dir) = try makeClient()
        defer { try? FileManager.default.removeItem(at: dir) }

        #expect(client.tracks == [])
        #expect(client.activeTrackID == nil)

        let trackA = TrackInfo(id: UUID(), label: "Original")
        let trackB = TrackInfo(id: UUID(), label: "DFN v3")
        let meta = SessionMetadata(
            sessionID: UUID(),
            revision: 1,
            title: "Multi",
            duration: 60,
            cueCount: 0,
            isPlaying: false,
            currentTime: 0,
            tracks: [trackA, trackB],
            activeTrackID: trackB.id
        )
        client.handleReceivedApplicationContext(try meta.toPropertyList())

        #expect(client.tracks == [trackA, trackB])
        #expect(client.activeTrackID == trackB.id)
    }

    @Test("snapshot updates preserve tracks and activeTrackID")
    func snapshotUpdatesPreserveTracksAndActive() async throws {
        let (client, _, dir) = try makeClient()
        defer { try? FileManager.default.removeItem(at: dir) }

        let sessionID = UUID()
        let trackA = TrackInfo(id: UUID(), label: "A")
        let trackB = TrackInfo(id: UUID(), label: "B")
        let meta = SessionMetadata(
            sessionID: sessionID,
            revision: 1,
            title: "S",
            duration: 60,
            cueCount: 0,
            isPlaying: false,
            currentTime: 0,
            tracks: [trackA, trackB],
            activeTrackID: trackA.id
        )
        client.handleReceivedApplicationContext(try meta.toPropertyList())

        let snapshot = PlaybackSnapshot(
            sessionID: sessionID,
            revision: 1,
            currentTime: 12.5,
            duration: 60,
            currentIndex: 0,
            isPlaying: true,
            serverDate: Date(timeIntervalSince1970: 1_700_000_000)
        )
        client.handleReceivedSnapshot(try snapshot.toPropertyList())

        #expect(client.tracks == [trackA, trackB])
        #expect(client.activeTrackID == trackA.id)
        #expect(client.metadata?.isPlaying == true)
    }

    @Test("send(.switchTrack) encodes track id correctly")
    func sendSwitchTrackEncodes() async throws {
        let (client, sender, dir) = try makeClient()
        defer { try? FileManager.default.removeItem(at: dir) }

        let trackID = UUID()
        client.send(.switchTrack(id: trackID))

        #expect(sender.sentMessages.count == 1)
        let decoded = try WatchCommand(propertyList: sender.sentMessages[0])
        #expect(decoded == .switchTrack(id: trackID))
    }

    // MARK: - Catalog files

    private static let catalogID = UUID(uuidString: "C0C0C0C0-0000-4000-8000-000000000001")!
    private static let fingerprintData = Data((0..<70_000).map { UInt8(truncatingIfNeeded: $0 * 13) })
    private static let subtitleData = Data("1\n00:00:00,000 --> 00:00:01,000\nfirst\n\n2\n00:00:01,000 --> 00:00:02,000\nsecond\n".utf8)

    private struct CatalogClientFixture {
        let client: WatchSessionClient
        let sender: MockSender
        let server: FakeCatalogServer
        let caches: [WatchDownloadEvent.Kind: CatalogFileCache]
        let dir: URL
    }

    private func makeCatalogClient() throws -> CatalogClientFixture {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("client-catalog-\(UUID().uuidString)", isDirectory: true)
        let caches: [WatchDownloadEvent.Kind: CatalogFileCache] = [
            .subtitle: try CatalogFileCache(baseURL: dir.appendingPathComponent("subtitles"), fileExtension: "srt"),
            .fingerprint: try CatalogFileCache(baseURL: dir.appendingPathComponent("fingerprint"), fileExtension: "shazamcatalog"),
        ]
        let server = FakeCatalogServer()
        let downloader = WatchCatalogDownloader(client: server.client, transport: server, caches: caches, sleep: { _ in })
        let sender = MockSender()
        let client = WatchSessionClient(sender: sender, downloader: downloader)
        return CatalogClientFixture(client: client, sender: sender, server: server, caches: caches, dir: dir)
    }

    private static func catalogMeta(
        sessionID: UUID = UUID(),
        catalogID: UUID? = catalogID,
        subtitleSHA: String? = nil,
        fingerprintSHA: String?
    ) -> SessionMetadata {
        SessionMetadata(
            sessionID: sessionID,
            revision: 1,
            title: "Digger",
            duration: 7200,
            cueCount: 2,
            isPlaying: false,
            currentTime: 0,
            fingerprintSHA: fingerprintSHA,
            catalogID: catalogID,
            subtitleSHA: subtitleSHA
        )
    }

    private static func downloadEvents(_ messages: [[String: Any]]) -> [WatchDownloadEvent] {
        reportedCommands(messages).compactMap { command in
            guard case .watchDownload(let event) = command else { return nil }
            return event
        }
    }

    private func waitForFiles(_ client: WatchSessionClient) async throws {
        for _ in 0..<200 where client.cues.isEmpty || !client.hasFingerprint {
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    @Test("a catalog session downloads the subtitle and the fingerprint and reports it to the phone")
    func catalogFilesDownloaded() async throws {
        let fixture = try makeCatalogClient()
        defer { try? FileManager.default.removeItem(at: fixture.dir) }
        let shas = fixture.server.publish(catalogID: Self.catalogID, subtitle: Self.subtitleData, fingerprint: Self.fingerprintData)

        fixture.client.handleReceivedApplicationContext(
            try Self.catalogMeta(subtitleSHA: shas.subtitleSHA, fingerprintSHA: shas.fingerprintSHA).toPropertyList()
        )
        try await waitForFiles(fixture.client)

        #expect(fixture.client.cues.map(\.text) == ["first", "second"])
        #expect(fixture.client.hasFingerprint)
        let done = Self.downloadEvents(fixture.sender.transferredUserInfo).filter { $0.phase == .done }
        #expect(Set(done.map(\.kind)) == [.subtitle, .fingerprint])
    }

    @Test("a file the watch lacks is requested from the phone while it downloads from the catalog")
    func missingFileRequestedFromPhone() async throws {
        let fixture = try makeCatalogClient()
        defer { try? FileManager.default.removeItem(at: fixture.dir) }
        let shas = fixture.server.publish(catalogID: Self.catalogID, subtitle: Self.subtitleData, fingerprint: Self.fingerprintData)
        let subtitleSHA = try #require(shas.subtitleSHA)
        let fingerprintSHA = try #require(shas.fingerprintSHA)

        fixture.client.handleReceivedApplicationContext(
            try Self.catalogMeta(subtitleSHA: subtitleSHA, fingerprintSHA: fingerprintSHA).toPropertyList()
        )

        #expect(Self.sentCommands(fixture.sender.sentMessages) == [
            .requestFile(kind: .fingerprint, sha256: fingerprintSHA),
            .requestFile(kind: .subtitle, sha256: subtitleSHA),
        ])
        try await waitForFiles(fixture.client)
    }

    @Test("a file request the phone did not get is sent again when the phone becomes reachable")
    func fileRequestRepeatedWhenReachable() async throws {
        let fixture = try makeCatalogClient()
        defer { try? FileManager.default.removeItem(at: fixture.dir) }
        fixture.sender.nextError = WatchMessageError.notReachable
        let fingerprintSHA = CatalogFileCache.sha256Hex(of: Self.fingerprintData)
        let request = WatchCommand.requestFile(kind: .fingerprint, sha256: fingerprintSHA)
        fixture.client.handleReceivedApplicationContext(
            try Self.catalogMeta(fingerprintSHA: fingerprintSHA).toPropertyList()
        )
        #expect(Self.sentCommands(fixture.sender.sentMessages) == [request])

        fixture.client.reachabilityChanged(true)

        #expect(Self.sentCommands(fixture.sender.sentMessages).filter { $0 == request }.count == 2)
        #expect(!Self.sentCommands(fixture.sender.transferredUserInfo).contains(request))
    }

    @Test("files received from the phone load the session when the catalog is out of reach")
    func filesFromPhoneLoadSession() async throws {
        let fixture = try makeCatalogClient()
        defer { try? FileManager.default.removeItem(at: fixture.dir) }
        let subtitleSHA = CatalogFileCache.sha256Hex(of: Self.subtitleData)
        let fingerprintSHA = CatalogFileCache.sha256Hex(of: Self.fingerprintData)
        fixture.client.handleReceivedApplicationContext(
            try Self.catalogMeta(subtitleSHA: subtitleSHA, fingerprintSHA: fingerprintSHA).toPropertyList()
        )
        #expect(fixture.client.cues.isEmpty)

        fixture.client.handleReceivedFile(Self.subtitleData, transfer: WatchFileTransfer(kind: .subtitle, sha256: subtitleSHA, queuedAt: Date()))
        fixture.client.handleReceivedFile(Self.fingerprintData, transfer: WatchFileTransfer(kind: .fingerprint, sha256: fingerprintSHA, queuedAt: Date()))

        #expect(fixture.client.cues.map(\.text) == ["first", "second"])
        #expect(fixture.client.hasFingerprint)
        let done = Self.downloadEvents(fixture.sender.transferredUserInfo).filter { $0.phase == .done }
        #expect(done.map(\.source) == [.phone, .phone])
    }

    @Test("cached files are used at once without a download")
    func catalogCacheHit() async throws {
        let fixture = try makeCatalogClient()
        defer { try? FileManager.default.removeItem(at: fixture.dir) }
        let subtitleSHA = CatalogFileCache.sha256Hex(of: Self.subtitleData)
        let fingerprintSHA = CatalogFileCache.sha256Hex(of: Self.fingerprintData)
        try #require(fixture.caches[.subtitle]).save(Self.subtitleData, sha256: subtitleSHA)
        try #require(fixture.caches[.fingerprint]).save(Self.fingerprintData, sha256: fingerprintSHA)

        fixture.client.handleReceivedApplicationContext(
            try Self.catalogMeta(subtitleSHA: subtitleSHA, fingerprintSHA: fingerprintSHA).toPropertyList()
        )

        #expect(fixture.client.cues.count == 2)
        #expect(fixture.client.hasFingerprint)
        #expect(fixture.server.requests.isEmpty)
    }

    @Test("a repeated context neither re-downloads nor drops the loaded files")
    func catalogRepeatedContextKeepsFiles() async throws {
        let fixture = try makeCatalogClient()
        defer { try? FileManager.default.removeItem(at: fixture.dir) }
        let shas = fixture.server.publish(catalogID: Self.catalogID, subtitle: Self.subtitleData, fingerprint: Self.fingerprintData)
        let meta = Self.catalogMeta(subtitleSHA: shas.subtitleSHA, fingerprintSHA: shas.fingerprintSHA)
        fixture.client.handleReceivedApplicationContext(try meta.toPropertyList())
        try await waitForFiles(fixture.client)
        let requests = fixture.server.requests.count

        fixture.client.handleReceivedApplicationContext(try meta.toPropertyList())

        #expect(fixture.server.requests.count == requests)
        #expect(fixture.client.cues.count == 2)
        #expect(fixture.client.hasFingerprint)
    }

    @Test("metadata without a catalog id loads nothing and sends nothing")
    func noCatalogIDLoadsNothing() async throws {
        let fixture = try makeCatalogClient()
        defer { try? FileManager.default.removeItem(at: fixture.dir) }

        fixture.client.handleReceivedApplicationContext(
            try Self.catalogMeta(catalogID: nil, subtitleSHA: "abc", fingerprintSHA: "def").toPropertyList()
        )
        try await Task.sleep(for: .milliseconds(20))

        #expect(fixture.client.cues.isEmpty)
        #expect(!fixture.client.hasFingerprint)
        #expect(fixture.server.requests.isEmpty)
        #expect(fixture.sender.sentMessages.isEmpty)
    }

    @Test("session end clears the subtitles and the fingerprint")
    func sessionEndClearsCatalogFiles() async throws {
        let fixture = try makeCatalogClient()
        defer { try? FileManager.default.removeItem(at: fixture.dir) }
        let fingerprintSHA = CatalogFileCache.sha256Hex(of: Self.fingerprintData)
        try #require(fixture.caches[.fingerprint]).save(Self.fingerprintData, sha256: fingerprintSHA)
        fixture.client.handleReceivedApplicationContext(try Self.catalogMeta(fingerprintSHA: fingerprintSHA).toPropertyList())
        #expect(fixture.client.hasFingerprint)

        fixture.client.handleReceivedApplicationContext(SessionEndedSignal.propertyList())

        #expect(!fixture.client.hasFingerprint)
        #expect(fixture.client.cues.isEmpty)
    }

    @Test("a session switch to one without a fingerprint hides the cached one")
    func sessionSwitchDropsFingerprint() async throws {
        let fixture = try makeCatalogClient()
        defer { try? FileManager.default.removeItem(at: fixture.dir) }
        let fingerprintSHA = CatalogFileCache.sha256Hex(of: Self.fingerprintData)
        try #require(fixture.caches[.fingerprint]).save(Self.fingerprintData, sha256: fingerprintSHA)
        fixture.client.handleReceivedApplicationContext(try Self.catalogMeta(fingerprintSHA: fingerprintSHA).toPropertyList())
        #expect(fixture.client.hasFingerprint)

        fixture.client.handleReceivedApplicationContext(try Self.catalogMeta(fingerprintSHA: nil).toPropertyList())

        #expect(!fixture.client.hasFingerprint)
        #expect(fixture.caches[.fingerprint]?.url(sha256: fingerprintSHA) != nil)
    }

    @Test("snapshot updates keep the metadata fingerprint and catalog fields")
    func snapshotKeepsCatalogFields() async throws {
        let (client, _, dir) = try makeClient()
        defer { try? FileManager.default.removeItem(at: dir) }
        let sessionID = UUID()
        let meta = Self.catalogMeta(sessionID: sessionID, subtitleSHA: "srt", fingerprintSHA: "abc")
        client.handleReceivedApplicationContext(try meta.toPropertyList())

        let snapshot = PlaybackSnapshot(
            sessionID: sessionID,
            revision: 1,
            currentTime: 42,
            duration: 7200,
            currentIndex: 0,
            isPlaying: true,
            serverDate: Date()
        )
        client.handleReceivedSnapshot(try snapshot.toPropertyList())

        #expect(client.metadata?.currentTime == 42)
        #expect(client.metadata?.fingerprintSHA == "abc")
        #expect(client.metadata?.catalogID == Self.catalogID)
        #expect(client.metadata?.subtitleSHA == "srt")
    }

    // MARK: - Cinema listen

    @MainActor
    final class FakeListener: CinemaListening {
        private(set) var onEvent: (@MainActor (ListenEvent) -> Void)?
        private(set) var cancelCount = 0

        func start(onEvent: @escaping @MainActor (ListenEvent) -> Void) {
            self.onEvent = onEvent
            onEvent(ListenEvent(phase: .started, listenSeconds: 0))
        }

        func cancel() {
            cancelCount += 1
            send(.cancelled)
        }

        func send(_ phase: ListenEvent.Phase, seconds: Double = 1) {
            let handler = onEvent
            if phase != .started { onEvent = nil }
            handler?(ListenEvent(phase: phase, listenSeconds: seconds))
        }

        func emit(_ phase: ListenEvent.Phase, seconds: Double = 1, compute: Double? = nil) {
            onEvent?(ListenEvent(phase: phase, listenSeconds: seconds, compute: compute))
        }
    }

    private static func sentCommands(_ messages: [[String: Any]]) -> [WatchCommand] {
        messages.compactMap { try? WatchCommand(propertyList: $0) }
    }

    private static func reportedCommands(_ transfers: [[String: Any]]) -> [WatchCommand] {
        sentCommands(transfers).map { command in
            switch command {
            case .listenEvent(var update):
                update.eventDate = nil
                return .listenEvent(update)
            case .watchDownload(var event):
                event.eventDate = nil
                return .watchDownload(event)
            default:
                return command
            }
        }
    }

    private func makeListeningClient() throws -> (WatchSessionClient, MockSender, FakeListener, URL) {
        let fixture = try makeCatalogClient()
        try #require(fixture.caches[.fingerprint]).save(Self.fingerprintData, sha256: Self.listeningSHA)
        fixture.client.handleReceivedApplicationContext(try Self.catalogMeta(fingerprintSHA: Self.listeningSHA).toPropertyList())
        let listener = FakeListener()
        fixture.client.makeContinuousListener = { _ in listener }
        fixture.client.makeListenID = { testListenID }
        fixture.sender.sentMessages = []
        return (fixture.client, fixture.sender, listener, fixture.dir)
    }

    private static let listeningSHA = CatalogFileCache.sha256Hex(of: fingerprintData)

    private static let listenMatch = FingerprintMatch(
        trackTime: 612.5,
        matchDate: Date(timeIntervalSince1970: 1_000_000),
        chunkStart: 600
    )

    @Test("a listen the process never finished is reported once as aborted")
    func unfinishedListenReportedAsAborted() throws {
        let (client, sender, dir) = try makeClient()
        defer { try? FileManager.default.removeItem(at: dir) }
        let markerURL = dir.appendingPathComponent("marker.json")
        let crashed = ListenTelemetry(markerURL: markerURL, interval: .seconds(3600), sample: Self.sample)
        crashed.begin(listenID: testListenID)
        client.telemetry = ListenTelemetry(markerURL: markerURL, sample: Self.sample)

        client.takeAbortedListen()
        client.reportAbortedListen()
        client.reportAbortedListen()

        let commands = Self.sentCommands(sender.transferredUserInfo)
        #expect(commands.count == 1)
        guard case .watchAborted(let telemetry) = commands.first else {
            Issue.record("expected watchAborted, got \(commands)")
            return
        }
        #expect(telemetry.listenID == testListenID)
        #expect(telemetry.samples.count == 1)
        #expect(!FileManager.default.fileExists(atPath: markerURL.path))
    }

    @Test("a mark captured at the flag tap reports the watch's film position and the chosen kind through the transfer queue")
    func markReported() throws {
        let (client, sender, dir) = try makeClient()
        defer { try? FileManager.default.removeItem(at: dir) }
        let markDate = Date(timeIntervalSince1970: 4_000_000)
        client.now = { markDate }
        let meta = SessionMetadata(
            sessionID: UUID(), revision: 1, title: "Digger",
            duration: 7200, cueCount: 0, isPlaying: false, currentTime: 321
        )
        client.handleReceivedApplicationContext(try meta.toPropertyList())

        let point = client.markPoint()
        client.now = { markDate.addingTimeInterval(5) }
        var audio = point
        audio.kind = .audio
        client.send(point)
        client.send(audio)

        #expect(Self.sentCommands(sender.transferredUserInfo) == [
            .syncMark(SyncMark(eventDate: markDate, position: 321)),
            .syncMark(SyncMark(eventDate: markDate, position: 321, kind: .audio)),
        ])
        #expect(sender.sentMessages.isEmpty)
    }

    @Test("listen all film keeps listening and sends a shift between 1 and 10 s to the phone as a correction, with no prompt")
    func autoListenCorrectsSmallShifts() throws {
        let (client, sender, listener, dir) = try makeAutoClient()
        defer { try? FileManager.default.removeItem(at: dir) }
        let meta = try #require(client.metadata)

        client.startAutoListen()
        #expect(client.autoListen.isOn)

        listener.emit(.matched(Self.autoMatch(delta: 0.6)))
        #expect(client.autoListen.lastMatch == Self.autoMatch(delta: 0.6))
        #expect(client.autoListen.suggestion == nil)

        listener.emit(.matched(Self.autoMatch(delta: -2.5)))
        #expect(client.autoListen.suggestion == nil)
        #expect(Self.sentCommands(sender.transferredUserInfo).last == .autoSync(
            sessionID: meta.sessionID,
            trackTime: -2.5,
            matchDate: Self.autoNow,
            sha256: try #require(meta.fingerprintSHA),
            listenID: testListenID,
            sentAt: Self.autoNow
        ))
        #expect(sender.sentMessages.isEmpty)

        listener.emit(.matched(Self.autoMatch(delta: 0.2)))
        #expect(client.autoListen.suggestion == nil)
        #expect(client.autoListen.isOn)

        let phases = Self.reportedCommands(sender.transferredUserInfo).compactMap { command -> ListenUpdate.Phase? in
            guard case .listenEvent(let update) = command else { return nil }
            return update.phase
        }
        #expect(phases == [.start, .match, .match, .correct, .match])
    }

    private static func autoSyncs(_ sender: MockSender) -> [WatchCommand] {
        sentCommands(sender.transferredUserInfo).filter { if case .autoSync = $0 { true } else { false } }
    }

    private static func with(_ meta: SessionMetadata, ack: CommandAck) -> SessionMetadata {
        SessionMetadata(
            sessionID: meta.sessionID, revision: meta.revision, title: meta.title, duration: meta.duration, cueCount: meta.cueCount,
            isPlaying: meta.isPlaying, currentTime: meta.currentTime, tracks: meta.tracks, activeTrackID: meta.activeTrackID,
            serverDate: meta.serverDate, fingerprintSHA: meta.fingerprintSHA, catalogID: meta.catalogID, subtitleSHA: meta.subtitleSHA,
            correction: meta.correction, ack: ack
        )
    }

    @Test("a correction waits for its ack in the context: the ack sets the last fix, and the next match corrects again")
    func autoSyncAckSetsLastFix() throws {
        let (client, sender, listener, dir) = try makeAutoClient()
        defer { try? FileManager.default.removeItem(at: dir) }
        let meta = try #require(client.metadata)
        let clock = Clock()
        client.now = { clock.date }
        client.startAutoListen()
        let sentAt = clock.date

        listener.emit(.matched(FingerprintMatch(trackTime: 2.5, matchDate: clock.date, chunkStart: 0)))
        clock.date += 3
        listener.emit(.matched(FingerprintMatch(trackTime: 2.5, matchDate: clock.date, chunkStart: 0)))
        #expect(Self.autoSyncs(sender).count == 1)

        client.handleReceivedApplicationContext(try Self.with(meta, ack: CommandAck(sentAt: sentAt, applied: true)).toPropertyList())
        #expect(client.autoListen.lastFix == AutoListenState.Fix(shift: 2.5, position: 0))

        listener.emit(.matched(FingerprintMatch(trackTime: 2.5, matchDate: clock.date, chunkStart: 0)))
        #expect(Self.autoSyncs(sender).count == 2)
    }

    @Test("without an ack the watch corrects again after the ack timeout, and an ack of a dropped command sets no last fix")
    func autoSyncAckTimeout() throws {
        let (client, sender, listener, dir) = try makeAutoClient()
        defer { try? FileManager.default.removeItem(at: dir) }
        let meta = try #require(client.metadata)
        let clock = Clock()
        client.now = { clock.date }
        client.startAutoListen()

        listener.emit(.matched(FingerprintMatch(trackTime: 2.5, matchDate: clock.date, chunkStart: 0)))
        clock.date += WatchSessionClient.ackTimeout - 0.1
        listener.emit(.matched(FingerprintMatch(trackTime: 2.5, matchDate: clock.date, chunkStart: 0)))
        #expect(Self.autoSyncs(sender).count == 1)
        clock.date += 0.2
        let secondSentAt = clock.date
        listener.emit(.matched(FingerprintMatch(trackTime: 2.5, matchDate: clock.date, chunkStart: 0)))
        #expect(Self.autoSyncs(sender).count == 2)

        client.handleReceivedApplicationContext(try Self.with(meta, ack: CommandAck(sentAt: secondSentAt, applied: false)).toPropertyList())
        #expect(client.autoListen.lastFix == nil)
        listener.emit(.matched(FingerprintMatch(trackTime: 2.5, matchDate: clock.date, chunkStart: 0)))
        #expect(Self.autoSyncs(sender).count == 3)
        #expect(sender.sentMessages.filter { (try? WatchCommand(propertyList: $0)).map { if case .autoSync = $0 { true } else { false } } ?? false }.isEmpty)
    }

    @Test("each received context is reported with the phone's push date and the receipt date")
    func contextReceiptReported() throws {
        let (client, sender, dir) = try makeClient()
        defer { try? FileManager.default.removeItem(at: dir) }
        let serverDate = Date(timeIntervalSince1970: 6_000_000)
        let receivedAt = serverDate.addingTimeInterval(0.4)
        client.now = { receivedAt }
        let meta = SessionMetadata(
            sessionID: UUID(), revision: 1, title: "Digger",
            duration: 7200, cueCount: 0, isPlaying: true, currentTime: 10, serverDate: serverDate
        )

        client.receiveApplicationContext(try meta.toPropertyList())

        #expect(Self.sentCommands(sender.transferredUserInfo) == [.contextReceipt(ContextReceipt(serverDate: serverDate, receivedAt: receivedAt))])
        #expect(client.metadata == meta)
    }

    @Test("a listen all film started right after launch is not reported as the aborted one")
    func listenAfterLaunchNotAborted() throws {
        let (client, sender, listener, dir) = try makeListeningClient()
        defer { try? FileManager.default.removeItem(at: dir) }
        let markerURL = dir.appendingPathComponent("marker.json")
        client.telemetry = ListenTelemetry(markerURL: markerURL, interval: .seconds(3600), sample: Self.sample)

        client.takeAbortedListen()
        client.startAutoListen()
        client.reportAbortedListen()

        #expect(!Self.sentCommands(sender.transferredUserInfo).contains { command in
            if case .watchAborted = command { return true }
            return false
        })
        #expect(FileManager.default.fileExists(atPath: markerURL.path))
        listener.send(.interrupted, seconds: 120)
        #expect(!FileManager.default.fileExists(atPath: markerURL.path))
    }

    @Test("watch listen events go through the transfer queue with the watch's event date")
    func watchListenEventsQueuedWithDate() throws {
        let (client, sender, listener, dir) = try makeListeningClient()
        defer { try? FileManager.default.removeItem(at: dir) }
        let eventDate = Date(timeIntervalSince1970: 2_000_000)
        client.now = { eventDate }

        client.startAutoListen()
        listener.send(.interrupted, seconds: 120)

        let reported = Self.sentCommands(sender.transferredUserInfo).compactMap { command -> ListenUpdate? in
            guard case .listenEvent(let update) = command else { return nil }
            return update
        }
        #expect(reported.map(\.phase) == [.start, .interrupted])
        #expect(reported.allSatisfy { $0.eventDate == eventDate })
        #expect(!Self.sentCommands(sender.sentMessages).contains { command in
            if case .listenEvent = command { return true }
            return false
        })
    }

    @Test("a watch listen samples telemetry and reports it after the final event")
    func watchListenReportsSamples() throws {
        let (client, sender, listener, dir) = try makeListeningClient()
        defer { try? FileManager.default.removeItem(at: dir) }
        let markerURL = dir.appendingPathComponent("marker.json")
        var clock = Date(timeIntervalSince1970: 3_000_000)
        client.telemetry = ListenTelemetry(markerURL: markerURL, interval: .seconds(3600), now: { clock }, sample: Self.sample)

        client.startAutoListen()
        #expect(FileManager.default.fileExists(atPath: markerURL.path))
        clock += 5
        client.telemetry?.record()
        clock += 3
        listener.send(.interrupted, seconds: 8)

        let commands = Self.sentCommands(sender.transferredUserInfo)
        guard case .watchSamples(let telemetry) = commands.last else {
            Issue.record("expected watchSamples last, got \(commands)")
            return
        }
        #expect(telemetry.listenID == testListenID)
        #expect(telemetry.samples.map(\.listenSeconds) == [0, 5, 8])
        #expect(!FileManager.default.fileExists(atPath: markerURL.path))
    }

    @Test("a snapshot message still goes to the snapshot path")
    func snapshotMessageStillRouted() throws {
        let (client, _, _, dir) = try makeListeningClient()
        defer { try? FileManager.default.removeItem(at: dir) }
        let meta = try #require(client.metadata)
        let snapshot = PlaybackSnapshot(
            sessionID: meta.sessionID, revision: meta.revision,
            currentTime: 42, duration: 7200, currentIndex: 0,
            isPlaying: true, serverDate: Date()
        )

        client.handleReceivedMessage(try snapshot.toPropertyList())

        #expect(client.lastSnapshot?.currentTime == 42)
    }

    private func makeAutoClient() throws -> (WatchSessionClient, MockSender, FakeListener, URL) {
        let (client, sender, _, dir) = try makeListeningClient()
        let listener = FakeListener()
        client.makeContinuousListener = { _ in listener }
        client.now = { Self.autoNow }
        return (client, sender, listener, dir)
    }

    private static let autoNow = Date(timeIntervalSince1970: 5_000_000)

    private static func autoMatch(delta: Double) -> FingerprintMatch {
        FingerprintMatch(trackTime: delta, matchDate: autoNow, chunkStart: 0)
    }

    @MainActor
    private final class Clock {
        var date = WatchSessionClientTests.autoNow
    }

    private static func sessionRequests(_ sender: MockSender) -> Int {
        sentCommands(sender.sentMessages).filter { $0 == .requestSession }.count
    }

    @Test("listen all film asks the phone for the session once per probe interval")
    func autoListenProbesSession() throws {
        let (client, sender, listener, dir) = try makeAutoClient()
        defer { try? FileManager.default.removeItem(at: dir) }
        let clock = Clock()
        client.now = { clock.date }
        client.startAutoListen()

        clock.date += WatchSessionClient.sessionProbeInterval - 1
        listener.emit(.noMatch)
        #expect(Self.sessionRequests(sender) == 0)

        clock.date += 1
        listener.emit(.noMatch)
        listener.emit(.noMatch)
        #expect(Self.sessionRequests(sender) == 1)

        clock.date += WatchSessionClient.sessionProbeInterval
        listener.emit(.noMatch)
        #expect(Self.sessionRequests(sender) == 2)
        #expect(client.autoListen.isOn)
    }

    @Test("listen all film stops when the phone answers that it has no session")
    func autoListenStopsWithoutPhoneSession() async throws {
        let (client, sender, listener, dir) = try makeAutoClient()
        defer { try? FileManager.default.removeItem(at: dir) }
        let clock = Clock()
        client.now = { clock.date }
        client.startAutoListen()
        sender.nextReply = try PlaybackSnapshot.empty.toPropertyList()

        clock.date += WatchSessionClient.sessionProbeInterval
        listener.emit(.noMatch)
        for _ in 0..<200 where client.autoListen.isOn {
            try await Task.sleep(for: .milliseconds(5))
        }

        #expect(!client.autoListen.isOn)
        #expect(!client.autoListen.resumesOnActivation)
        #expect(listener.cancelCount == 1)
        #expect(client.metadata == nil)
    }

    @Test("listen all film goes on when the phone still has the session")
    func autoListenKeepsRunningWithPhoneSession() async throws {
        let (client, sender, listener, dir) = try makeAutoClient()
        defer { try? FileManager.default.removeItem(at: dir) }
        let clock = Clock()
        client.now = { clock.date }
        client.startAutoListen()
        let sessionID = try #require(client.metadata?.sessionID)
        sender.nextReply = try PlaybackSnapshot(
            sessionID: sessionID, revision: 1, currentTime: 10, duration: 7200, currentIndex: 0,
            isPlaying: true, serverDate: clock.date, activeTrackID: nil, volume: nil
        ).toPropertyList()

        clock.date += WatchSessionClient.sessionProbeInterval
        listener.emit(.noMatch)
        try await Task.sleep(for: .milliseconds(50))

        #expect(Self.sessionRequests(sender) == 1)
        #expect(client.autoListen.isOn)
        #expect(client.metadata != nil)
    }

    @Test("Undo sends undoSync, and for two minutes after it a shift up to 10 s is a prompt again")
    func undoPausesCorrections() async throws {
        let (client, sender, listener, dir) = try makeAutoClient()
        defer { try? FileManager.default.removeItem(at: dir) }
        let meta = try #require(client.metadata)
        let clock = Clock()
        client.now = { clock.date }
        sender.nextError = WatchMessageError.notReachable

        client.startAutoListen()
        client.undoAutoSync()
        #expect(Self.sentCommands(sender.sentMessages).last == .undoSync(sessionID: meta.sessionID))
        #expect(client.autoListen.correctionsPausedUntil == clock.date.addingTimeInterval(120))
        #expect(Self.watchListenUpdates(sender).map(\.phase) == [.undo])

        for _ in 0..<200 where client.autoListen.suggestion == nil {
            listener.emit(.matched(Self.autoMatch(delta: 2)))
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(client.autoListen.suggestion == Self.autoMatch(delta: 2))
        #expect(!Self.sentCommands(sender.transferredUserInfo).contains { if case .autoSync = $0 { true } else { false } })

        clock.date += 120
        listener.emit(.matched(FingerprintMatch(trackTime: 2, matchDate: clock.date, chunkStart: 0)))
        #expect(client.autoListen.suggestion == nil)
        #expect(Self.sentCommands(sender.transferredUserInfo).contains { if case .autoSync = $0 { true } else { false } })
    }

    @Test("the correction comes from the newer of the snapshot and the metadata, as the position does")
    func newerMetadataDropsCorrection() throws {
        let (client, _, _, dir) = try makeAutoClient()
        defer { try? FileManager.default.removeItem(at: dir) }
        let meta = try #require(client.metadata)
        let snapshotDate = Date().addingTimeInterval(-20)
        client.lastSnapshot = PlaybackSnapshot(
            sessionID: meta.sessionID, revision: meta.revision, currentTime: 100, duration: 7200, currentIndex: 0,
            isPlaying: true, serverDate: snapshotDate,
            correction: PlaybackSnapshot.Correction(shift: 3, startedAt: snapshotDate)
        )
        #expect(client.runningCorrection != nil)

        client.metadata = SessionMetadata(
            sessionID: meta.sessionID, revision: meta.revision, title: meta.title, duration: 7200, cueCount: meta.cueCount,
            isPlaying: true, currentTime: 50, tracks: meta.tracks, activeTrackID: meta.activeTrackID, serverDate: Date().addingTimeInterval(-10),
            fingerprintSHA: meta.fingerprintSHA, catalogID: meta.catalogID, subtitleSHA: meta.subtitleSHA
        )

        #expect(client.runningCorrection == nil)
        #expect(abs(client.interpolatedTime - 60) < 0.5)

        let rebroadcast = PlaybackSnapshot.Correction(shift: 2, startedAt: Date().addingTimeInterval(-12))
        client.metadata = SessionMetadata(
            sessionID: meta.sessionID, revision: meta.revision, title: meta.title, duration: 7200, cueCount: meta.cueCount,
            isPlaying: true, currentTime: 50, tracks: meta.tracks, activeTrackID: meta.activeTrackID, serverDate: Date().addingTimeInterval(-10),
            fingerprintSHA: meta.fingerprintSHA, catalogID: meta.catalogID, subtitleSHA: meta.subtitleSHA, correction: rebroadcast
        )
        #expect(client.runningCorrection == rebroadcast)
    }

    @Test("an Undo the phone answers with nothing to undo clears the last fix")
    func emptyUndoAnswerClearsLastFix() async throws {
        let (client, sender, _, dir) = try makeAutoClient()
        defer { try? FileManager.default.removeItem(at: dir) }
        client.startAutoListen()
        client.autoListen.lastFix = AutoListenState.Fix(shift: 2, position: 600)
        sender.nextReply = try PlaybackSnapshot.empty.toPropertyList()

        client.undoAutoSync()
        for _ in 0..<200 where client.autoListen.lastFix != nil {
            try await Task.sleep(for: .milliseconds(5))
        }

        #expect(client.autoListen.lastFix == nil)
    }

    @Test("a match during a running correction takes the candidate nearest to where the correction will end")
    func nearestCandidateUsesSettledPosition() throws {
        let (client, sender, listener, dir) = try makeAutoClient()
        defer { try? FileManager.default.removeItem(at: dir) }
        let meta = try #require(client.metadata)
        client.lastSnapshot = PlaybackSnapshot(
            sessionID: meta.sessionID, revision: meta.revision, currentTime: 100, duration: 7200, currentIndex: 0,
            isPlaying: false, serverDate: Date(),
            correction: PlaybackSnapshot.Correction(shift: 5, startedAt: Self.autoNow)
        )

        client.startAutoListen()
        listener.emit(.matched(FingerprintMatch(
            trackTime: 102.5, matchDate: Self.autoNow, chunkStart: 90,
            alternatives: [FingerprintMatch.Alternative(trackTime: 105, chunkStart: 95)]
        )))

        let reported = Self.watchListenUpdates(sender)
        #expect(reported.map(\.phase) == [.match])
        #expect(reported.first?.trackTime == 105)
        #expect(!Self.sentCommands(sender.transferredUserInfo).contains { if case .autoSync = $0 { true } else { false } })
    }

    @Test("an Undo that does not reach the phone keeps the last fix so it can be tried again")
    func failedUndoKeepsLastFix() async throws {
        let (client, sender, _, dir) = try makeAutoClient()
        defer { try? FileManager.default.removeItem(at: dir) }
        client.startAutoListen()
        let fix = AutoListenState.Fix(shift: 2, position: 600)
        client.autoListen.lastFix = fix
        sender.nextError = WatchMessageError.notReachable

        client.undoAutoSync()
        try await Task.sleep(for: .milliseconds(50))

        #expect(client.autoListen.lastFix == fix)
    }

    @Test("a listen all film that restarts after an interruption keeps the pause after an Undo")
    func restartKeepsUndoPause() throws {
        let (client, sender, listener, dir) = try makeAutoClient()
        defer { try? FileManager.default.removeItem(at: dir) }
        sender.holdsReplies = true
        client.startAutoListen()
        client.undoAutoSync()
        let pausedUntil = try #require(client.autoListen.correctionsPausedUntil)

        listener.send(.interrupted, seconds: 30)
        #expect(client.autoListen.correctionsPausedUntil == pausedUntil)
        client.resumeAutoListen()

        #expect(client.autoListen.isOn)
        #expect(client.autoListen.correctionsPausedUntil == pausedUntil)
    }

    @Test("a match during a running correction is measured against where the correction will end")
    func autoListenMeasuresAgainstSettledPosition() throws {
        let (client, sender, listener, dir) = try makeAutoClient()
        defer { try? FileManager.default.removeItem(at: dir) }
        let meta = try #require(client.metadata)
        client.lastSnapshot = PlaybackSnapshot(
            sessionID: meta.sessionID, revision: meta.revision, currentTime: 100, duration: 7200, currentIndex: 0,
            isPlaying: false, serverDate: Date(),
            correction: PlaybackSnapshot.Correction(shift: 3, startedAt: Self.autoNow)
        )

        client.startAutoListen()
        listener.emit(.matched(FingerprintMatch(trackTime: 103.2, matchDate: Self.autoNow, chunkStart: 0)))

        #expect(Self.watchListenUpdates(sender).map(\.phase) == [.match])
        #expect(abs((Self.watchListenUpdates(sender).first?.watchDelta ?? 0) - 0.2) < 0.01)
    }

    @Test("listen all film takes the candidate nearest to the playing position and reports its spread")
    func autoListenPicksNearestCandidate() throws {
        let (client, sender, listener, dir) = try makeAutoClient()
        defer { try? FileManager.default.removeItem(at: dir) }
        let position = client.interpolatedTime
        let far = FingerprintMatch(
            trackTime: position + 90, matchDate: Self.autoNow, chunkStart: 4761,
            alternatives: [FingerprintMatch.Alternative(trackTime: position + 0.5, chunkStart: 4671)]
        )

        client.startAutoListen()
        listener.emit(.matched(far))

        #expect(client.autoListen.lastMatch?.trackTime == position + 0.5)
        #expect(client.autoListen.suggestion == nil)
        #expect(client.autoListen.pending == nil)
        let reported = Self.reportedCommands(sender.transferredUserInfo).compactMap { command -> ListenUpdate? in
            guard case .listenEvent(let update) = command, update.phase == .match else { return nil }
            return update
        }
        #expect(reported.map(\.trackTime) == [position + 0.5])
        #expect(reported.map(\.spread) == [89.5])
    }

    @Test("listen all film reports the compute time of every match and no-match")
    func autoListenReportsCompute() throws {
        let (client, sender, listener, dir) = try makeAutoClient()
        defer { try? FileManager.default.removeItem(at: dir) }
        let match = FingerprintMatch(trackTime: client.interpolatedTime, matchDate: Self.autoNow, chunkStart: 4671)

        client.startAutoListen()
        listener.emit(.noMatch, compute: 0.25)
        listener.emit(.matched(match), compute: 0.5)

        let reported = Self.reportedCommands(sender.transferredUserInfo).compactMap { command -> Double? in
            guard case .listenEvent(let update) = command else { return nil }
            return update.compute
        }
        #expect(reported == [0.25, 0.5])
    }

    private static func watchListenUpdates(_ sender: MockSender) -> [ListenUpdate] {
        reportedCommands(sender.transferredUserInfo).compactMap { command -> ListenUpdate? in
            guard case .listenEvent(let update) = command, update.phase != .start else { return nil }
            return update
        }
    }

    @Test("a listen all film match reports the shift the watch computed and every other candidate")
    func autoListenReportsWatchDeltaAndAlternatives() throws {
        let (client, sender, listener, dir) = try makeAutoClient()
        defer { try? FileManager.default.removeItem(at: dir) }
        let position = client.interpolatedTime
        let other = FingerprintMatch.Alternative(trackTime: position + 90, chunkStart: 4761)
        let match = FingerprintMatch(trackTime: position + 0.5, matchDate: Self.autoNow, chunkStart: 4671, alternatives: [other])

        client.startAutoListen()
        listener.emit(.matched(match))

        let reported = Self.watchListenUpdates(sender)
        #expect(reported.map(\.phase) == [.match])
        #expect(reported.first?.watchDelta == 0.5)
        #expect(reported.first?.alternatives == [other])
    }

    @Test("a suggestion is reported as a prompt when it appears and as a dismiss when the user rejects it")
    func autoListenReportsPromptAndDismiss() throws {
        let (client, sender, listener, dir) = try makeAutoClient()
        defer { try? FileManager.default.removeItem(at: dir) }
        let position = client.interpolatedTime

        client.startAutoListen()
        listener.emit(.matched(FingerprintMatch(trackTime: position + 12, matchDate: Self.autoNow, chunkStart: 10)))
        listener.emit(.matched(FingerprintMatch(trackTime: position + 12.5, matchDate: Self.autoNow, chunkStart: 10)))
        client.dismissAutoSuggestion()

        let reported = Self.watchListenUpdates(sender)
        #expect(reported.map(\.phase) == [.match, .match, .prompt, .dismiss])
        #expect(reported.map(\.watchDelta) == [12, 12.5, 12.5, 12.5])
        #expect(reported.map(\.trackTime) == [position + 12, position + 12.5, position + 12.5, position + 12.5])
        #expect(client.autoListen.suggestion == nil)
    }

    @Test("a dismiss with no suggestion on screen reports nothing")
    func dismissWithoutSuggestionIsSilent() throws {
        let (client, sender, _, dir) = try makeAutoClient()
        defer { try? FileManager.default.removeItem(at: dir) }

        client.startAutoListen()
        client.dismissAutoSuggestion()

        #expect(Self.watchListenUpdates(sender).isEmpty)
    }

    @Test("a shift over 3 s is suggested only after a second match that advanced with the clock")
    func autoListenConfirmsLargeShifts() throws {
        let (client, _, listener, dir) = try makeAutoClient()
        defer { try? FileManager.default.removeItem(at: dir) }
        var clock = Self.autoNow
        client.now = { clock }

        client.startAutoListen()
        let first = FingerprintMatch(trackTime: 20, matchDate: clock, chunkStart: 0)
        listener.emit(.matched(first))
        #expect(client.autoListen.suggestion == nil)
        #expect(client.autoListen.pending == first)

        clock += 6
        let second = FingerprintMatch(trackTime: 26, matchDate: clock, chunkStart: 0)
        listener.emit(.matched(second))
        #expect(client.autoListen.suggestion == second)
        #expect(client.autoListen.pending == nil)
    }

    @Test("applying a suggestion sends applySync and keeps listening")
    func autoListenApply() throws {
        let (client, sender, listener, dir) = try makeAutoClient()
        defer { try? FileManager.default.removeItem(at: dir) }
        let meta = try #require(client.metadata)

        client.startAutoListen()
        listener.emit(.matched(Self.autoMatch(delta: 13)))
        listener.emit(.matched(Self.autoMatch(delta: 13)))
        sender.sentMessages = []
        client.performListenAction()

        #expect(Self.sentCommands(sender.sentMessages) == [.applySync(
            sessionID: meta.sessionID,
            trackTime: 13,
            matchDate: Self.autoNow,
            source: .watch,
            sha256: try #require(meta.fingerprintSHA),
            listenID: testListenID
        )])
        #expect(client.autoListen.suggestion == nil)
        #expect(client.autoListen.isOn)
        #expect(listener.cancelCount == 0)
    }

    @Test("a match that lands before the phone answered an apply raises no new prompt")
    func autoListenIgnoresMatchesUntilApplyAnswered() async throws {
        let (client, sender, listener, dir) = try makeAutoClient()
        defer { try? FileManager.default.removeItem(at: dir) }
        let meta = try #require(client.metadata)
        client.startAutoListen()
        listener.emit(.matched(Self.autoMatch(delta: 11.8)))
        listener.emit(.matched(Self.autoMatch(delta: 11.8)))
        #expect(client.autoListen.suggestion != nil)

        sender.holdsReplies = true
        client.applyAutoSuggestion()
        listener.emit(.matched(Self.autoMatch(delta: 11.75)))

        #expect(client.autoListen.suggestion == nil)
        #expect(Self.watchListenUpdates(sender).map(\.phase) == [.match, .match, .prompt, .match])

        let answered = PlaybackSnapshot(
            sessionID: meta.sessionID, revision: meta.revision, currentTime: 11.8, duration: 7200, currentIndex: 0,
            isPlaying: false, serverDate: Self.autoNow, activeTrackID: nil, volume: nil
        )
        try #require(sender.heldReplies.last).reply(try answered.toPropertyList())
        for _ in 0..<200 where client.lastSnapshot != answered {
            try await Task.sleep(for: .milliseconds(5))
        }
        listener.emit(.matched(Self.autoMatch(delta: 11.75)))
        #expect(client.autoListen.suggestion == nil)

        listener.emit(.matched(Self.autoMatch(delta: 25)))
        listener.emit(.matched(Self.autoMatch(delta: 25)))
        #expect(client.autoListen.suggestion == Self.autoMatch(delta: 25))
    }

    @Test("a failed apply lets the next match prompt again")
    func autoListenPromptsAgainAfterFailedApply() async throws {
        let (client, sender, listener, dir) = try makeAutoClient()
        defer { try? FileManager.default.removeItem(at: dir) }
        client.startAutoListen()
        listener.emit(.matched(Self.autoMatch(delta: 11.8)))
        listener.emit(.matched(Self.autoMatch(delta: 11.8)))

        sender.nextError = WatchMessageError.notReachable
        client.applyAutoSuggestion()
        for _ in 0..<200 where client.autoListen.suggestion == nil {
            listener.emit(.matched(Self.autoMatch(delta: 11.8)))
            try await Task.sleep(for: .milliseconds(5))
        }

        #expect(client.autoListen.suggestion == Self.autoMatch(delta: 11.8))
    }

    @Test("listen all film stops on its own once the position has passed the last subtitle line")
    func autoListenStopsAfterLastLine() throws {
        let (client, _, listener, dir) = try makeAutoClient()
        defer { try? FileManager.default.removeItem(at: dir) }
        let meta = try #require(client.metadata)
        client.cues = [Subtitle(index: 1, start: 100, end: 102, text: "first"), Subtitle(index: 2, start: 10_140, end: 10_147.75, text: "last")]
        func position(_ seconds: Double) {
            client.lastSnapshot = PlaybackSnapshot(
                sessionID: meta.sessionID, revision: meta.revision, currentTime: seconds, duration: 10_452, currentIndex: 0,
                isPlaying: false, serverDate: Date()
            )
        }

        client.startAutoListen()
        position(10_147)
        listener.emit(.noMatch)
        #expect(client.autoListen.isOn)
        #expect(listener.cancelCount == 0)

        position(10_148)
        listener.emit(.noMatch)
        #expect(listener.cancelCount == 1)
        #expect(!client.autoListen.isOn)
        #expect(!client.autoListen.resumesOnActivation)
    }

    @Test("stopping listen all film cancels the listener and resets the state")
    func autoListenStop() throws {
        let (client, sender, listener, dir) = try makeAutoClient()
        defer { try? FileManager.default.removeItem(at: dir) }

        client.startAutoListen()
        client.stopAutoListen()

        #expect(listener.cancelCount == 1)
        #expect(client.autoListen == AutoListenState())
        #expect(Self.reportedCommands(sender.transferredUserInfo).last == .listenEvent(ListenUpdate(listenID: testListenID, source: .watch, phase: .cancel, listenSeconds: 1)))
    }

    @Test("a listener failure ends listen all film with the error shown")
    func autoListenFailure() throws {
        let (client, _, listener, dir) = try makeAutoClient()
        defer { try? FileManager.default.removeItem(at: dir) }

        client.startAutoListen()
        listener.send(.failed("catalog: broken"))

        #expect(!client.autoListen.isOn)
        #expect(client.autoListen.error == "catalog: broken")
    }

    @Test("listen all film that was interrupted starts again on the next wake")
    func autoListenResumesAfterInterruption() throws {
        let (client, sender, listener, dir) = try makeAutoClient()
        defer { try? FileManager.default.removeItem(at: dir) }
        var started = 0
        client.makeContinuousListener = { _ in
            started += 1
            return listener
        }

        client.startAutoListen()
        listener.send(.interrupted)
        #expect(!client.autoListen.isOn)
        #expect(client.autoListen.resumesOnActivation)

        client.resumeAutoListen()

        #expect(started == 2)
        #expect(client.autoListen.isOn)
        #expect(client.autoListen.error == nil)
        let phases = Self.reportedCommands(sender.transferredUserInfo).compactMap { command -> ListenUpdate.Phase? in
            guard case .listenEvent(let update) = command else { return nil }
            return update.phase
        }
        #expect(phases == [.start, .interrupted, .start])
    }

    @Test("listen all film stopped by the user does not start again on wake")
    func autoListenStoppedStaysOff() throws {
        let (client, _, listener, dir) = try makeAutoClient()
        defer { try? FileManager.default.removeItem(at: dir) }

        client.startAutoListen()
        client.stopAutoListen()
        client.resumeAutoListen()

        #expect(!client.autoListen.isOn)
        #expect(listener.cancelCount == 1)

        client.startAutoListen()
        listener.send(.failed("audio session: busy"))
        client.stopAutoListen()
        client.resumeAutoListen()

        #expect(client.autoListen == AutoListenState())
    }

    @Test("telemetry of a long listen goes out in batches")
    func telemetryBatches() throws {
        let (client, sender, dir) = try makeClient()
        defer { try? FileManager.default.removeItem(at: dir) }
        var clock = Date(timeIntervalSince1970: 6_000_000)
        client.telemetry = ListenTelemetry(markerURL: dir.appendingPathComponent("marker.json"), interval: .seconds(3600), now: { clock }, sample: Self.sample)

        client.telemetry?.begin(listenID: testListenID)
        for _ in 1..<ListenTelemetry.batchSize {
            clock += 5
            client.telemetry?.record()
        }

        let batches = Self.sentCommands(sender.transferredUserInfo).compactMap { command -> WatchListenTelemetry? in
            guard case .watchSamples(let telemetry) = command else { return nil }
            return telemetry
        }
        #expect(batches.map(\.samples.count) == [ListenTelemetry.batchSize])
        #expect(client.telemetry?.end()?.samples.count == 1)
    }

    private static func sample(date: Date, listenSeconds: Double) -> WatchSample {
        WatchSample(
            date: date, listenSeconds: listenSeconds,
            virtualMB: 400, footprintMB: 60, availableMB: 30,
            appState: "background", thermalState: "nominal", lowPower: false, battery: 0.8
        )
    }

    private static func sessionReply(for client: WatchSessionClient) throws -> [String: Any] {
        let snapshot = PlaybackSnapshot(
            sessionID: try #require(client.metadata?.sessionID),
            revision: 1,
            currentTime: 600,
            duration: 7200,
            currentIndex: 0,
            isPlaying: true,
            serverDate: Date()
        )
        return try snapshot.toPropertyList()
    }

    @Test("the listen action starts listen all film when it is off and does nothing without a prompt")
    func listenActionStartsAutoListen() throws {
        let (client, sender, _, dir) = try makeAutoClient()
        defer { try? FileManager.default.removeItem(at: dir) }

        client.performListenAction()
        #expect(client.autoListen.isOn)

        sender.sentMessages = []
        client.performListenAction()
        #expect(Self.sentCommands(sender.sentMessages).isEmpty)
    }

}
