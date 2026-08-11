import SwiftUI

/// Root: the tab strip over the active tab's content — a terminal when
/// connected, the home screen otherwise (Safari model). Closing sessions
/// happens via the tab close buttons.
struct ContentView: View {
    @State private var manager = SessionManager()

    var body: some View {
        VStack(spacing: 0) {
            // Hidden when the only tab is an idle home screen: the sidebar
            // already provides everything and the bare + is redundant. It
            // returns the moment a session (chip) exists.
            if manager.showsTabStrip {
                TabStripView(manager: manager)
            }
            if let tab = manager.activeTab {
                Group {
                    switch tab.state {
                    case .connected:
                        TerminalScreen(session: tab)
                    default:
                        HomeView(session: tab)
                    }
                }
                // Re-create the content views when switching tabs so each
                // tab gets fresh view state (grid views re-report their
                // size for the newly shown session).
                .id(tab.id)
            }
        }
        .tint(.sanzuAccent)
    }
}

private struct TerminalScreen: View {
    var session: TerminalSessionModel

    @AppStorage("terminalFontSize") private var fontSize = 14.0

    var body: some View {
        ZStack {
            Color(cgColor: (session.snapshot?.background ?? TermColor(r: 0, g: 0, b: 0)).cgColor())
                .ignoresSafeArea()
            // The grid fills the safe area; layout changes (rotation,
            // keyboard, Split View) report a new cols x rows and the
            // terminal resizes to fit. No scrolling: the grid IS the
            // viewport (scrollback comes later).
            TerminalGridView(
                snapshot: session.snapshot,
                fontSize: fontSize,
                onInput: { session.send($0) },
                onGridSizeChange: { cols, rows, cellPx in
                    session.setGridSize(cols: cols, rows: rows, cellSizePx: cellPx)
                })
        }
    }
}
