import SwiftUI

/// The terminal page: where a tab lives from the moment a connection
/// attempt starts. Renders the tab's pane tree — a single pane fills the
/// page (the common case); splits nest side-by-side / stacked panes with
/// hairline dividers, each pane drawing its own session state (grid when
/// connected, spinner+Cancel while connecting). On failure of the last
/// pane the routing in ContentView drops the tab back to the home page
/// and the root alert reports the error.
struct TerminalScreen: View {
    var tab: TerminalTabModel

    @AppStorage("terminalFontSize") private var fontSize = 14.0

    var body: some View {
        ZStack {
            Color(cgColor: backgroundColor.cgColor())
                .ignoresSafeArea()
            PaneTreeView(node: tab.root, tab: tab, fontSize: fontSize)
        }
    }

    private var backgroundColor: TermColor {
        (tab.focusedSession ?? tab.sessions.first)?.snapshot?.background
            ?? TermColor(r: 0, g: 0, b: 0)
    }
}

/// Recursive renderer for the pane tree. Splits stack their subtrees
/// with equal weight (SwiftUI distributes the proposal evenly between
/// two greedy children), so one split is 50/50 and nested splits divide
/// their half again — tmux-like enough for v1; draggable dividers can
/// come later.
private struct PaneTreeView: View {
    var node: TerminalTabModel.Node
    var tab: TerminalTabModel
    var fontSize: Double

    var body: some View {
        switch node {
        case .leaf(let session):
            PaneView(session: session, tab: tab, fontSize: fontSize)
        case .split(let axis, let first, let second):
            let layout = axis == .horizontal
                ? AnyLayout(HStackLayout(spacing: 0))
                : AnyLayout(VStackLayout(spacing: 0))
            layout {
                PaneTreeView(node: first, tab: tab, fontSize: fontSize)
                divider(for: axis)
                PaneTreeView(node: second, tab: tab, fontSize: fontSize)
            }
        }
    }

    private func divider(for axis: TerminalTabModel.SplitAxis) -> some View {
        Rectangle()
            .fill(Color(uiColor: .separator))
            .frame(
                width: axis == .horizontal ? 1 : nil,
                height: axis == .vertical ? 1 : nil)
    }
}

/// One pane: a session rendered by its state. Tapping the grid moves the
/// keyboard (first responder) there, and the same tap reports focus to
/// the tab so split targeting and the focus border follow the keyboard.
private struct PaneView: View {
    var session: TerminalSessionModel
    var tab: TerminalTabModel
    var fontSize: Double

    var body: some View {
        ZStack {
            Color(cgColor: (session.snapshot?.background
                ?? TermColor(r: 0, g: 0, b: 0)).cgColor())
            switch session.state {
            case .connected:
                TerminalGridView(
                    snapshot: session.snapshot,
                    fontSize: fontSize,
                    onInput: { session.send($0) },
                    onGridSizeChange: { cols, rows, cellPx in
                        session.setGridSize(cols: cols, rows: rows, cellSizePx: cellPx)
                    },
                    onMouseTap: { x, y in
                        session.sendMouseTap(pixelX: x, pixelY: y)
                    },
                    onFocus: { tab.focusedSessionID = session.id },
                    onScroll: { rows, x, y in
                        session.scroll(rows: rows, pixelX: x, pixelY: y)
                    },
                    onScrollToRow: { row in
                        session.scrollTo(historyRow: row)
                    })
            case .connecting:
                connectingView
            default:
                // A closed pane is pruned from the tree by SessionManager;
                // this renders at most for the frame in between.
                EmptyView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay {
            // Focus border, only when there is a choice to indicate.
            if tab.paneCount > 1, tab.focusedSessionID == session.id {
                Rectangle()
                    .strokeBorder(Color.sanzuAccent.opacity(0.55), lineWidth: 1)
            }
        }
        .overlay(alignment: .topTrailing) {
            // Close for THIS pane, only while there are siblings to give
            // the space to (a sole pane closes via the tab's ×). Closing
            // is just a disconnect: the .disconnected transition prunes
            // the pane through the same path as an `exit`.
            if tab.paneCount > 1 {
                Button {
                    tab.requestClosePane(session)
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.white.opacity(0.65))
                        .padding(6)
                        .background(.white.opacity(0.14), in: Circle())
                        .padding(6)
                }
                .buttonStyle(.plain)
                // Anchored at the × so the iPad popover points at the
                // tapped spot (same lesson as the tab strip's dialog).
                // Presentation state lives on the tab so Cmd+Shift+W
                // raises the same dialog.
                .confirmationDialog(
                    "Disconnect and close this pane?",
                    isPresented: Binding(
                        get: { tab.confirmingClosePaneID == session.id },
                        set: { if !$0 { tab.confirmingClosePaneID = nil } }
                    ),
                    titleVisibility: .visible
                ) {
                    Button("Close Pane", role: .destructive) {
                        session.disconnect()
                    }
                }
            }
        }
    }

    /// Connection-in-progress: spinner, target name, and a Cancel escape
    /// hatch. Cancelling a split pane collapses it back into its sibling
    /// (the pane-prune path); cancelling a sole pane returns to home.
    private var connectingView: some View {
        VStack(spacing: 12) {
            ProgressView()
                .controlSize(.large)
                .tint(.white)
            if !session.title.isEmpty {
                Text(session.title)
                    .font(.headline)
                    .foregroundStyle(.white)
            }
            Text("Connecting…")
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.7))
            Button("Cancel") {
                session.cancelConnect()
            }
            .buttonStyle(.bordered)
            .tint(.white)
            .padding(.top, 8)
        }
    }
}
