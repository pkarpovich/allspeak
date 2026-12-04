import Foundation
import Observation
@preconcurrency import WatchConnectivity
#if os(watchOS)
import WatchKit
#endif

@MainActor
@Observable
final class WatchSessionClient: NSObject {
    static let shared = WatchSessionClient(downloader: .live())

    var metadata: SessionMetadata? {
        didSet { onMetadataChange?(metadata) }
    }
    var cues: [Subtitle] = []
    var lastSnapshot: PlaybackSnapshot?
    var isConnected: Bool = false
    var interpolationTick: UInt64 = 0
    var fingerprintURL: URL?
    var listenPanel = ListenPanelState()
    var autoListen = AutoListenState()

    var tracks: [TrackInfo] { metadata?.tracks ?? [] }
    var activeTrackID: UUID? { metadata?.activeTrackID }
    var hasFingerprint: Bool { fingerprintURL != nil }

    @ObservationIgnored var onMetadataChange: (@MainActor (SessionMetadata?) -> Void)?
    @ObservationIgnored var makeListener: (@MainActor (URL) -> any CinemaListening)?
    @ObservationIgnored var phoneListenTimeout: Duration = ListenEvent.timeout + .seconds(15)
    @ObservationIgnored private var watchListener: (any CinemaListening)?
    @ObservationIgnored var makeListenID: () -> UUID = UUID.init
    @ObservationIgnored var now: () -> Date = Date.init
    @ObservationIgnored var telemetry: ListenTelemetry? {
        didSet {
            telemetry?.onBatch = { [weak self] batch in
                self?.report(.watchSamples(batch))
            }
        }
    }
    @ObservationIgnored var makeContinuousListener: (@MainActor (URL) -> any CinemaListening)?
    @ObservationIgnored private var autoListener: (any CinemaListening)?
    @ObservationIgnored private var autoListenID: UUID?
    @ObservationIgnored private var awaitsApplyAnswer = false
    @ObservationIgnored private var abortedListen: WatchListenTelemetry?
    @ObservationIgnored private var listenID: UUID?
    @ObservationIgnored private var unconfirmedPhoneCancels: Set<UUID> = []
    @ObservationIgnored private var sessionRequestPending = false
    @ObservationIgnored private var lastSessionProbe: Date?
    @ObservationIgnored private var phoneTimeoutTask: Task<Void, Never>?
    @ObservationIgnored private let sender: WatchMessageSender
    @ObservationIgnored private var session: WCSession?
    @ObservationIgnored private var interpolationTimer: Timer?
    @ObservationIgnored private let downloader: WatchCatalogDownloader?
    @ObservationIgnored private var loadedSubtitleSHA: String?
    #if os(watchOS)
    @ObservationIgnored private var pendingBackgroundTasks: [WKWatchConnectivityRefreshBackgroundTask] = []
    #endif

    init(sender: WatchMessageSender? = nil, downloader: WatchCatalogDownloader? = nil) {
        self.sender = sender ?? DefaultWatchMessageSender.shared
        self.downloader = downloader
        super.init()
        downloader?.onFile = { [weak self] kind, sha, url in
            self?.receiveDownloadedFile(kind, sha256: sha, url: url)
        }
        downloader?.onEvent = { [weak self] event in
            guard let self else { return }
            var event = event
            event.eventDate = self.now()
            self.report(.watchDownload(event))
        }
        downloader?.onNeed = { [weak self] kind, sha in
            self?.requestFileFromPhone(kind, sha256: sha)
        }
    }

    func activate() {
        takeAbortedListen()
        guard WCSession.isSupported() else { return }
        let session = WCSession.default
        session.delegate = self
        session.activate()
        self.session = session
    }

    // receivedApplicationContext is valid only once activation completes, and
    // WC does not re-deliver a context it delivered before a crash, so a
    // relaunched watch restores it here and then asks the phone for the live
    // session, which also covers a context that went stale meanwhile.
    func activationCompleted(state: WCSessionActivationState, reachable: Bool, storedContext: [String: Any]) {
        isConnected = reachable
        guard state == .activated else { return }
        reportAbortedListen()
        if !storedContext.isEmpty {
            handleReceivedApplicationContext(storedContext)
        }
        sessionRequestPending = true
        requestSessionIfPending()
        guard reachable else { return }
        retryDownloads()
        retryPhoneCancelIfNeeded()
    }

    func reachabilityChanged(_ reachable: Bool) {
        isConnected = reachable
        guard reachable else { return }
        retryDownloads()
        retryPhoneCancelIfNeeded()
        requestSessionIfPending()
    }

    // Right after a cold launch the phone is often not reachable yet, so the
    // first request fails; it is sent again once reachability turns true.
    private func requestSessionIfPending() {
        guard sessionRequestPending else { return }
        requestSession()
    }

    private func requestSession() {
        sendCommand(.requestSession, snapshotReplyHandler: { [weak self] snapshot in
            self?.sessionRequestPending = false
            if snapshot?.sessionID == PlaybackSnapshot.empty.sessionID {
                self?.sessionEnded()
            }
        }, errorHandler: { _ in })
    }

    // A phone app that dies sends no session-ended signal, so a listen all
    // film would record until the battery is empty. sendMessage starts the
    // phone app, which then answers that it has no session.
    static let sessionProbeInterval: TimeInterval = 300

    private func probeSessionIfDue() {
        let date = now()
        if let last = lastSessionProbe, date.timeIntervalSince(last) < Self.sessionProbeInterval { return }
        lastSessionProbe = date
        requestSession()
    }

    var interpolatedTime: TimeInterval {
        _ = interpolationTick
        if let anchor = Self.progressAnchor(snapshot: lastSnapshot, metadata: metadata) {
            return Self.interpolatedTime(anchor: anchor, now: Date(), correction: lastSnapshot?.correction)
        }
        guard let metadata else { return 0 }
        let upper = metadata.duration > 0 ? metadata.duration : metadata.currentTime
        return min(max(metadata.currentTime, 0), upper)
    }

    var interpolatedIndex: Int {
        Self.interpolatedIndex(time: interpolatedTime, in: cues)
    }

    // The extrapolation anchor for the film-progress readout. Two sources can
    // carry one: the live snapshot (sendMessage, only while reachable) and the
    // SessionMetadata application context (latest-wins, delivered on wake). Pick
    // whichever is newer so a wrist-raise after a long unreachable stretch
    // re-anchors from the freshest position. Metadata qualifies only once it
    // carries a serverDate; nil when neither source has an anchor.
    typealias ProgressAnchor = (currentTime: Double, serverDate: Date, isPlaying: Bool, duration: Double)

    static func progressAnchor(snapshot: PlaybackSnapshot?, metadata: SessionMetadata?) -> ProgressAnchor? {
        let snapshotAnchor: ProgressAnchor? = snapshot.map {
            ($0.currentTime, $0.serverDate, $0.isPlaying, $0.duration)
        }
        let metadataAnchor: ProgressAnchor? = metadata.flatMap { meta in
            meta.serverDate.map { (meta.currentTime, $0, meta.isPlaying, meta.duration) }
        }
        switch (snapshotAnchor, metadataAnchor) {
        case let (.some(snap), .some(meta)):
            return meta.serverDate > snap.serverDate ? meta : snap
        case let (.some(snap), .none):
            return snap
        case let (.none, .some(meta)):
            return meta
        case (.none, .none):
            return nil
        }
    }

    // A running correction plays the dub faster or slower than the clock, so the
    // position also gains what the correction applied since the anchor.
    static func interpolatedTime(anchor: ProgressAnchor, now: Date, correction: PlaybackSnapshot.Correction? = nil) -> TimeInterval {
        let gained = correction.map { $0.applied(at: now) - $0.applied(at: anchor.serverDate) } ?? 0
        let raw: TimeInterval = anchor.isPlaying
            ? anchor.currentTime + now.timeIntervalSince(anchor.serverDate) + gained
            : anchor.currentTime
        let upper = anchor.duration > 0 ? anchor.duration : raw
        return min(max(raw, 0), upper)
    }

    static func interpolatedIndex(time: TimeInterval, in cues: [Subtitle]) -> Int {
        guard !cues.isEmpty else { return 0 }
        if time < cues[0].start { return 0 }
        var lo = 0
        var hi = cues.count - 1
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if cues[mid].start <= time {
                lo = mid
            } else {
                hi = mid - 1
            }
        }
        return lo
    }

    func startInterpolationTimer() {
        guard interpolationTimer == nil else { return }
        let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.interpolationTick &+= 1
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        interpolationTimer = timer
    }

    func stopInterpolationTimer() {
        interpolationTimer?.invalidate()
        interpolationTimer = nil
    }

    func send(_ command: WatchCommand) {
        sendCommand(command, errorHandler: { _ in })
    }

    func report(_ command: WatchCommand) {
        guard let payload = try? command.toPropertyList() else { return }
        sender.transferUserInfo(payload)
    }

    func markDesync() {
        report(.syncMark(SyncMark(eventDate: now(), position: interpolatedTime)))
    }

    // Read before any listen can start (the Action button starts one right
    // after launch) so a new listen's marker is never mistaken for a dead one.
    func takeAbortedListen() {
        abortedListen = telemetry?.takeAborted()
    }

    func reportAbortedListen() {
        guard let aborted = abortedListen else { return }
        abortedListen = nil
        report(.watchAborted(aborted))
    }

    private func sendCommand(
        _ command: WatchCommand,
        snapshotReplyHandler: (@MainActor @Sendable (PlaybackSnapshot?) -> Void)? = nil,
        errorHandler: @escaping @Sendable (Error) -> Void
    ) {
        guard let payload = try? command.toPropertyList() else { return }
        let replyHandler: @Sendable ([String: Any]) -> Void = { [weak self] reply in
            let bridge = SendableDictionary(value: reply)
            Task { @MainActor in
                guard let self else { return }
                self.handleReceivedSnapshot(bridge.value)
                guard let snapshotReplyHandler else { return }
                snapshotReplyHandler(try? PlaybackSnapshot(propertyList: bridge.value))
            }
        }
        sender.send(message: payload, replyHandler: replyHandler, errorHandler: errorHandler)
    }

    func handleReceivedSnapshot(_ payload: [String: Any]) {
        guard let snapshot = try? PlaybackSnapshot(propertyList: payload) else { return }
        if snapshot.sessionID == PlaybackSnapshot.empty.sessionID { return }
        if let current = metadata {
            if current.sessionID != snapshot.sessionID { return }
            if snapshot.revision != current.revision { return }
        }
        if let last = lastSnapshot,
           snapshot.sessionID == last.sessionID,
           snapshot.serverDate < last.serverDate {
            return
        }
        self.lastSnapshot = snapshot
        applySnapshotToMetadata(snapshot)
    }

    func handleReceivedApplicationContext(_ context: [String: Any]) {
        if SessionEndedSignal.isSessionEnded(context) {
            sessionEnded()
            return
        }
        guard let meta = try? SessionMetadata(propertyList: context) else { return }
        let previous = self.metadata
        self.metadata = meta
        let sessionChanged = previous?.sessionID != meta.sessionID
        let revisionChanged = previous?.sessionID == meta.sessionID && previous?.revision != meta.revision
        let fingerprintChanged = previous?.fingerprintSHA != meta.fingerprintSHA
        if previous != nil, sessionChanged || fingerprintChanged {
            cancelListening()
            stopAutoListen()
        }
        if sessionChanged || revisionChanged {
            self.lastSnapshot = nil
        }
        refreshSessionFiles()
    }

    private func sessionEnded() {
        cancelListening()
        stopAutoListen()
        self.metadata = nil
        self.lastSnapshot = nil
        downloader?.cancel()
        clearSessionFiles()
    }

    func retryDownloads() {
        downloader?.retryNow()
    }

    // MARK: - Session files from the catalog

    private func refreshSessionFiles() {
        guard let metadata, let catalogID = metadata.catalogID else {
            downloader?.cancel()
            clearSessionFiles()
            return
        }
        let subtitleSHA = metadata.subtitleSHA?.lowercased()
        let fingerprintSHA = metadata.fingerprintSHA?.lowercased()
        if loadedSubtitleSHA != subtitleSHA {
            cues = []
            loadedSubtitleSHA = nil
        }
        if fingerprintURL.map({ $0.deletingPathExtension().lastPathComponent }) != fingerprintSHA {
            fingerprintURL = nil
        }
        var files: [WatchDownloadEvent.Kind: String] = [:]
        files[.subtitle] = subtitleSHA
        files[.fingerprint] = fingerprintSHA
        downloader?.request(catalogID: catalogID, files: files)
    }

    // Not queued with transferUserInfo: a late request would make the phone send a file the watch already has.
    private func requestFileFromPhone(_ kind: WatchDownloadEvent.Kind, sha256: String) {
        sendCommand(.requestFile(kind: kind, sha256: sha256), errorHandler: { _ in })
    }

    func handleReceivedFile(_ data: Data, transfer: WatchFileTransfer) {
        downloader?.store(data, transfer: transfer)
    }

    private func clearSessionFiles() {
        cues = []
        loadedSubtitleSHA = nil
        fingerprintURL = nil
    }

    private func receiveDownloadedFile(_ kind: WatchDownloadEvent.Kind, sha256: String, url: URL) {
        switch kind {
        case .subtitle:
            guard metadata?.subtitleSHA?.lowercased() == sha256, loadedSubtitleSHA != sha256 else { return }
            guard let text = try? SRTParser.read(at: url) else { return }
            cues = SRTParser.parse(text)
            loadedSubtitleSHA = sha256
        case .fingerprint:
            guard metadata?.fingerprintSHA?.lowercased() == sha256, fingerprintURL != url else { return }
            fingerprintURL = url
        }
    }

    // MARK: - Cinema listen

    func startListening() {
        guard !listenPanel.isListening else { return }
        let listenID = makeListenID()
        self.listenID = listenID
        let supersededCancels = unconfirmedPhoneCancels
        listenPanel.start(now: Date())
        sendCommand(.startListening(listenID: listenID), snapshotReplyHandler: { [weak self] _ in
            self?.unconfirmedPhoneCancels.subtract(supersededCancels)
        }, errorHandler: { [weak self] error in
            let message = error.localizedDescription
            Task { @MainActor in
                guard let self else { return }
                self.sendPhoneCancel(listenID: listenID)
                guard self.listenID == listenID else { return }
                self.receiveListenEvent(source: .phone, event: ListenEvent(phase: .failed(message), listenSeconds: 0))
            }
        })
        startPhoneTimeout()
        startWatchListener(listenID: listenID)
    }

    func performListenAction() {
        if autoListen.isOn {
            applyAutoSuggestion()
        } else {
            startAutoListen()
        }
    }

    func cancelListening() {
        if listenPanel.phone.isListening, let listenID {
            unconfirmedPhoneCancels.insert(listenID)
        }
        retryPhoneCancelIfNeeded()
        phoneTimeoutTask?.cancel()
        phoneTimeoutTask = nil
        watchListener?.cancel()
        watchListener = nil
        listenID = nil
        listenPanel.dismiss()
    }

    func applyShownMatch() {
        guard let shown = listenPanel.shownMatch,
              let sessionID = metadata?.sessionID,
              let sha256 = metadata?.fingerprintSHA,
              !listenPanel.applying,
              !listenPanel.applied else { return }
        if listenPanel.phone.isListening, let listenID {
            sendPhoneCancel(listenID: listenID)
            receiveListenEvent(source: .phone, event: ListenEvent(phase: .cancelled, listenSeconds: 0))
        }
        phoneTimeoutTask?.cancel()
        phoneTimeoutTask = nil
        let command = WatchCommand.applySync(
            sessionID: sessionID,
            trackTime: shown.match.trackTime,
            matchDate: shown.match.matchDate,
            source: shown.source,
            sha256: sha256,
            listenID: listenID
        )
        listenPanel.beginApply()
        let supersededCancels = unconfirmedPhoneCancels
        sendCommand(command, snapshotReplyHandler: { [weak self] snapshot in
            guard snapshot?.sessionID == sessionID else {
                self?.listenPanel.applyFailed(shown)
                return
            }
            self?.unconfirmedPhoneCancels.subtract(supersededCancels)
            self?.listenPanel.applySucceeded(shown)
        }, errorHandler: { [weak self] _ in
            Task { @MainActor in
                self?.listenPanel.applyFailed(shown)
            }
        })
        watchListener?.cancel()
        watchListener = nil
    }

    func handleReceivedMessage(_ payload: [String: Any]) {
        guard (payload[WirePayloadKey.kind] as? String) == WirePayloadKind.listenUpdate.rawValue else {
            handleReceivedSnapshot(payload)
            return
        }
        guard let update = try? ListenUpdate(propertyList: payload),
              update.source == .phone,
              update.listenID == listenID,
              let event = update.event,
              event.phase != .cancelled else { return }
        receiveListenEvent(source: .phone, event: event)
    }

    func retryPhoneCancelIfNeeded() {
        for listenID in unconfirmedPhoneCancels {
            sendPhoneCancel(listenID: listenID)
        }
    }

    private func sendPhoneCancel(listenID: UUID) {
        unconfirmedPhoneCancels.insert(listenID)
        sendCommand(.cancelListening(listenID: listenID), snapshotReplyHandler: { [weak self] _ in
            self?.unconfirmedPhoneCancels.remove(listenID)
        }, errorHandler: { _ in })
    }

    private func startPhoneTimeout() {
        phoneTimeoutTask?.cancel()
        let timeout = phoneListenTimeout
        phoneTimeoutTask = Task { [weak self] in
            try? await Task.sleep(for: timeout)
            guard !Task.isCancelled else { return }
            self?.receiveListenEvent(source: .phone, event: ListenEvent(phase: .timedOut, listenSeconds: 0))
        }
    }

    private func startWatchListener(listenID: UUID) {
        guard let url = fingerprintURL, let makeListener else {
            handleWatchListenEvent(ListenEvent(phase: .failed("no fingerprint"), listenSeconds: 0), listenID: listenID)
            return
        }
        let listener = makeListener(url)
        watchListener = listener
        telemetry?.begin(listenID: listenID)
        listener.start { [weak self] event in
            self?.handleWatchListenEvent(event, listenID: listenID)
        }
    }

    private func handleWatchListenEvent(_ event: ListenEvent, listenID: UUID) {
        receiveListenEvent(source: .watch, event: event)
        var update = ListenUpdate(listenID: listenID, source: .watch, event: event)
        update.eventDate = now()
        report(.listenEvent(update))
        guard event.phase != .started else { return }
        watchListener = nil
        guard let samples = telemetry?.end() else { return }
        report(.watchSamples(samples))
    }

    private func receiveListenEvent(source: ListenSource, event: ListenEvent) {
        listenPanel.receive(source: source, event: event, now: Date())
    }

    // MARK: - Listen all film

    func startAutoListen() {
        guard !autoListen.isOn, !listenPanel.isListening,
              let url = fingerprintURL, let makeContinuousListener else { return }
        let listenID = makeListenID()
        autoListenID = listenID
        autoListen = AutoListenState(isOn: true, startedAt: now())
        lastSessionProbe = now()
        let listener = makeContinuousListener(url)
        autoListener = listener
        telemetry?.begin(listenID: listenID)
        listener.start { [weak self] event in
            self?.handleAutoListenEvent(event, listenID: listenID)
        }
    }

    func stopAutoListen() {
        guard let autoListener else {
            autoListen = AutoListenState()
            return
        }
        autoListener.cancel()
    }

    // A listen all film that ended on its own (interruption, matcher error)
    // starts again on the next wake, since recording can only start while the
    // app is active; only Stop and a session change end it for good.
    func resumeAutoListen() {
        guard !autoListen.isOn, autoListen.resumesOnActivation else { return }
        startAutoListen()
    }

    func applyAutoSuggestion() {
        guard let match = autoListen.suggestion,
              let sessionID = metadata?.sessionID,
              let sha256 = metadata?.fingerprintSHA else { return }
        autoListen.suggestion = nil
        awaitsApplyAnswer = true
        sendCommand(.applySync(
            sessionID: sessionID,
            trackTime: match.trackTime,
            matchDate: match.matchDate,
            source: .watch,
            sha256: sha256,
            listenID: autoListenID
        ), snapshotReplyHandler: { [weak self] _ in
            self?.awaitsApplyAnswer = false
        }, errorHandler: { [weak self] _ in
            Task { @MainActor in
                self?.awaitsApplyAnswer = false
            }
        })
    }

    // Where the dub will be once a running correction has made up its shift: a
    // match is compared with that, so it does not ask again for the rest of the
    // shift the phone is already correcting.
    var settledTime: TimeInterval {
        interpolatedTime + (lastSnapshot?.correction?.remaining(at: now()) ?? 0)
    }

    private func correct(_ match: FingerprintMatch, delta: Double) {
        guard let sessionID = metadata?.sessionID, let sha256 = metadata?.fingerprintSHA else { return }
        reportSuggestion(.correct, match)
        let position = settledTime
        awaitsApplyAnswer = true
        sendCommand(.autoSync(
            sessionID: sessionID,
            trackTime: match.trackTime,
            matchDate: match.matchDate,
            sha256: sha256,
            listenID: autoListenID
        ), snapshotReplyHandler: { [weak self] snapshot in
            guard let self else { return }
            self.awaitsApplyAnswer = false
            guard snapshot?.correction != nil else { return }
            self.autoListen.lastFix = AutoListenState.Fix(shift: delta, position: position)
        }, errorHandler: { [weak self] _ in
            Task { @MainActor in
                self?.awaitsApplyAnswer = false
            }
        })
    }

    func undoAutoSync() {
        guard let sessionID = metadata?.sessionID else { return }
        if let listenID = autoListenID {
            let date = now()
            let listenSeconds = autoListen.startedAt.map { date.timeIntervalSince($0) } ?? 0
            report(.listenEvent(ListenUpdate(listenID: listenID, source: .watch, phase: .undo, listenSeconds: listenSeconds, eventDate: date)))
        }
        autoListen.correctionsPausedUntil = now().addingTimeInterval(AutoListenState.undoPause)
        autoListen.lastFix = nil
        awaitsApplyAnswer = true
        sendCommand(.undoSync(sessionID: sessionID), snapshotReplyHandler: { [weak self] _ in
            self?.awaitsApplyAnswer = false
        }, errorHandler: { [weak self] _ in
            Task { @MainActor in
                self?.awaitsApplyAnswer = false
            }
        })
    }

    func dismissAutoSuggestion() {
        if let match = autoListen.suggestion {
            reportSuggestion(.dismiss, match)
        }
        autoListen.suggestion = nil
    }

    private func reportSuggestion(_ phase: ListenUpdate.Phase, _ match: FingerprintMatch) {
        guard let listenID = autoListenID else { return }
        let date = now()
        report(.listenEvent(ListenUpdate(
            listenID: listenID,
            source: .watch,
            phase: phase,
            trackTime: match.trackTime,
            matchDate: match.matchDate,
            chunkStart: match.chunkStart,
            listenSeconds: autoListen.startedAt.map { date.timeIntervalSince($0) } ?? 0,
            watchDelta: ListenPanelState.delta(match: match, interpolatedPosition: settledTime, now: date),
            eventDate: date
        )))
    }

    private func handleAutoListenEvent(_ event: ListenEvent, listenID: UUID) {
        guard autoListenID == listenID else { return }
        probeSessionIfDue()
        var event = event
        if case .matched(let match) = event.phase {
            event = ListenEvent(phase: .matched(match.nearest(to: interpolatedTime, now: now())), listenSeconds: event.listenSeconds, compute: event.compute)
        }
        var update = ListenUpdate(listenID: listenID, source: .watch, event: event)
        update.eventDate = now()
        if case .matched(let match) = event.phase {
            let delta = ListenPanelState.delta(match: match, interpolatedPosition: settledTime, now: now())
            update.watchDelta = delta
            report(.listenEvent(update))
            // Until the phone answers an apply the watch still has the old position,
            // so this match would ask for the same shift again.
            guard !awaitsApplyAnswer else { return }
            let hadSuggestion = autoListen.suggestion != nil
            autoListen.receive(match, delta: delta)
            if let suggestion = autoListen.suggestion, autoListen.correctsOnItsOwn(delta: delta, now: now()) {
                autoListen.suggestion = nil
                correct(suggestion, delta: delta)
            } else if !hadSuggestion, let suggestion = autoListen.suggestion {
                reportSuggestion(.prompt, suggestion)
            }
            return
        }
        report(.listenEvent(update))
        switch event.phase {
        case .started, .noMatch, .matched:
            break
        case .timedOut, .cancelled, .interrupted, .failed:
            autoListener = nil
            autoListenID = nil
            autoListen = AutoListenState(
                error: AutoListenState.errorText(event.phase),
                resumesOnActivation: event.phase != .cancelled
            )
            guard let samples = telemetry?.end() else { return }
            report(.watchSamples(samples))
        }
    }

    #if os(watchOS)
    func register(backgroundTask: WKWatchConnectivityRefreshBackgroundTask) {
        pendingBackgroundTasks.append(backgroundTask)
        completePendingBackgroundTasksIfSettled()
    }
    #endif

    private func completePendingBackgroundTasks() {
        #if os(watchOS)
        for task in pendingBackgroundTasks {
            task.setTaskCompletedWithSnapshot(false)
        }
        pendingBackgroundTasks.removeAll()
        #endif
    }

    private func completePendingBackgroundTasksIfSettled() {
        #if os(watchOS)
        guard let session,
              session.activationState == .activated,
              !session.hasContentPending
        else { return }
        completePendingBackgroundTasks()
        #endif
    }

    private func applySnapshotToMetadata(_ snapshot: PlaybackSnapshot) {
        guard let current = metadata, current.sessionID == snapshot.sessionID else { return }
        // The snapshot (sendMessage) and the metadata context (updateApplicationContext)
        // ride separate transports, so a newer metadata anchor can land before an older
        // snapshot. Don't let that late snapshot erase a fresher anchor - progressAnchor
        // extrapolates from metadata.serverDate when it is the newer source.
        if let anchorDate = current.serverDate, snapshot.serverDate < anchorDate { return }
        self.metadata = SessionMetadata(
            sessionID: current.sessionID,
            revision: snapshot.revision,
            title: current.title,
            duration: current.duration,
            cueCount: current.cueCount,
            isPlaying: snapshot.isPlaying,
            currentTime: snapshot.currentTime,
            tracks: current.tracks,
            activeTrackID: snapshot.activeTrackID ?? current.activeTrackID,
            serverDate: snapshot.serverDate,
            fingerprintSHA: current.fingerprintSHA,
            catalogID: current.catalogID,
            subtitleSHA: current.subtitleSHA
        )
    }
}

extension WatchSessionClient: WCSessionDelegate {
    nonisolated func session(
        _ session: WCSession,
        activationDidCompleteWith state: WCSessionActivationState,
        error _: Error?
    ) {
        let reachable = session.isReachable
        let stored = SendableDictionary(value: state == .activated ? session.receivedApplicationContext : [:])
        Task { @MainActor in
            self.activationCompleted(state: state, reachable: reachable, storedContext: stored.value)
        }
    }

    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        let reachable = session.isReachable
        Task { @MainActor in
            self.reachabilityChanged(reachable)
        }
    }

    nonisolated func session(_: WCSession, didReceiveMessage message: [String: Any]) {
        let bridge = SendableDictionary(value: message)
        Task { @MainActor in
            self.handleReceivedMessage(bridge.value)
        }
    }

    // The system deletes the file when this method returns.
    nonisolated func session(_: WCSession, didReceive file: WCSessionFile) {
        guard let transfer = WatchFileTransfer(metadata: file.metadata),
              let data = try? Data(contentsOf: file.fileURL) else { return }
        Task { @MainActor in
            self.handleReceivedFile(data, transfer: transfer)
            self.completePendingBackgroundTasksIfSettled()
        }
    }

    nonisolated func session(_: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
        let bridge = SendableDictionary(value: applicationContext)
        Task { @MainActor in
            self.handleReceivedApplicationContext(bridge.value)
            self.completePendingBackgroundTasksIfSettled()
        }
    }

    #if os(iOS)
    nonisolated func sessionDidBecomeInactive(_: WCSession) {}

    nonisolated func sessionDidDeactivate(_: WCSession) {
        Task { @MainActor in
            WCSession.default.activate()
        }
    }
    #endif
}

private struct SendableDictionary: @unchecked Sendable {
    let value: [String: Any]
}
