import Foundation
import Observation

/// A window tab: a tree of terminal panes (tab splitting v1, 2026-08-23).
///
/// A tab starts as a single leaf. Splitting the focused pane replaces its
/// leaf with a split node whose second child is a fresh session connected
/// to the same destination. Sessions remain the model of record for
/// connection state; the tab owns only arrangement and focus.
@MainActor
@Observable
final class TerminalTabModel: Identifiable {
    let id = UUID()

    enum SplitAxis {
        /// Panes side by side (vertical divider between them).
        case horizontal
        /// Panes stacked (horizontal divider between them).
        case vertical
    }

    /// Pane arrangement. A value-type tree over reference-type sessions:
    /// structural edits replace `root` wholesale — trees are tiny, and a
    /// whole-tree swap is exactly one observable mutation per edit.
    indirect enum Node {
        case leaf(TerminalSessionModel)
        /// `ratio` is the share of the split's length (minus the divider)
        /// given to `first`; 0.5 is an even split. `id` lets the divider's
        /// drag address this node inside the value tree.
        case split(id: UUID, axis: SplitAxis, ratio: Double, first: Node, second: Node)
    }

    private(set) var root: Node

    /// The pane that owns keyboard/visual focus. Mirrors first-responder
    /// truth: it follows taps (the tapped grid takes the keyboard) and
    /// falls back to a surviving pane when the focused one closes. Split
    /// targeting and the focus border key off this.
    var focusedSessionID: UUID

    /// Pane whose close-confirmation dialog should be on screen. Lives on
    /// the tab (not view @State) so both the pane's × button and the
    /// Cmd+Shift+W shortcut in the tab strip can raise the same dialog,
    /// which the pane's own view renders (anchored at its ×).
    var confirmingClosePaneID: UUID?

    init(session: TerminalSessionModel) {
        root = .leaf(session)
        focusedSessionID = session.id
    }

    /// Panes in layout order (leaf traversal).
    var sessions: [TerminalSessionModel] { Self.collect(root) }

    private static func collect(_ node: Node) -> [TerminalSessionModel] {
        switch node {
        case .leaf(let session): [session]
        case .split(_, _, _, let first, let second): collect(first) + collect(second)
        }
    }

    var focusedSession: TerminalSessionModel? {
        sessions.first { $0.id == focusedSessionID }
    }

    var paneCount: Int { sessions.count }

    // MARK: Tab-level rollups (chips, agent panel, page routing)

    var title: String {
        focusedSession?.title ?? sessions.first?.title ?? ""
    }

    /// Any pane rang the bell / notified while the tab was in the
    /// background.
    var needsAttention: Bool { sessions.contains { $0.needsAttention } }

    var isConnected: Bool { sessions.contains { $0.state == .connected } }

    /// Terminal page vs home page: a tab shows the terminal from the
    /// moment any pane starts a connection attempt (Safari model, now per
    /// pane).
    var showsTerminal: Bool {
        sessions.contains { $0.state == .connected || $0.state == .connecting }
    }

    /// The session whose alert should be on screen for this tab: a
    /// mid-handshake host-key prompt wins over a failure message, focus
    /// is the tiebreak. Needed because an alert can belong to a
    /// non-focused pane (e.g. a split whose connection attempt fails).
    var alertSession: TerminalSessionModel? {
        sessions.first { $0.hostKeyPrompt != nil }
            ?? sessions.first { $0.lastError != nil }
            ?? focusedSession
    }

    /// Looking at the tab answers every pane's attention request — all
    /// panes are visible at once.
    func clearAttention() {
        for session in sessions { session.clearAttention() }
    }

    /// Ask to close a pane: connected panes confirm first (the pane's
    /// view renders the dialog), others close immediately. Closing is
    /// just a disconnect — the `.disconnected` transition prunes the
    /// pane through the same path as an `exit`. A sole pane is the tab
    /// itself; that closes via the tab's ×.
    func requestClosePane(_ session: TerminalSessionModel) {
        guard paneCount > 1 else { return }
        if session.state == .connected {
            confirmingClosePaneID = session.id
        } else {
            session.disconnect()
        }
    }

    // MARK: Structural edits

    /// Replace `target`'s leaf with an even split of (target, newcomer).
    /// The newcomer goes second, i.e. right of / below the target.
    func split(
        _ target: TerminalSessionModel,
        adding newcomer: TerminalSessionModel,
        axis: SplitAxis
    ) {
        root = Self.splitting(root, target: target.id, newcomer: newcomer, axis: axis)
    }

    private static func splitting(
        _ node: Node, target: UUID, newcomer: TerminalSessionModel, axis: SplitAxis
    ) -> Node {
        switch node {
        case .leaf(let session) where session.id == target:
            .split(id: UUID(), axis: axis, ratio: 0.5, first: .leaf(session), second: .leaf(newcomer))
        case .leaf:
            node
        case .split(let id, let nodeAxis, let ratio, let first, let second):
            .split(
                id: id, axis: nodeAxis, ratio: ratio,
                first: splitting(first, target: target, newcomer: newcomer, axis: axis),
                second: splitting(second, target: target, newcomer: newcomer, axis: axis))
        }
    }

    /// Hard floor/ceiling on a split's ratio; the view applies the real
    /// (pixel-based) minimum pane size on top of this.
    static let ratioRange = 0.05...0.95

    /// Resize a split (the divider drag). No-op for an unknown id.
    func setSplitRatio(_ ratio: Double, of splitID: UUID) {
        let clamped = min(max(ratio, Self.ratioRange.lowerBound), Self.ratioRange.upperBound)
        root = Self.resizing(root, splitID: splitID, ratio: clamped)
    }

    private static func resizing(_ node: Node, splitID: UUID, ratio: Double) -> Node {
        switch node {
        case .leaf:
            node
        case .split(let id, let axis, let current, let first, let second):
            .split(
                id: id, axis: axis, ratio: id == splitID ? ratio : current,
                first: resizing(first, splitID: splitID, ratio: ratio),
                second: resizing(second, splitID: splitID, ratio: ratio))
        }
    }

    /// Remove a pane; its sibling subtree takes the space. No-op for the
    /// last pane — a tab is never empty, and a sole disconnected leaf is
    /// exactly the home page state.
    func removePane(_ session: TerminalSessionModel) {
        guard paneCount > 1 else { return }
        guard let pruned = Self.removing(root, target: session.id) else { return }
        root = pruned
        if focusedSessionID == session.id, let fallback = sessions.first {
            focusedSessionID = fallback.id
        }
    }

    private static func removing(_ node: Node, target: UUID) -> Node? {
        switch node {
        case .leaf(let session):
            return session.id == target ? nil : node
        case .split(let id, let axis, let ratio, let first, let second):
            switch (removing(first, target: target), removing(second, target: target)) {
            case (nil, let survivor?), (let survivor?, nil):
                return survivor
            case (let first?, let second?):
                return .split(id: id, axis: axis, ratio: ratio, first: first, second: second)
            case (nil, nil):
                // Unreachable: session ids are unique in the tree.
                return nil
            }
        }
    }
}
