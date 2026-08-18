import SwiftUI

/// Left-side session panel for herding agents: one row per live session
/// showing its state at a glance — red bell when a background tab rang
/// the bell (an agent finished or wants input), an activity dot while
/// output is flowing, the connection name, and the remote's live terminal
/// title (agents like Claude Code keep it updated with what they are
/// doing). Tap a row to jump to that tab. Toggled from the tab strip and
/// hidden entirely when not wanted.
struct AgentPanelView: View {
    @Bindable var manager: SessionManager

    /// Sessions worth monitoring: anything with a connection attempt.
    private var sessions: [TerminalSessionModel] {
        manager.tabs.filter { $0.state == .connected || $0.state == .connecting }
    }

    /// The 1s clock only needs to run while some session produced output
    /// recently — its sole job is decaying "Running" back to "Idle". Once
    /// everything is quiet the pills are final and the clock pauses; new
    /// output writes `lastOutputAt`, which re-evaluates this body via
    /// Observation and unpauses it.
    private var clockPaused: Bool {
        let cutoff = Date().addingTimeInterval(-5)
        return !sessions.contains { ($0.lastOutputAt ?? .distantPast) > cutoff }
    }

    var body: some View {
        // The 1s tick re-evaluates the running/quiet dots without any
        // state in the models.
        TimelineView(.animation(minimumInterval: 1, paused: clockPaused)) { context in
            List {
                Section("Sessions") {
                    if sessions.isEmpty {
                        Text("No active sessions")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(sessions) { session in
                        Button {
                            manager.activeTabID = session.id
                        } label: {
                            row(session, now: context.date)
                        }
                        .foregroundStyle(.primary)
                        .listRowBackground(
                            manager.activeTabID == session.id
                                ? Color.sanzuAccent.opacity(0.12) : nil)
                    }
                }
            }
            .listStyle(.sidebar)
        }
    }

    /// Session status derived from terminal signals. "Done" and "waiting
    /// for input" are indistinguishable on the wire (both ring the bell /
    /// notify), so they share the attention state — the message tells the
    /// difference when the agent sends one.
    private enum Status {
        case attention
        case connecting
        case running
        case idle
    }

    private func status(_ session: TerminalSessionModel, now: Date) -> Status {
        if session.needsAttention { return .attention }
        if session.state == .connecting { return .connecting }
        if let last = session.lastOutputAt,
           // lastOutputAt refreshes at most once per second while output
           // flows, so anything within ~2.5s counts as "still running".
           now.timeIntervalSince(last) < 2.5 {
            return .running
        }
        return .idle
    }

    private func row(_ session: TerminalSessionModel, now: Date) -> some View {
        let status = status(session, now: now)
        return HStack(spacing: 10) {
            statusIcon(status)
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 2) {
                Text(session.title)
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
                Text(subtitle(session))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            Spacer(minLength: 8)
            statusPill(status)
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private func statusIcon(_ status: Status) -> some View {
        switch status {
        case .attention:
            Image(systemName: "bell.fill")
                .font(.footnote)
                .foregroundStyle(.red)
        case .connecting:
            ProgressView()
                .controlSize(.mini)
        case .running:
            Image(systemName: "circle.fill")
                .font(.system(size: 8))
                .foregroundStyle(.green)
                .symbolEffect(.pulse, options: .repeating)
        case .idle:
            Image(systemName: "circle.fill")
                .font(.system(size: 8))
                .foregroundStyle(.tertiary)
        }
    }

    private func statusPill(_ status: Status) -> some View {
        let (label, color): (LocalizedStringKey, Color) = switch status {
        case .attention: ("Attention", .red)
        case .connecting: ("Connecting…", .gray)
        case .running: ("Running", .green)
        case .idle: ("Idle", .gray)
        }
        return Text(label)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(color.opacity(0.14), in: Capsule())
    }

    /// Priority: the attention reason (an agent's notification message),
    /// then the remote-set title (an agent's live status line), then the
    /// session state.
    private func subtitle(_ session: TerminalSessionModel) -> String {
        if let message = session.attentionMessage { return message }
        if !session.remoteTitle.isEmpty { return session.remoteTitle }
        return session.state == .connecting
            ? String(localized: "Connecting…")
            : String(localized: "Idle")
    }
}
