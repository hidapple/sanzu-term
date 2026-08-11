import SwiftUI

/// Root: the home screen (saved connections) until a session is live,
/// then the terminal.
struct ContentView: View {
    @State private var session = TerminalSessionModel()

    var body: some View {
        switch session.state {
        case .connected:
            TerminalScreen(session: session)
        default:
            HomeView(session: session)
        }
    }
}

private struct TerminalScreen: View {
    var session: TerminalSessionModel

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
                onInput: { session.send($0) },
                onGridSizeChange: { cols, rows, cellPx in
                    session.setGridSize(cols: cols, rows: rows, cellSizePx: cellPx)
                })
        }
    }
}
