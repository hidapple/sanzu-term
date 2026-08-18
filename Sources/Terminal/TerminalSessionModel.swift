import Foundation
import Observation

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

    private(set) var state: State = .disconnected
    private(set) var snapshot: TerminalSnapshot?
    var hostKeyPrompt: HostKeyPrompt?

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

    /// Last time remote output arrived, written at most once per second
    /// so observers are not invalidated on every chunk. "Recent output"
    /// is the agent panel's running/quiet signal.
    private(set) var lastOutputAt: Date?

    @ObservationIgnored private var engine: TerminalEngine?
    @ObservationIgnored private var connection: SSHConnection?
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
        connection?.resize(cols: cols, rows: rows)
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

    func connect(config: SSHConnectionConfig) {
        guard state != .connecting, state != .connected else { return }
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
            self?.connection?.send(bytes)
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
        lastOutputAt = nil
        state = .connecting

        Task {
            do {
                let connection = try await SSHConnection.connect(
                    config: config,
                    validateHostKey: { [weak self] candidate, decision in
                        Task { @MainActor in
                            guard let self, generation == self.connectGeneration else {
                                decision(false)
                                return
                            }
                            self.validate(candidate, config: config, decision: decision)
                        }
                    },
                    onOutput: { [weak self] bytes in
                        Task { @MainActor in
                            guard let self, generation == self.connectGeneration else { return }
                            self.didReceive(bytes)
                        }
                    },
                    onClose: { [weak self] error in
                        Task { @MainActor in
                            guard let self, generation == self.connectGeneration else { return }
                            self.didClose(error)
                        }
                    })
                guard generation == self.connectGeneration else {
                    // Cancelled while the handshake was in flight; the user
                    // has already moved on — tear the late connection down.
                    connection.disconnect()
                    return
                }
                self.connection = connection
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
        connection?.send(text)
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
        connection?.disconnect()
        connection = nil
        // State settles via didClose.
    }

    private func didReceive(_ bytes: [UInt8]) {
        guard let engine else { return }
        // Throttled activity stamp: at most one write per second so the
        // agent panel is not re-evaluated on every output chunk.
        let now = Date()
        if lastOutputAt.map({ now.timeIntervalSince($0) > 1 }) ?? true {
            lastOutputAt = now
        }
        engine.feed(bytes)
        snapshot = engine.snapshot()
    }

    private func didClose(_ error: String?) {
        guard state == .connected || state == .connecting else { return }
        connection = nil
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
