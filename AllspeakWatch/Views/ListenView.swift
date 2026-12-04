import SwiftUI

struct ListenView: View {
    @Environment(WatchSessionClient.self) private var client
    @Environment(\.isLuminanceReduced) private var isLuminanceReduced

    private var auto: AutoListenState { client.autoListen }

    var body: some View {
        ZStack {
            Tokens.bg.ignoresSafeArea()
            content
                .padding(.horizontal, 8)
        }
    }

    // Always On redraws an app at most once a minute, so the wrist-down page
    // shows what holds for a minute: the time left and the sync state.
    @ViewBuilder
    private var content: some View {
        if isLuminanceReduced {
            TimelineView(.everyMinute) { context in
                ambientView(at: context.date)
            }
        } else if auto.isOn, let suggestion = auto.suggestion {
            promptView(suggestion)
        } else if auto.isOn {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                activeView(at: context.date)
            }
        } else {
            offView
        }
    }

    private func runningCorrection(at date: Date) -> PlaybackSnapshot.Correction? {
        guard let correction = client.lastSnapshot?.correction, correction.endsAt > date else { return nil }
        return correction
    }

    private func activeView(at date: Date) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            header
            filmTime(at: date)
            if let correction = runningCorrection(at: date) {
                correctingBody(correction, at: date)
            } else {
                inSyncBody(at: date)
            }
            Spacer(minLength: 0)
            HStack(spacing: 6) {
                Button(action: client.undoAutoSync) {
                    Label("Undo", systemImage: Tokens.Icon.undo)
                        .font(Tokens.Font.bodyEmphasized)
                        .foregroundStyle(Tokens.text)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.glass)
                .disabled(auto.lastFix == nil && runningCorrection(at: date) == nil)
                Button(action: client.stopAutoListen) {
                    Text("Stop")
                        .font(Tokens.Font.bodyEmphasized)
                        .foregroundStyle(Tokens.text)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.glass)
            }
        }
    }

    private func inSyncBody(at date: Date) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Label("In sync", systemImage: Tokens.Icon.inSync)
                .font(.system(size: 26, weight: .semibold))
                .foregroundStyle(Tokens.warm)
                .padding(.top, 2)
            Group {
                if let last = auto.lastMatch {
                    let delta = ListenPanelState.delta(match: last, interpolatedPosition: position(at: date), now: date)
                    Text("last match \(ListenPanelState.offsetText(delta)), \(ListenPanelState.elapsedText(date.timeIntervalSince(last.matchDate))) ago")
                } else {
                    Text("no match yet")
                }
                if let fix = auto.lastFix {
                    Text("last fix \(ListenPanelState.offsetText(fix.shift)) at \(WatchTransportFormat.elapsedLabel(fix.position))")
                }
            }
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(Tokens.text2)
            .monospacedDigit()
            .lineLimit(1)
            .minimumScaleFactor(0.8)
        }
    }

    private func correctingBody(_ correction: PlaybackSnapshot.Correction, at date: Date) -> some View {
        let left = max(correction.endsAt.timeIntervalSince(date), 0)
        return VStack(alignment: .leading, spacing: 4) {
            Text(ListenPanelState.offsetText(correction.shift))
                .font(.system(size: 40, weight: .semibold, design: .rounded))
                .foregroundStyle(Tokens.warm)
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.6)
            Text("catching up at \(String(format: "%.1f", correction.rate))x, \(Int(left.rounded(.up))) s left")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(Tokens.text2)
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            ProgressView(value: correction.duration > 0 ? 1 - left / correction.duration : 1)
                .progressViewStyle(.linear)
                .tint(Tokens.accent)
        }
    }

    private func promptView(_ suggestion: FingerprintMatch) -> some View {
        VStack(spacing: 6) {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                let delta = ListenPanelState.delta(match: suggestion, interpolatedPosition: client.settledTime, now: context.date)
                Text(ListenPanelState.offsetText(delta))
                    .font(.system(size: 40, weight: .semibold, design: .rounded))
                    .foregroundStyle(Tokens.warm)
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
            }
            Text("too big to fix on its own")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(Tokens.text2)
            Button(action: client.applyAutoSuggestion) {
                Text("Apply")
                    .font(Tokens.Font.bodyEmphasized)
                    .foregroundStyle(Tokens.onAccent)
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.glassProminent)
            .tint(Tokens.accent)
            Button(action: client.dismissAutoSuggestion) {
                Text("Dismiss")
                    .font(Tokens.Font.bodyEmphasized)
                    .foregroundStyle(Tokens.text)
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.glass)
        }
    }

    private var offView: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Auto-sync")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Tokens.text2)
            TimelineView(.periodic(from: .now, by: 1)) { context in
                filmTime(at: context.date)
            }
            Spacer(minLength: 0)
            Button(action: client.startAutoListen) {
                Label("Start", systemImage: Tokens.Icon.listen)
                    .font(Tokens.Font.bodyEmphasized)
                    .foregroundStyle(Tokens.text)
                    .frame(maxWidth: .infinity)
                    .frame(height: 64)
            }
            .buttonStyle(.glass)
            Text(auto.error.map { "stopped: \($0)" } ?? "listens to the hall and fixes drift by speed")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(Tokens.text2)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                .lineLimit(2)
                .minimumScaleFactor(0.8)
            Spacer(minLength: 0)
        }
    }

    private func ambientView(at date: Date) -> some View {
        let elapsed = position(at: date)
        let duration = client.lastSnapshot?.duration ?? client.metadata?.duration ?? 0
        return VStack(alignment: .leading, spacing: 6) {
            Text("Auto-sync")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(Tokens.text3)
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(WatchTransportFormat.ambientRemainingLabel(elapsed: elapsed, duration: duration))
                    .font(.system(size: 46, weight: .semibold, design: .rounded))
                    .foregroundStyle(Tokens.warm)
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                Text("left")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(Tokens.text2)
            }
            ProgressView(value: WatchTransportFormat.progressFraction(elapsed: elapsed, duration: duration))
                .progressViewStyle(.linear)
                .tint(Tokens.accent)
            Spacer(minLength: 0)
            Divider()
            ambientSyncZone(at: date)
        }
    }

    @ViewBuilder
    private func ambientSyncZone(at date: Date) -> some View {
        if !auto.isOn {
            Text("auto-sync off")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(Tokens.text2)
        } else if let correction = runningCorrection(at: date) {
            Label(ListenPanelState.offsetText(correction.shift), systemImage: Tokens.Icon.listen)
                .font(.system(size: 21, weight: .semibold, design: .rounded))
                .foregroundStyle(Tokens.warm)
                .monospacedDigit()
            Text("correcting by speed")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Tokens.text2)
        } else {
            Label("In sync", systemImage: Tokens.Icon.inSync)
                .font(.system(size: 21, weight: .semibold))
                .foregroundStyle(Tokens.warm)
            if let last = auto.lastMatch {
                Text("match \(Int(date.timeIntervalSince(last.matchDate) / 60)) min ago")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Tokens.text2)
            }
        }
    }

    private var header: some View {
        Text("Auto-sync")
            .font(.system(size: 15, weight: .semibold))
            .foregroundStyle(Tokens.accent)
    }

    private func filmTime(at date: Date) -> some View {
        let elapsed = position(at: date)
        let duration = client.lastSnapshot?.duration ?? client.metadata?.duration ?? 0
        return HStack {
            Text(WatchTransportFormat.elapsedLabel(elapsed))
            Spacer(minLength: 4)
            Text(WatchTransportFormat.remainingLabel(elapsed: elapsed, duration: duration))
        }
        .font(.system(size: 13, weight: .semibold))
        .foregroundStyle(Tokens.text2)
        .monospacedDigit()
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Film position")
    }

    private func position(at date: Date) -> Double {
        guard let anchor = WatchSessionClient.progressAnchor(snapshot: client.lastSnapshot, metadata: client.metadata) else {
            return client.metadata?.currentTime ?? 0
        }
        return WatchSessionClient.interpolatedTime(anchor: anchor, now: date, correction: client.lastSnapshot?.correction)
    }
}
