import Foundation
import Observation

/// An AI agent discovered on a session's server. Two sources, richest wins:
/// - **herdr registry** (`herdr agent list`, JSON): per-agent status
///   (working/idle), working directory, and a focusable pane id.
/// - **`ps` scan**: any other agent process; if its ancestry leads into a
///   tmux pane, the pane becomes the focus target.
struct RemoteAgent: Identifiable, Equatable {
    /// How to bring this agent on screen server-side when tapped (the
    /// multiplexer switches to its pane; the app switches to the tab).
    enum Focus: Equatable {
        case tmux(pane: String)
        case herdr(pane: String)
    }

    var id: String
    /// Agent command, e.g. "claude".
    var command: String
    /// Secondary line: herdr working directory, or `ps` arguments.
    var detail: String
    /// `ps` etime ("01:23", "3-01:00:00"); nil for herdr rows.
    var elapsed: String?
    /// herdr agent_status ("working"/"idle"); nil for ps rows.
    var status: String?
    var focus: Focus?
}

/// Glue between one SSH connection and one terminal engine: remote output
/// feeds the engine and refreshes the snapshot; user input goes out over
/// SSH. Lives on the main actor — SSH callbacks hop here via Task.
@MainActor
@Observable
final class TerminalSessionModel: Identifiable {
    /// Stable identity for tab tracking.
    let id = UUID()

    /// Display name for the tab (the saved connection's name); empty
    /// while the tab is an unconnected "new tab".
    var title = ""

    /// One-shot: the tab strip's "New Connection…" menu item sets this on
    /// the target tab, and its home screen consumes it to present the
    /// connection editor. Observable so it works whether the home tab is
    /// newly created (onAppear) or an already-showing reused tab
    /// (onChange).
    var wantsNewConnectionSheet = false
    enum State: Equatable {
        case disconnected
        case connecting
        case connected
        case failed(String)
    }

    /// A host key awaiting the user's trust decision. Non-nil while the
    /// fingerprint confirmation alert should be on screen; the SSH
    /// handshake is parked until `respondToHostKeyPrompt` runs.
    struct HostKeyPrompt: Identifiable {
        let id = UUID()
        var host: String
        var port: Int
        var candidate: HostKeyCandidate
        /// Fingerprint previously stored for this host. Non-nil means the
        /// key CHANGED — possible man-in-the-middle, warn loudly.
        var storedFingerprint: String?
        var decide: @Sendable (Bool) -> Void
    }

    private(set) var state: State = .disconnected {
        didSet {
            guard state != oldValue else { return }
            onStateChanged?(state)
        }
    }
    private(set) var snapshot: TerminalSnapshot?
    var hostKeyPrompt: HostKeyPrompt?

    /// Fires on every state transition (main actor, synchronously from
    /// the setter). SessionManager uses the `.disconnected` transition to
    /// remove a closed pane from its tab.
    @ObservationIgnored var onStateChanged: ((State) -> Void)?

    /// Config of the current (or last) connection attempt, kept so a
    /// split can open a second session to the same destination. Holds the
    /// resolved auth secret — the same in-memory exposure as the live
    /// connection that was made from it.
    @ObservationIgnored private(set) var currentConfig: SSHConnectionConfig?

    // MARK: Agent-awareness signals (tab badges / agent panel)

    /// Terminal title set by the remote via OSC 0/2. Shells set it to
    /// user@host; agents like Claude Code keep it updated with what they
    /// are doing, so the agent panel shows it as a live status line.
    private(set) var remoteTitle = ""

    /// The bell rang (or a notification arrived) while this tab was in
    /// the background — some process (typically an agent finishing or
    /// asking for input) wants the user. Managed via
    /// `flagAttention`/`clearAttention` (SessionManager decides when).
    private(set) var needsAttention = false

    /// Human-readable reason for the attention (an OSC 9 notification
    /// body such as "Claude needs your permission…"); nil for a bare
    /// bell. Shown by the agent panel while the attention stands.
    private(set) var attentionMessage: String?

    func flagAttention(message: String?) {
        needsAttention = true
        if let message {
            attentionMessage = message
        }
    }

    func clearAttention() {
        needsAttention = false
        attentionMessage = nil
    }

    /// Called on the main actor when the remote rings the bell (already
    /// filtered to the current connection attempt). SessionManager
    /// decides whether that means "needs attention".
    @ObservationIgnored var onBellFired: (() -> Void)?

    /// Same as `onBellFired`, for OSC 9/777 desktop notifications — the
    /// message is the notification body.
    @ObservationIgnored var onNotified: ((String) -> Void)?

    /// AI agent processes discovered on the server (option A of the agent
    /// panel design: `ps` polled over an exec channel of this connection —
    /// zero server setup; one row per launched agent, wherever it runs,
    /// tmux panes included). Refreshed by `pollAgents()` while the panel
    /// is visible.
    private(set) var agents: [RemoteAgent] = []

    /// Command basenames recognized as AI agents. Matched against the
    /// first two tokens of `ps` args so interpreter launches
    /// ("node …/claude") are caught too. Settings candidate if users
    /// need custom entries.
    private static let agentCommands: Set<String> = [
        "claude", "codex", "aider", "goose", "amp", "gemini",
        "opencode", "cursor-agent",
    ]

    /// One discovery round-trip: process table, tmux pane pids, and
    /// herdr's agent registry, separated by marker lines. Failures
    /// (disconnect, timeout) leave the previous list unchanged — stale is
    /// better than flickering.
    /// Wrapped in `sh -c`: exec-channel commands run through the user's
    /// LOGIN shell (fish, csh, …), and POSIX-isms like `c=$(…)` are fish
    /// syntax errors that abort the whole line (found the hard way).
    private static let discoveryCommand = """
        sh -c 'ps -A -o pid=,ppid=,etime=,args=; \
        echo __SANZU_TMUX__; \
        tmux list-panes -a -F "#{pane_pid} #{pane_id}" 2>/dev/null; \
        echo __SANZU_HERDR__; \
        herdr agent list 2>/dev/null; true'
        """

    func pollAgents() async {
        guard state == .connected, let connection else { return }
        guard let output = try? await connection.exec(Self.discoveryCommand)
        else { return }
        let found = Self.parseAgents(from: output)
        if found != agents {
            agents = found
        }
    }

    /// Focus the agent: point its multiplexer at its pane server-side,
    /// and if this tab is showing a plain shell prompt, type the attach
    /// command for the user so the tap actually lands on the agent.
    func focusAgent(_ agent: RemoteAgent) {
        guard let focus = agent.focus, let connection else { return }
        let focusCommand: String
        let attachCommand: String
        switch focus {
        case .tmux(let pane):
            // Select pane and window, then point the first attached
            // client at that session (a detached session still gets its
            // current window updated for the next attach). sh -c for the
            // same login-shell reason as discoveryCommand.
            focusCommand = """
                sh -c 'tmux select-pane -t "\(pane)" 2>/dev/null; \
                tmux select-window -t "\(pane)" 2>/dev/null; \
                c=$(tmux list-clients -F "#{client_tty}" 2>/dev/null | head -n1); \
                [ -n "$c" ] && tmux switch-client -c "$c" -t "\(pane)"; true'
                """
            // A pane target resolves to its session.
            attachCommand = "tmux attach -t '\(pane)'"
        case .herdr(let pane):
            focusCommand = "sh -c 'herdr agent focus \"\(pane)\" >/dev/null 2>&1; true'"
            attachCommand = "herdr"
        }
        Task {
            _ = try? await connection.exec(focusCommand)
            // Primary screen = a plain prompt: not attached, so type the
            // attach command (Ctrl-U first clears a half-typed line).
            // Alternate screen = attached (focus above already switched
            // the view) or some full-screen app — typing there could land
            // in the agent's own prompt, so never inject.
            if self.engine?.isAlternateScreenActive == false {
                self.send("\u{15}\(attachCommand)\r")
            }
        }
    }

    static func parseAgents(from output: String) -> [RemoteAgent] {
        // Split the three marker-delimited sections.
        var psLines: [Substring] = []
        var tmuxLines: [Substring] = []
        var herdrLines: [Substring] = []
        var section = 0
        for line in output.split(separator: "\n") {
            // Markers must match the WHOLE line: the discovery command's
            // own process appears in the ps table with the marker text
            // embedded in its args, and a substring match would flip
            // sections early and drop every later ps row (found the hard
            // way — tmux pane processes sort late in BSD ps's tty order).
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed == "__SANZU_TMUX__" { section = 1; continue }
            if trimmed == "__SANZU_HERDR__" { section = 2; continue }
            switch section {
            case 0: psLines.append(line)
            case 1: tmuxLines.append(line)
            default: herdrLines.append(line)
            }
        }

        // Process table: parents and names for ancestry walks.
        struct Process {
            var ppid: Int
            var name: String
            var etime: String
            var args: [String]
        }
        var processes: [Int: Process] = [:]
        for line in psLines {
            let fields = line.split(separator: " ", omittingEmptySubsequences: true)
            guard fields.count >= 4, let pid = Int(fields[0]), let ppid = Int(fields[1])
            else { continue }
            let args = fields[3...].map(String.init)
            let name = args.first.map { $0.split(separator: "/").last.map(String.init) ?? $0 } ?? ""
            processes[pid] = Process(
                ppid: ppid, name: name, etime: String(fields[2]), args: args)
        }

        // tmux pane pids → pane ids.
        var paneByPid: [Int: String] = [:]
        for line in tmuxLines {
            let fields = line.split(separator: " ", omittingEmptySubsequences: true)
            guard fields.count >= 2, let pid = Int(fields[0]) else { continue }
            paneByPid[pid] = String(fields[1])
        }

        // herdr registry (JSON). Richest source: status + cwd + pane.
        struct HerdrList: Decodable {
            struct Result: Decodable { var agents: [Agent] }
            struct Agent: Decodable {
                var agent: String
                var agentStatus: String?
                var cwd: String?
                var paneID: String?
                enum CodingKeys: String, CodingKey {
                    case agent, cwd
                    case agentStatus = "agent_status"
                    case paneID = "pane_id"
                }
            }
            var result: Result
        }
        var herdrAgents: [HerdrList.Agent] = []
        if let jsonStart = herdrLines.first(where: { $0.hasPrefix("{") }),
           let data = String(jsonStart).data(using: .utf8),
           let list = try? JSONDecoder().decode(HerdrList.self, from: data) {
            herdrAgents = list.result.agents
        }

        var rows: [RemoteAgent] = herdrAgents.compactMap { agent in
            guard let pane = agent.paneID else { return nil }
            let cwd = agent.cwd.map { path in
                path.split(separator: "/").suffix(2).joined(separator: "/")
            } ?? ""
            return RemoteAgent(
                id: "herdr:\(pane)",
                command: agent.agent,
                detail: cwd,
                elapsed: nil,
                status: agent.agentStatus,
                focus: .herdr(pane: pane))
        }

        // ps scan: match the first two arg tokens' basenames so
        // interpreter launches ("node …/claude") are caught too. Walk the
        // ancestry to find a tmux pane, and to drop processes that live
        // under herdr when its registry already reported them.
        for (pid, process) in processes.sorted(by: { $0.key < $1.key }) {
            let names = process.args.prefix(2).map {
                $0.split(separator: "/").last.map(String.init) ?? $0
            }
            guard let command = names.first(where: { agentCommands.contains($0) })
            else { continue }

            var tmuxPane: String?
            var underHerdr = false
            var cursor = pid
            for _ in 0..<25 {
                if let pane = paneByPid[cursor] {
                    tmuxPane = pane
                    break
                }
                guard let parent = processes[cursor]?.ppid, parent > 0, parent != cursor
                else { break }
                if processes[parent]?.name == "herdr" {
                    underHerdr = true
                    break
                }
                cursor = parent
            }
            if underHerdr && !herdrAgents.isEmpty { continue }

            rows.append(RemoteAgent(
                id: "pid:\(pid)",
                command: command,
                detail: process.args.dropFirst().joined(separator: " "),
                elapsed: process.etime,
                status: nil,
                focus: tmuxPane.map { RemoteAgent.Focus.tmux(pane: $0) }))
        }
        return rows
    }

    @ObservationIgnored private var engine: TerminalEngine?
    /// This pane's shell channel; nil unless connected.
    @ObservationIgnored private var shell: SSHShell?
    /// The transport the shell runs on: what a split reuses to open its
    /// own shell, and what agent discovery runs `exec` over.
    var connection: SSHConnection? { shell?.connection }
    @ObservationIgnored private let knownHosts = KnownHostsStore()
    /// Dev-only (SANZU_DEV_SSH): trust unknown hosts without prompting so
    /// CLI-driven simulator runs can connect unattended. Never bypasses a
    /// key MISMATCH.
    @ObservationIgnored var autoTrustNewHostKeys = false

    /// Initial grid size; the view reports its real size after the first
    /// layout and the terminal + remote PTY resize to follow it.
    static let cols = 80
    static let rows = 24

    /// Called by the grid view whenever the size it can display changes
    /// (rotation, keyboard, Split View). Resizes the local terminal and
    /// notifies the remote so the shell reflows.
    func setGridSize(cols: Int, rows: Int, cellSizePx: (width: Int, height: Int)) {
        guard let engine, cols >= 2, rows >= 2 else { return }
        engine.resize(
            cols: UInt16(cols), rows: UInt16(rows),
            cellWidthPx: UInt32(cellSizePx.width), cellHeightPx: UInt32(cellSizePx.height))
        shell?.resize(cols: cols, rows: rows)
        snapshot = engine.snapshot()
    }

    /// The failure message when the session is in the failed state.
    var lastError: String? {
        if case .failed(let message) = state { return message }
        return nil
    }

    func clearError() {
        if case .failed = state { state = .disconnected }
    }

    /// Surface an app-level connection problem (e.g. a saved connection
    /// referencing a deleted key) through the same error UI.
    func reportError(_ message: String) {
        state = .failed(message)
    }

    func respondToHostKeyPrompt(accept: Bool) {
        guard let prompt = hostKeyPrompt else { return }
        hostKeyPrompt = nil
        if accept {
            knownHosts.store(prompt.candidate, host: prompt.host, port: prompt.port)
        }
        prompt.decide(accept)
    }

    /// TOFU check, on the main actor. Known+match passes silently;
    /// unknown or changed keys park the handshake behind a prompt.
    private func validate(
        _ candidate: HostKeyCandidate,
        config: SSHConnectionConfig,
        decision: @escaping @Sendable (Bool) -> Void
    ) {
        if let stored = knownHosts.lookup(host: config.host, port: config.port) {
            if candidate.matches(stored) {
                decision(true)
                return
            }
            hostKeyPrompt = HostKeyPrompt(
                host: config.host, port: config.port, candidate: candidate,
                storedFingerprint: KnownHostsStore.fingerprint(of: stored),
                decide: decision)
            return
        }
        if autoTrustNewHostKeys {
            knownHosts.store(candidate, host: config.host, port: config.port)
            decision(true)
            return
        }
        hostKeyPrompt = HostKeyPrompt(
            host: config.host, port: config.port, candidate: candidate,
            storedFingerprint: nil,
            decide: decision)
    }

    /// Generation counter for connection attempts. Bumped by every connect
    /// and cancel, and captured by each attempt's callbacks: a callback
    /// whose generation no longer matches belongs to a cancelled (or
    /// superseded) attempt and is dropped, so a late success, failure, or
    /// buffered output can never leak into a newer session.
    @ObservationIgnored private var connectGeneration = 0

    /// Start this pane's session. With `connection` given (a split from a
    /// live pane), the shell opens on that existing transport — no TCP
    /// dial, no re-authentication, no host-key prompt. Should the server
    /// refuse another session or the transport be gone, the pane falls
    /// back to dialing its own connection so the split still opens.
    func connect(config: SSHConnectionConfig, sharing connection: SSHConnection? = nil) {
        guard state != .connecting, state != .connected else { return }
        currentConfig = config
        expectingDisconnect = false
        connectGeneration += 1
        let generation = connectGeneration
        guard let engine = TerminalEngine(
            cols: UInt16(Self.cols), rows: UInt16(Self.rows))
        else {
            state = .failed("terminal engine init failed")
            return
        }
        // Query responses (DA1, DSR, …) must round-trip to the remote shell
        // or it stalls waiting; fires synchronously inside feed, so the
        // connection is always set by the time responses can occur.
        engine.onResponse = { [weak self] bytes in
            self?.shell?.send(bytes)
        }
        // Bell/title fire synchronously inside feed (main actor via
        // didReceive); generation-guarded like every attempt callback.
        engine.onBell = { [weak self] in
            guard let self, generation == self.connectGeneration else { return }
            self.onBellFired?()
        }
        engine.onTitleChanged = { [weak self] title in
            guard let self, generation == self.connectGeneration,
                  // @Observable setters notify observers even for equal
                  // values; shells may re-emit the same title on every
                  // prompt repaint, so only a real change may write.
                  title != self.remoteTitle
            else { return }
            self.remoteTitle = title
        }
        engine.onDesktopNotification = { [weak self] message in
            guard let self, generation == self.connectGeneration else { return }
            self.onNotified?(message)
        }
        self.engine = engine
        snapshot = engine.snapshot()
        remoteTitle = ""
        clearAttention()
        agents = []
        state = .connecting

        let validateHostKey: HostKeyValidator = { [weak self] candidate, decision in
            Task { @MainActor in
                guard let self, generation == self.connectGeneration else {
                    decision(false)
                    return
                }
                self.validate(candidate, config: config, decision: decision)
            }
        }
        let onOutput: @Sendable ([UInt8]) -> Void = { [weak self] bytes in
            Task { @MainActor in
                guard let self, generation == self.connectGeneration else { return }
                self.didReceive(bytes)
            }
        }
        let onClose: @Sendable (String?) -> Void = { [weak self] error in
            Task { @MainActor in
                guard let self, generation == self.connectGeneration else { return }
                self.didClose(error)
            }
        }
        let sharedConnection = connection

        Task {
            do {
                let shell: SSHShell
                if let sharedConnection {
                    do {
                        shell = try await sharedConnection.openShell(
                            cols: config.cols, rows: config.rows,
                            onOutput: onOutput, onClose: onClose)
                    } catch {
                        NSLog("%@", "SANZU split: shared shell failed (\(error)); dialing a new connection")
                        shell = try await SSHConnection.connect(
                            config: config, validateHostKey: validateHostKey,
                            onOutput: onOutput, onClose: onClose)
                    }
                } else {
                    shell = try await SSHConnection.connect(
                        config: config, validateHostKey: validateHostKey,
                        onOutput: onOutput, onClose: onClose)
                }
                guard generation == self.connectGeneration else {
                    // Cancelled while the handshake was in flight; the user
                    // has already moved on — hang up the late shell (its
                    // connection retires with it if nothing else is on it).
                    shell.close()
                    return
                }
                self.shell = shell
                self.state = .connected
            } catch {
                guard generation == self.connectGeneration else { return }
                self.state = .failed(String(describing: error))
                self.engine = nil
            }
        }

        // Watchdog (deadline for the whole attempt, TCP + handshake +
        // auth): a server that accepts TCP but never completes the SSH
        // exchange would otherwise leave the tab "Connecting…" forever.
        // Counted in 1-second ticks; a tick is NOT consumed while the
        // host-key prompt is on screen — the user reading a fingerprint
        // must never be raced by a timer. Exits silently the moment the
        // attempt resolves (any state change or a newer generation).
        Task { [weak self] in
            var remaining = Self.connectTimeoutSeconds
            while remaining > 0 {
                try? await Task.sleep(for: .seconds(1))
                guard let self, generation == self.connectGeneration,
                      self.state == .connecting
                else { return }
                if self.hostKeyPrompt == nil { remaining -= 1 }
            }
            self?.timeOutConnect(generation: generation)
        }
    }

    /// Seconds of active waiting (host-key prompt time excluded) before a
    /// connection attempt is abandoned. Settings candidate if it ever
    /// needs tuning.
    private static let connectTimeoutSeconds = 20

    private func timeOutConnect(generation: Int) {
        guard generation == connectGeneration, state == .connecting else { return }
        abortConnect()
        state = .failed(String(localized: "The connection attempt timed out."))
    }

    /// Abort an in-flight connection attempt (the Cancel button on the
    /// connecting page, or closing a connecting tab).
    func cancelConnect() {
        guard state == .connecting else { return }
        abortConnect()
        state = .disconnected
    }

    /// Invalidate the in-flight attempt: bumping the generation makes
    /// every callback of the attempt stale; a pending host-key prompt is
    /// answered "no" so a parked handshake unblocks and fails quietly.
    /// Callers set the state that tells the story (cancel → disconnected,
    /// timeout → failed).
    private func abortConnect() {
        connectGeneration += 1
        respondToHostKeyPrompt(accept: false)
        engine = nil
    }

    func send(_ text: String) {
        // Typing while reading history snaps back to the live output
        // (standard terminal behavior) — otherwise the response lands
        // out of sight. Guarded so the common case costs one struct
        // read, not a cache-invalidating scroll per keystroke.
        if let engine, !engine.isViewportAtBottom {
            engine.scrollViewportToBottom()
            snapshot = engine.snapshot()
        }
        shell?.send(text)
    }

    /// Deliver pasted text (the iPad clipboard) to the remote, the way
    /// desktop terminals do: with bracketed paste on (mode 2004) the
    /// text goes verbatim between ESC[200~ and ESC[201~ so the
    /// application knows it is a paste; otherwise the bytes are
    /// indistinguishable from typing, so newlines become CR (a PTY
    /// expects Enter as CR) and CRLF collapses to one CR.
    func paste(_ text: String) {
        guard state == .connected, let engine, !text.isEmpty else { return }
        if engine.isBracketedPasteMode {
            send("\u{1b}[200~" + text + "\u{1b}[201~")
        } else {
            send(text
                .replacingOccurrences(of: "\r\n", with: "\r")
                .replacingOccurrences(of: "\n", with: "\r"))
        }
    }

    /// Route a scroll gesture (positive rows = reveal older content).
    /// Mirrors what desktop terminals do with the wheel:
    /// 1. Remote mouse reporting on → wheel events (tmux `mouse on`,
    ///    htop, … scroll their own view/history).
    /// 2. Alternate screen without mouse reporting → arrow keys, so
    ///    pagers and editors (less, vim) page as expected. DECCKM
    ///    picks the sequence flavor.
    /// 3. Plain primary screen → scroll the local scrollback viewport.
    func scroll(rows: Int, pixelX: Float, pixelY: Float) {
        guard state == .connected, let engine, rows != 0 else { return }
        if let bytes = engine.encodeMouseWheel(rows: rows, pixelX: pixelX, pixelY: pixelY) {
            shell?.send(bytes)
            return
        }
        if engine.isAlternateScreenActive {
            let up = rows > 0
            let sequence = engine.isCursorKeysApplicationMode
                ? (up ? "\u{1b}OA" : "\u{1b}OB")
                : (up ? "\u{1b}[A" : "\u{1b}[B")
            shell?.send(String(
                repeating: sequence, count: min(abs(rows), 30)))
            return
        }
        engine.scrollViewport(byRows: -rows)
        snapshot = engine.snapshot()
    }

    /// Jump the local scrollback viewport to an absolute history row —
    /// the scroll driver's position, in the snapshot's `scrollOffset`
    /// row space.
    func scrollTo(historyRow row: Int) {
        guard state == .connected, let engine else { return }
        engine.scrollViewport(toRow: row)
        snapshot = engine.snapshot()
    }

    /// Forward a tap to the remote as a mouse click (press+release) when
    /// the app there has enabled mouse reporting (htop, herdr tabs, tmux
    /// with `mouse on`, …). Position is in device pixels, matching the
    /// cell size reported by `setGridSize`. Returns whether the remote
    /// consumed it; false means "plain terminal, keep local tap behavior".
    func sendMouseTap(pixelX: Float, pixelY: Float) -> Bool {
        guard state == .connected, let engine, let shell,
              let bytes = engine.encodeMouseClick(pixelX: pixelX, pixelY: pixelY)
        else { return false }
        shell.send(bytes)
        return true
    }

    /// Set while the user has asked to disconnect: tearing down the
    /// channels makes NIOSSH emit shutdown errors (e.g. tcpShutdown)
    /// through the same close path as real failures, and those must not
    /// surface as "connection failed" for a deliberate close.
    @ObservationIgnored private var expectingDisconnect = false

    func disconnect() {
        // Closing a tab that is still connecting is a cancel, not a
        // disconnect — there is no connection to close yet.
        if state == .connecting {
            cancelConnect()
            return
        }
        expectingDisconnect = true
        shell?.close()
        shell = nil
        // State settles via didClose.
    }

    /// Set while a snapshot publish is queued behind pending output
    /// chunks; the flush task clears it.
    @ObservationIgnored private var snapshotFlushScheduled = false

    private func didReceive(_ bytes: [UInt8]) {
        guard let engine else { return }
        // Parse immediately — engine callbacks (query responses, bell,
        // title) must stay timely.
        engine.feed(bytes)
        // But publish the snapshot at most once per main-actor tick. A
        // backlog flood (returning to the foreground, a large command's
        // output) arrives as MANY chunks, each hopping here as its own
        // task; snapshotting per chunk meant a full SwiftUI/draw cycle
        // per chunk and a visible top-to-bottom repaint crawl. The flush
        // task enqueues behind every chunk task already queued, so one
        // snapshot covers them all; a lone keystroke echo still flushes
        // on the very next tick (no added latency).
        guard !snapshotFlushScheduled else { return }
        snapshotFlushScheduled = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.snapshotFlushScheduled = false
            guard let engine = self.engine else { return }
            self.snapshot = engine.snapshot()
        }
    }

    private func didClose(_ error: String?) {
        guard state == .connected || state == .connecting else { return }
        shell = nil
        if expectingDisconnect {
            expectingDisconnect = false
            state = .disconnected
        } else if let error {
            state = .failed(error)
        } else {
            state = .disconnected
        }
    }
}
