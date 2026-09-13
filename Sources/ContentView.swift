import SwiftUI

/// Root: the tab strip over the active tab's page. A tab is on the
/// terminal page (TerminalScreen) from the moment a connection attempt
/// starts, and on the home page otherwise (Safari model). Session-level
/// alerts (host-key trust, connection failure) are attached here — they
/// belong to the session, not to a page, so they surface whichever page
/// the tab currently shows and survive the failure-drop back to home.
struct ContentView: View {
    @State private var manager = SessionManager()

    /// Agent panel visibility, toggled from the tab strip and remembered.
    @AppStorage("showsAgentPanel") private var showsAgentPanel = true
    /// Master switch from Settings (opt-out): off = no panel, no polling.
    @AppStorage("agentPanelEnabled") private var agentPanelEnabled = true

    var body: some View {
        VStack(spacing: 0) {
            // Hidden when the only tab is an idle home screen: the home
            // page already provides everything and the bare + is
            // redundant. It returns the moment a session (chip) exists.
            if manager.showsTabStrip {
                TabStripView(manager: manager)
            }
            HStack(spacing: 0) {
                // Session/agent panel: rides alongside the content, only
                // when there are sessions to monitor (same condition as
                // the strip that hosts its toggle).
                if agentPanelEnabled && showsAgentPanel && manager.showsTabStrip {
                    AgentPanelView(manager: manager)
                        .frame(width: 300)
                    Divider()
                }
                if let tab = manager.activeTab {
                    Group {
                        if tab.showsTerminal {
                            TerminalScreen(tab: tab)
                        } else if let session = tab.sessions.first {
                            HomeView(session: session)
                        }
                    }
                    // Re-create the content views when switching tabs so
                    // each tab gets fresh view state (grid views re-report
                    // their size for the newly shown session).
                    .id(tab.id)
                }
            }
        }
        .tint(.sanzuAccent)
        // Opt the whole window content out of SwiftUI's keyboard
        // avoidance: it translates the layout upward (tab strip and top
        // terminal rows slide off screen) instead of resizing. The grid
        // view tracks the keyboard frame itself and shrinks the terminal
        // to the uncovered area; nothing else here takes text input
        // (sheets present in their own context and keep avoidance).
        .ignoresSafeArea(.keyboard)
        // Alerts follow the pane that needs one (host-key prompts win
        // over failures) — with splits, that is not always the focused
        // pane.
        .modifier(SessionAlerts(session: manager.activeTab?.alertSession))
        // Dev-only (SANZU_DEV_AUTOSPLIT=1 or =<ratio>): split once as soon
        // as the auto-connected session allows it — simctl cannot tap the
        // strip's split button (same rationale as SANZU_DEV_AUTOFOCUS). A
        // ratio in (0, 1) then resizes the split as a divider drag would
        // (simctl cannot drag either).
        .task {
            guard let raw = ProcessInfo.processInfo.environment["SANZU_DEV_AUTOSPLIT"],
                  let value = Double(raw), value > 0
            else { return }
            while !manager.canSplitActiveTab {
                try? await Task.sleep(for: .milliseconds(200))
            }
            manager.splitActiveTab(axis: .horizontal)
            if value < 1, let tab = manager.activeTab,
               case .split(let id, _, _, _, _) = tab.root {
                tab.setSplitRatio(value, of: id)
            }
        }
        // Dev-only (SANZU_DEV_AUTOSCROLL=<rows>): scroll the focused
        // pane 10s after launch — simctl cannot inject pan gestures.
        // Positive rows = toward older output.
        .task {
            guard let rows = ProcessInfo.processInfo
                .environment["SANZU_DEV_AUTOSCROLL"].flatMap(Int.init)
            else { return }
            try? await Task.sleep(for: .seconds(10))
            manager.activeTab?.focusedSession?.scroll(rows: rows, pixelX: 0, pixelY: 0)
        }
        // Dev-only (SANZU_DEV_AUTOTYPE=<text>): type into the focused pane
        // 2s after it connects; a literal "\n" in the value becomes CR
        // (so "sh\n" starts a shell without bracketed paste). simctl
        // cannot type.
        .task {
            guard let text = ProcessInfo.processInfo.environment["SANZU_DEV_AUTOTYPE"]
            else { return }
            await devWaitForFocusedPane(manager, seconds: 2)
            manager.activeTab?.focusedSession?.send(
                text.replacingOccurrences(of: "\\n", with: "\r"))
        }
        // Dev-only (SANZU_DEV_AUTOPASTE=<path>): paste that file's contents
        // into the focused pane 4s after it connects, through the same
        // path as Cmd+V / the key bar's paste key (bracketed-paste
        // detection included). simctl cannot paste into the app either.
        .task {
            guard let path = ProcessInfo.processInfo.environment["SANZU_DEV_AUTOPASTE"],
                  let text = try? String(contentsOfFile: path, encoding: .utf8)
            else { return }
            await devWaitForFocusedPane(manager, seconds: 4)
            manager.activeTab?.focusedSession?.paste(text)
        }
    }
}

/// Host-key trust prompt and connection-failure alert for the active
/// tab's session. The host-key prompt fires mid-handshake (terminal
/// page); the failure alert shows after the tab dropped back to home —
/// attaching both at the root covers every combination.
private struct SessionAlerts: ViewModifier {
    var session: TerminalSessionModel?

    func body(content: Content) -> some View {
        content
            .alert(
                session?.hostKeyPrompt?.storedFingerprint == nil
                    ? "First Time Connecting to This Server"
                    : "⚠️ Server Key Has Changed",
                isPresented: Binding(
                    get: { session?.hostKeyPrompt != nil },
                    set: { if !$0 { session?.respondToHostKeyPrompt(accept: false) } }
                ),
                presenting: session?.hostKeyPrompt
            ) { prompt in
                Button(
                    prompt.storedFingerprint == nil
                        ? "Trust and Connect" : "Trust New Key and Connect",
                    role: prompt.storedFingerprint == nil ? nil : .destructive
                ) {
                    session?.respondToHostKeyPrompt(accept: true)
                }
                Button("Cancel", role: .cancel) {
                    session?.respondToHostKeyPrompt(accept: false)
                }
            } message: { prompt in
                let server = "\(prompt.host):\(prompt.port)"
                let key = "\(prompt.candidate.fingerprint) (\(prompt.candidate.keyType))"
                if let stored = prompt.storedFingerprint {
                    Text("The key for \(server) does not match the recorded one. The server may have been reconfigured, or this could be a man-in-the-middle attack.\n\nRecorded: \(stored)\nPresented: \(key)\n\nDo not connect unless you expected this change.")
                } else {
                    Text("Key fingerprint for \(server):\n\n\(key)\n\nVerify it matches the server's own key, e.g. by running: ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub")
                }
            }
            .alert(
                "Connection Failed",
                isPresented: Binding(
                    get: { session?.lastError != nil },
                    set: { if !$0 { session?.clearError() } }
                ),
                presenting: session?.lastError
            ) { _ in
                Button("OK", role: .cancel) { session?.clearError() }
            } message: { error in
                Text(error)
            }
    }
}

/// Dev hooks: wait until the focused pane is connected, then settle for
/// `seconds` more (a prompt takes a moment to appear).
@MainActor
private func devWaitForFocusedPane(_ manager: SessionManager, seconds: Int) async {
    while manager.activeTab?.focusedSession?.state != .connected {
        try? await Task.sleep(for: .milliseconds(200))
    }
    try? await Task.sleep(for: .seconds(seconds))
}
