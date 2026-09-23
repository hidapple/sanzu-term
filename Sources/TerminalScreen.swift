import SwiftUI

/// The terminal page: where a tab lives from the moment a connection
/// attempt starts. Renders the tab's pane tree — a single pane fills the
/// page (the common case); splits nest side-by-side / stacked panes with
/// draggable hairline dividers, each pane drawing its own session state
/// (grid when connected, spinner+Cancel while connecting). On failure of
/// the last pane the routing in ContentView drops the tab back to the
/// home page and the root alert reports the error.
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

/// Recursive renderer for the pane tree: a leaf is a pane, a split is two
/// subtrees sized by the node's ratio with a draggable divider between.
private struct PaneTreeView: View {
    var node: TerminalTabModel.Node
    var tab: TerminalTabModel
    var fontSize: Double

    var body: some View {
        switch node {
        case .leaf(let session):
            PaneView(session: session, tab: tab, fontSize: fontSize)
        case .split(let id, let axis, let ratio, let first, let second):
            SplitPaneView(
                splitID: id, axis: axis, ratio: ratio, first: first, second: second,
                tab: tab, fontSize: fontSize)
        }
    }
}

/// One split node. The two subtrees get `ratio : 1 - ratio` of the
/// length along the split axis (the divider's own point excluded), and
/// the divider carries a wide invisible grab area: dragging it rewrites
/// the node's ratio on the tab (live — the grids re-report their cell
/// counts as they cross cell boundaries, so the remote shells reflow
/// during the drag, as on desktop terminals); double-tapping it restores
/// an even split.
private struct SplitPaneView: View {
    var splitID: UUID
    var axis: TerminalTabModel.SplitAxis
    var ratio: Double
    var first: TerminalTabModel.Node
    var second: TerminalTabModel.Node
    var tab: TerminalTabModel
    var fontSize: Double

    /// Ratio when the current divider drag began; nil while idle. Drag
    /// translations are applied to this, not to the live ratio, so a
    /// drag is stable however often the layout re-renders underneath it.
    @State private var dragStartRatio: Double?

    private static let dividerThickness: CGFloat = 1
    /// Touch target straddling the hairline — the line itself is far too
    /// thin to grab. Kept narrow because it sits above the panes: the
    /// first pane's × button ends 6pt short of the divider, and a wider
    /// grab area would swallow taps on it.
    private static let grabThickness: CGFloat = 16
    /// A pane never shrinks below this many points along the split axis:
    /// enough to stay visibly a pane, and to keep its grid at ≥ 2 cells
    /// (below which the grid stops reporting sizes).
    private static let minPaneLength: CGFloat = 60

    private var isHorizontal: Bool { axis == .horizontal }

    var body: some View {
        GeometryReader { geometry in
            let total = isHorizontal ? geometry.size.width : geometry.size.height
            let available = max(0, total - Self.dividerThickness)
            let firstLength = (available * ratio).rounded()
            let secondLength = max(0, available - firstLength)
            let layout = isHorizontal
                ? AnyLayout(HStackLayout(spacing: 0))
                : AnyLayout(VStackLayout(spacing: 0))
            layout {
                PaneTreeView(node: first, tab: tab, fontSize: fontSize)
                    .frame(
                        width: isHorizontal ? firstLength : nil,
                        height: isHorizontal ? nil : firstLength)
                divider(available: available)
                PaneTreeView(node: second, tab: tab, fontSize: fontSize)
                    .frame(
                        width: isHorizontal ? secondLength : nil,
                        height: isHorizontal ? nil : secondLength)
            }
        }
    }

    private func divider(available: CGFloat) -> some View {
        Rectangle()
            .fill(dragStartRatio == nil ? Color(uiColor: .separator) : Color.sanzuAccent)
            .frame(
                width: isHorizontal ? Self.dividerThickness : nil,
                height: isHorizontal ? nil : Self.dividerThickness)
            .overlay {
                // The grab area is wider than the hairline and so hangs
                // over both neighbors; SwiftUI still hit-tests it there
                // (nothing clips), and zIndex keeps the divider above the
                // sibling panes, which would otherwise win as later
                // stack children.
                Color.clear
                    .frame(
                        width: isHorizontal ? Self.grabThickness : nil,
                        height: isHorizontal ? nil : Self.grabThickness)
                    .contentShape(Rectangle())
                    .gesture(dragGesture(available: available))
                    .onTapGesture(count: 2) {
                        tab.setSplitRatio(0.5, of: splitID)
                    }
            }
            .zIndex(1)
    }

    /// Global coordinate space: the divider itself moves with every
    /// ratio change, so a local-space translation would chase its own
    /// tail.
    private func dragGesture(available: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 2, coordinateSpace: .global)
            .onChanged { value in
                let start = dragStartRatio ?? ratio
                if dragStartRatio == nil { dragStartRatio = start }
                guard available > 0 else { return }
                let delta = isHorizontal ? value.translation.width : value.translation.height
                let minRatio = min(0.5, Self.minPaneLength / available)
                let proposed = (start * available + delta) / available
                tab.setSplitRatio(min(max(proposed, minRatio), 1 - minRatio), of: splitID)
            }
            .onEnded { _ in
                dragStartRatio = nil
            }
    }
}

/// One pane: a session rendered by its state. Tapping the grid moves the
/// keyboard (first responder) there, and the same tap reports focus to
/// the tab so split targeting and the focus border follow the keyboard.
private struct PaneView: View {
    var session: TerminalSessionModel
    var tab: TerminalTabModel
    var fontSize: Double

    /// Key being added/edited from this pane's key bar (+ or long
    /// press); non-nil presents the editor sheet.
    @State private var editingCustomKey: CustomKey?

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
                    onPaste: { session.paste($0) },
                    // Read here so this pane re-renders (and its key
                    // bar rebuilds) when the store changes.
                    customKeys: CustomKeyStore.shared.keys,
                    onCustomKeyAction: { action in
                        switch action {
                        case .add: editingCustomKey = CustomKey()
                        case .edit(let key): editingCustomKey = key
                        case .delete(let key): CustomKeyStore.shared.delete(id: key.id)
                        }
                    },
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
        .sheet(item: $editingCustomKey) { key in
            CustomKeyEditor(key: key)
        }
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
