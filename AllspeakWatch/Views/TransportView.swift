import SwiftUI

// Cinema transport, stacked layout: two coarse ±3s controls on top, a
// full-width Play/Pause at center, two fine ±1s controls beneath. Tuned for
// a dark hall — large round tap targets, the gold pill glowing as the obvious
// primary action, no subtitle text to read. Digital Crown drives the REAL
// system volume on the phone (via the hidden MPVolumeView there) — the same
// knob the side buttons and AirPods stem move. Snapshots carry the phone's
// outputVolume back, so the Crown position tracks outside changes; see
// VolumeThrottler for the 100ms trailing-edge debounce that keeps WC traffic
// clean during a rapid spin.
struct TransportView: View {
    @Environment(WatchSessionClient.self) private var client
    @Environment(\.isLuminanceReduced) private var isLuminanceReduced
    @State private var skipper = TransportSkipper(
        coalescer: SkipCoalescer { delta in
            WatchSessionClient.shared.send(.skip(seconds: delta))
        },
        haptics: WatchDeviceHaptics()
    )
    @State private var volumeThrottler = VolumeThrottler { value in
        WatchSessionClient.shared.send(.setVolume(value))
    }
    // Digital Crown -> system volume. Read this before touching the crown binding
    // below, because the "obvious" fix is wrong and we re-learned that over several
    // PRs.
    //
    // `volume` is the SINGLE source of truth for loudness: 0 = silent, 1 = full.
    // It is what we send to the phone (WCSession -> AudioController.setVolume ->
    // SystemVolume.set, applied 1:1 with NO inversion on the phone side) and what
    // the rest of the UI reads. So louder always means a larger `volume`.
    //
    // The subtlety is the native Digital Crown indicator (the green bar watchOS
    // draws on rotation). It is a SCROLLBAR, not a level meter: its fill grows as
    // the BOUND value approaches `from` (0) and shrinks as it approaches `through`
    // (1). Measured on a real Apple Watch (2026-06-14) with a temporary on-screen
    // readout: binding the crown straight to `volume` produced a FULL bar at
    // `vol 0.00` (silent) and an EMPTY bar at `vol 1.00` (loud) - i.e. the bar
    // read backwards ("smaller bar = louder"), which is what Pavel reported.
    //
    // Fix: bind the crown to the INVERSE, `1 - volume` (see the Binding below).
    // Now the scrollbar's "1 - boundValue" fill == volume, so the bar fills with
    // loudness: a FULL bar = max volume, an empty bar = silent. That is Pavel's
    // hard requirement ("заполненная полоска = vol 1.0").
    //
    // Unavoidable trade-off: louder is now crown-DOWN (quieter is crown-up). On
    // this native indicator the fill direction and the crown-up direction are
    // locked together by the system, so "full bar = loud" and "crown-up = loud"
    // are mutually exclusive. Pavel chose full-bar = loud.
    //
    // DO NOT try to make crown-up = louder by flipping the volume mapping again -
    // that flips the BAR and the DIRECTION together and lands right back on the
    // backwards bar (this exact mistake cost PRs #24 and #25 before #26 fixed it).
    // The only way to get BOTH crown-up = louder AND full-bar = loud is to hide
    // the native indicator (digitalCrownAccessory visibility) and draw a custom
    // bar - ask Pavel before going there.
    @State private var marks = 0
    @State private var pendingMark: SyncMark?
    @State private var showsMarked = false
    @State private var volume: Double = 0.5
    @State private var isAdjustingVolume = false
    @State private var volumeActivityTask: Task<Void, Never>?

    var body: some View {
        ZStack {
            Tokens.bg.ignoresSafeArea()
            content
        }
        .focusable()
        .digitalCrownRotation(
            Binding(get: { 1 - volume }, set: { volume = 1 - $0 }),
            from: 0,
            through: 1,
            by: 0.02,
            sensitivity: .low,
            isContinuous: false,
            isHapticFeedbackEnabled: true
        )
        .onChange(of: volume) { _, newVolume in
            volumeThrottler.update(Float(newVolume))
            registerVolumeActivity()
        }
        // The phone reports its real outputVolume in every snapshot. While the
        // Crown is idle, follow it - side buttons, the AirPods stem, and Siri
        // all move the same volume, and the wheel must not snap loudness back
        // to a stale position on the next turn.
        .onChange(of: client.lastSnapshot?.volume) { _, reported in
            guard let reported, !isAdjustingVolume else { return }
            volume = Double(reported)
        }
    }

    @ViewBuilder
    private var content: some View {
        if client.metadata == nil {
            placeholder
        } else if isLuminanceReduced {
            ambientView
        } else {
            VStack(spacing: 8) {
                coarseRow
                playButton
                progressBar
                fineRow
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
        }
    }

    private var ambientView: some View {
        TimelineView(.everyMinute) { context in
            ambientBody(at: context.date)
        }
    }

    private func ambientBody(at date: Date) -> some View {
        let elapsed = progressElapsed(at: date)
        let duration = progressDuration
        return VStack(spacing: 6) {
            Text(client.metadata?.title ?? "")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(Tokens.text3)
                .lineLimit(1)
            Text(WatchTransportFormat.ambientRemainingLabel(elapsed: elapsed, duration: duration))
                .font(.system(size: 46, weight: .semibold, design: .rounded))
                .foregroundStyle(Tokens.warm)
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.6)
            Text("left")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(Tokens.text2)
            ProgressView(value: WatchTransportFormat.progressFraction(elapsed: elapsed, duration: duration))
                .progressViewStyle(.linear)
                .tint(Tokens.accent)
                .padding(.top, 6)
            if !isPlaying {
                Label("Paused", systemImage: Tokens.Icon.pause)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Tokens.text2)
                    .padding(.top, 4)
            }
        }
        .padding(.horizontal, 12)
        .accessibilityElement(children: .combine)
    }

    private var placeholder: some View {
        Text("No active session")
            .font(Tokens.Font.placeholder)
            .foregroundStyle(Tokens.text2)
            .multilineTextAlignment(.center)
            .padding(.horizontal, 12)
    }

    // Top row: the ±3s coarse skip pair around the listen-all-film toggle.
    private var coarseRow: some View {
        ViewThatFits(in: .horizontal) {
            coarseRowContent(buttonSize: 52, spacing: 9)
            coarseRowContent(buttonSize: 48, spacing: 7)
            coarseRowContent(buttonSize: 44, spacing: 5)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func coarseRowContent(buttonSize: CGFloat, spacing: CGFloat) -> some View {
        HStack(spacing: spacing) {
            skipButton(icon: Tokens.Icon.skipBack, seconds: "3", size: buttonSize, action: handleSkipBackCoarse)
                .accessibilityLabel("Skip back 3 seconds")
            autoListenButton(size: buttonSize)
            skipButton(icon: Tokens.Icon.skipForward, seconds: "3", size: buttonSize, action: handleSkipForwardCoarse)
                .accessibilityLabel("Skip forward 3 seconds")
        }
    }

    // Bottom row: the ±1s fine skip pair around the out-of-sync mark.
    private var fineRow: some View {
        ViewThatFits(in: .horizontal) {
            fineRowContent(buttonSize: 60, spacing: 14)
            fineRowContent(buttonSize: 52, spacing: 10)
            fineRowContent(buttonSize: 44, spacing: 7)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func fineRowContent(buttonSize: CGFloat, spacing: CGFloat) -> some View {
        HStack(spacing: spacing) {
            skipButton(icon: Tokens.Icon.skipBack, seconds: "1", size: buttonSize, action: handleSkipBackFine)
                .accessibilityLabel("Skip back 1 second")
            markButton(size: buttonSize)
            skipButton(icon: Tokens.Icon.skipForward, seconds: "1", size: buttonSize, action: handleSkipForwardFine)
                .accessibilityLabel("Skip forward 1 second")
        }
    }

    private func registerVolumeActivity() {
        withAnimation(.easeOut(duration: 0.15)) {
            isAdjustingVolume = true
        }
        volumeActivityTask?.cancel()
        volumeActivityTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.2))
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.4)) {
                isAdjustingVolume = false
            }
        }
    }

    private var playButton: some View {
        Button(action: handlePlayPause) {
            Image(systemName: isPlaying ? Tokens.Icon.pause : Tokens.Icon.play)
                .font(.system(size: 22, weight: .semibold))
                .foregroundStyle(Tokens.accent)
                .frame(maxWidth: .infinity)
                .frame(height: 54)
                .background {
                    Capsule().fill(Tokens.accent.opacity(0.14))
                }
                .overlay {
                    Capsule().strokeBorder(Tokens.accent.opacity(0.7), lineWidth: 1.5)
                }
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .shadow(color: Tokens.accent.opacity(0.45), radius: 10)
        .accessibilityLabel(isPlaying ? "Pause" : "Play")
    }

    // Non-interactive film position. Self-advances while playing via a native
    // TimelineView redraw (no manual Timer, no resync) - it just re-reads the
    // serverDate-anchored snapshot time on each redraw. Gold linear fill with
    // elapsed (left) and remaining (right) labels.
    //
    // The redraw schedule is luminance-aware. A remote, sessionless app gets no
    // 1 Hz service in Always-On (wrist down) - watchOS only honors an
    // Always-On-eligible schedule there, at most once per minute. So we run
    // `.everyMinute` while the luminance is reduced and `.periodic(by: 1)` while
    // active. Either way `progressElapsed(at:)` recomputes the true position
    // from the wall-clock anchor, so each redraw is correct; only the cadence
    // changes. Two branches because the schedule types differ and cannot be a
    // single ternary.
    private var progressBar: some View {
        Group {
            if isLuminanceReduced {
                TimelineView(.everyMinute) { context in
                    progressBody(at: context.date)
                }
            } else {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    progressBody(at: context.date)
                }
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Film position")
    }

    private func progressBody(at date: Date) -> some View {
        let elapsed = progressElapsed(at: date)
        let duration = progressDuration
        return VStack(spacing: 3) {
            ProgressView(value: WatchTransportFormat.progressFraction(elapsed: elapsed, duration: duration))
                .progressViewStyle(.linear)
                .tint(Tokens.accent)
            HStack {
                Text(WatchTransportFormat.elapsedLabel(elapsed))
                Spacer(minLength: 4)
                Text(WatchTransportFormat.remainingLabel(elapsed: elapsed, duration: duration))
            }
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(Tokens.text)
            .monospacedDigit()
        }
    }

    private func progressElapsed(at date: Date) -> Double {
        if let anchor = WatchSessionClient.progressAnchor(
            snapshot: client.lastSnapshot,
            metadata: client.metadata
        ) {
            return WatchSessionClient.interpolatedTime(anchor: anchor, now: date, correction: client.runningCorrection)
        }
        return client.metadata?.currentTime ?? 0
    }

    private var progressDuration: Double {
        client.lastSnapshot?.duration ?? client.metadata?.duration ?? 0
    }

    private func skipButton(
        icon: String,
        seconds: String,
        size: CGFloat,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            ZStack {
                Image(systemName: icon)
                    .font(.system(size: 26, weight: .medium))
                Text(seconds)
                    .font(.system(size: 11, weight: .bold))
                    .offset(y: 2)
            }
            .foregroundStyle(Tokens.text)
        }
        .buttonStyle(.glass)
        .buttonBorderShape(.circle)
        .frame(width: size, height: size)
    }

    private func autoListenButton(size: CGFloat) -> some View {
        let isOn = client.autoListen.isOn
        return Button(action: handleAutoListen) {
            Image(systemName: Tokens.Icon.listen)
                .font(.system(size: 22, weight: .semibold))
                .foregroundStyle(isOn ? Tokens.accent : Tokens.text)
        }
        .buttonStyle(.glass)
        .buttonBorderShape(.circle)
        .frame(width: size, height: size)
        .disabled(!client.hasFingerprint)
        .accessibilityLabel(isOn ? "Stop listening to the film" : "Listen all film")
    }

    private func markButton(size: CGFloat) -> some View {
        Button(action: handleMark) {
            Image(systemName: showsMarked ? Tokens.Icon.inSync : Tokens.Icon.flag)
                .font(.system(size: 20, weight: .semibold))
                .foregroundStyle(Tokens.text)
        }
        .buttonStyle(.glass)
        .buttonBorderShape(.circle)
        .frame(width: size, height: size)
        .sensoryFeedback(.success, trigger: marks)
        .accessibilityLabel("Mark")
        .confirmationDialog(
            markTitle,
            isPresented: Binding(get: { pendingMark != nil }, set: { if !$0 { pendingMark = nil } }),
            titleVisibility: .visible,
            presenting: pendingMark
        ) { mark in
            Button("Out of sync") { send(mark, kind: .desync) }
            Button("Bad audio") { send(mark, kind: .audio) }
            Button("Cancel", role: .cancel) {}
        }
    }

    private var markTitle: String {
        pendingMark.map { "Mark at \(WatchTransportFormat.elapsedLabel($0.position))" } ?? ""
    }

    private func handleAutoListen() {
        if client.autoListen.isOn {
            client.stopAutoListen()
        } else {
            client.startAutoListen()
        }
    }

    private func handleMark() {
        pendingMark = client.markPoint()
    }

    private func send(_ point: SyncMark, kind: MarkKind) {
        var mark = point
        mark.kind = kind
        client.send(mark)
        marks += 1
        showsMarked = true
        Task {
            try? await Task.sleep(for: .seconds(1))
            showsMarked = false
        }
    }

    private var isPlaying: Bool {
        client.metadata?.isPlaying ?? false
    }

    private func handlePlayPause() {
        client.send(.togglePlayPause)
    }

    private func handleSkipBackFine() {
        skipper.backFine()
    }

    private func handleSkipForwardFine() {
        skipper.forwardFine()
    }

    private func handleSkipBackCoarse() {
        skipper.backCoarse()
    }

    private func handleSkipForwardCoarse() {
        skipper.forwardCoarse()
    }
}
