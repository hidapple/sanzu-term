import Foundation
import Observation

/// Owns the window's session tabs (Safari model: a tab is either an
/// unconnected home screen or a live terminal). One instance per window
/// scene — OS multiwindow gives each window its own manager.
@MainActor
@Observable
final class SessionManager {
    private(set) var tabs: [TerminalSessionModel] = []
    var activeTabID: UUID? {
        didSet {
            // Looking at a tab answers its attention request.
            activeTab?.clearAttention()
        }
    }

    var activeTab: TerminalSessionModel? {
        tabs.first { $0.id == activeTabID }
    }

    /// Chips to render. A sole unconnected home tab has no chip — every
    /// interaction with it would be a no-op (select the already-active
    /// tab / respawn an identical one). In that state the strip shows
    /// only the tab-shaped + button, whose tap actually adds a tab, so
    /// looks and behavior agree (UI iteration with the user 2026-08-11).
    var chipTabs: [TerminalSessionModel] {
        if tabs.count == 1, let only = tabs.first,
           only.state != .connected, only.state != .connecting {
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

    func newTab() {
        let tab = TerminalSessionModel()
        // A bell or desktop notification on a background tab means some
        // process there (typically an agent finishing or asking for
        // input) wants the user; the active tab is already on screen, so
        // its signals are ignored.
        tab.onBellFired = { [weak self, weak tab] in
            guard let self, let tab else { return }
            if self.activeTabID != tab.id {
                tab.flagAttention(message: nil)
            }
        }
        tab.onNotified = { [weak self, weak tab] message in
            guard let self, let tab else { return }
            if self.activeTabID != tab.id {
                tab.flagAttention(message: message)
            }
        }
        tabs.append(tab)
        activeTabID = tab.id
    }

    /// The tab to start a new session in: reuse the active tab when it is
    /// an idle home screen (avoids leaving a stray empty tab behind),
    /// otherwise open a fresh one. Returned tab is made active.
    @discardableResult
    func tabForNewSession() -> TerminalSessionModel {
        if let active = activeTab, active.state == .disconnected {
            return active
        }
        newTab()
        return activeTab!
    }

    /// Disconnects (if needed) and removes the tab. The last tab is
    /// replaced with a fresh home tab so the window is never empty; when
    /// the active tab closes, its nearest neighbor takes over.
    func close(_ tab: TerminalSessionModel) {
        guard let index = tabs.firstIndex(where: { $0.id == tab.id }) else { return }
        tab.disconnect()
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
