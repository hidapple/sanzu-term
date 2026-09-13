import Foundation
import Observation

/// Owns the window's session tabs (Safari model: a tab is either an
/// unconnected home screen or a live terminal, now possibly split into
/// panes). One instance per window scene — OS multiwindow gives each
/// window its own manager.
@MainActor
@Observable
final class SessionManager {
    private(set) var tabs: [TerminalTabModel] = []
    var activeTabID: UUID? {
        didSet {
            // Looking at a tab answers its attention request.
            activeTab?.clearAttention()
        }
    }

    var activeTab: TerminalTabModel? {
        tabs.first { $0.id == activeTabID }
    }

    /// Chips to render. A sole unconnected home tab has no chip — every
    /// interaction with it would be a no-op (select the already-active
    /// tab / respawn an identical one). In that state the strip shows
    /// only the tab-shaped + button, whose tap actually adds a tab, so
    /// looks and behavior agree (UI iteration with the user 2026-08-11).
    var chipTabs: [TerminalTabModel] {
        if tabs.count == 1, let only = tabs.first, !only.showsTerminal {
            return []
        }
        return tabs
    }

    /// Whether to show the tab strip at all. When the only tab is an idle
    /// home screen there are no chips and the bare + duplicates the home
    /// screen's own new-connection affordances, so the whole strip is
    /// hidden for a clean home. Starting a connection makes a chip appear,
    /// which brings the strip back automatically.
    var showsTabStrip: Bool { !chipTabs.isEmpty }

    init() {
        newTab()
    }

    @discardableResult
    func newTab() -> TerminalTabModel {
        let session = TerminalSessionModel()
        let tab = TerminalTabModel(session: session)
        wire(session, in: tab)
        tabs.append(tab)
        activeTabID = tab.id
        return tab
    }

    /// Attach the tab-context callbacks every session needs, whether it
    /// was born with its tab or added by a split.
    private func wire(_ session: TerminalSessionModel, in tab: TerminalTabModel) {
        // A bell or desktop notification in a background tab means some
        // process there (typically an agent finishing or asking for
        // input) wants the user. The active tab is already on screen —
        // even its non-focused panes are visible — so its signals are
        // ignored.
        session.onBellFired = { [weak self, weak session, weak tab] in
            guard let self, let session, let tab else { return }
            if self.activeTabID != tab.id {
                session.flagAttention(message: nil)
            }
        }
        session.onNotified = { [weak self, weak session, weak tab] message in
            guard let self, let session, let tab else { return }
            if self.activeTabID != tab.id {
                session.flagAttention(message: message)
            }
        }
        // A pane whose session ended (exit, cancelled connect, cleared
        // failure) gives its space back to its sibling. A sole pane
        // stays put — the tab simply becomes the home page, as before
        // splits existed.
        session.onStateChanged = { [weak session, weak tab] state in
            guard state == .disconnected, let session, let tab else { return }
            tab.removePane(session)
        }
    }

    /// The session to start a new connection in: reuse the active tab
    /// when it is an idle single-pane home screen (avoids leaving a
    /// stray empty tab behind), otherwise open a fresh tab.
    @discardableResult
    func sessionForNewConnection() -> TerminalSessionModel {
        if let active = activeTab, active.paneCount == 1,
           let session = active.sessions.first, session.state == .disconnected {
            return session
        }
        return newTab().sessions.first!
    }

    // MARK: Splitting

    /// Enough for an iPad screen; beyond this, cells get too small to
    /// be readable. Settings candidate if anyone asks.
    static let maxPanesPerTab = 4

    var canSplitActiveTab: Bool {
        guard let tab = activeTab, tab.paneCount < Self.maxPanesPerTab,
              let focused = tab.focusedSession
        else { return false }
        return focused.state == .connected && focused.currentConfig != nil
    }

    /// Split the active tab's focused pane: a new session to the same
    /// destination opens beside (.horizontal) or below (.vertical) it,
    /// as another shell channel on the source pane's SSH connection
    /// (2026-09-13; v1 dialed a separate connection per pane). The
    /// resolved config still travels along for the fallback dial.
    func splitActiveTab(axis: TerminalTabModel.SplitAxis) {
        guard canSplitActiveTab, let tab = activeTab,
              let source = tab.focusedSession, let config = source.currentConfig
        else { return }
        let session = TerminalSessionModel()
        session.title = source.title
        wire(session, in: tab)
        tab.split(source, adding: session, axis: axis)
        session.connect(config: config, sharing: source.connection)
    }

    /// Disconnects every pane (if needed) and removes the tab. The last
    /// tab is replaced with a fresh home tab so the window is never
    /// empty; when the active tab closes, its nearest neighbor takes
    /// over.
    func close(_ tab: TerminalTabModel) {
        guard let index = tabs.firstIndex(where: { $0.id == tab.id }) else { return }
        // Snapshot: disconnecting mutates the pane tree via the
        // state-change callback.
        for session in tab.sessions {
            session.disconnect()
        }
        tabs.remove(at: index)
        if tabs.isEmpty {
            newTab()
        } else if activeTabID == tab.id {
            activeTabID = tabs[min(index, tabs.count - 1)].id
        }
    }

    func closeActiveTab() {
        if let activeTab { close(activeTab) }
    }
}
