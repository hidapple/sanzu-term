import SwiftUI

/// Left-side AI-agent panel: one row per agent process running on a
/// connected server (design decision 2026-08-18: agents, not sessions —
/// session rows would duplicate the tabs). Discovery is option A:
/// `ps` polled over an exec channel of each session's connection, so a
/// row appears for every launched agent with zero server setup, tmux
/// panes included. The connection name is a section header; a bell or
/// OSC 9 notification cannot be attributed to a single agent, so
/// attention (with its message) is shown at the session level. Tap
/// anything to jump to that session's tab. Toggled from the tab strip;
/// the whole feature can be switched off in Settings.
struct AgentPanelView: View {
    @Bindable var manager: SessionManager

    private var sessions: [TerminalSessionModel] {
        manager.tabs.filter { $0.state == .connected }
    }

    var body: some View {
        List {
            ForEach(sessions) { session in
                Section {
                    if session.needsAttention {
                        attentionRow(session)
                    }
                    ForEach(session.agents) { agent in
                        agentRow(agent, session: session)
                    }
                } header: {
                    Text(session.title)
                }
            }
        }
        .listStyle(.sidebar)
        .overlay {
            if sessions.allSatisfy({ $0.agents.isEmpty && !$0.needsAttention }) {
                ContentUnavailableView(
                    "No agents running",
                    systemImage: "sparkles",
                    description: Text("Agents launched on a connected server appear here."))
            }
        }
        // Poll while the panel is on screen; cancelled automatically when
        // it disappears (or the feature is switched off).
        .task {
            while !Task.isCancelled {
                for session in manager.tabs where session.state == .connected {
                    await session.pollAgents()
                }
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }

    /// Session-level attention: an agent rang the bell or sent a
    /// notification while this tab was in the background.
    private func attentionRow(_ session: TerminalSessionModel) -> some View {
        Button {
            manager.activeTabID = session.id
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "bell.fill")
                    .font(.footnote)
                    .foregroundStyle(.red)
                    .frame(width: 18)
                Text(session.attentionMessage ?? String(localized: "Attention"))
                    .font(.callout)
                    .lineLimit(2)
            }
            .padding(.vertical, 2)
        }
        .foregroundStyle(.primary)
    }

    private func agentRow(_ agent: RemoteAgent, session: TerminalSessionModel) -> some View {
        Button {
            // App-side: show the tab. Server-side: ask the agent's
            // multiplexer (tmux/herdr) to switch to its pane.
            manager.activeTabID = session.id
            session.focusAgent(agent)
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "sparkles")
                    .font(.footnote)
                    .foregroundStyle(Color.sanzuAccent)
                    .frame(width: 18)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(agent.command)
                            .font(.callout.weight(.medium))
                        if let status = agent.status {
                            statusBadge(status)
                        }
                    }
                    if !agent.detail.isEmpty {
                        Text(agent.detail)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 8)
                if let elapsed = agent.elapsed {
                    Text(elapsed)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(.vertical, 2)
        }
        .foregroundStyle(.primary)
    }

    /// herdr-reported agent state. Known values get a color and a
    /// localized label; anything new shows as-is so information is never
    /// dropped.
    private func statusBadge(_ status: String) -> some View {
        let (label, color): (String, Color) = switch status {
        case "working": (String(localized: "Running"), .green)
        case "idle": (String(localized: "Idle"), .gray)
        default: (status, .orange)
        }
        return Text(label)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color.opacity(0.14), in: Capsule())
    }
}
