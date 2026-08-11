import SwiftUI

/// Root: the home screen (saved connections) until a session is live,
/// then the terminal.
struct ContentView: View {
    @State private var session = TerminalSessionModel()

    var body: some View {
        Group {
            switch session.state {
            case .connected:
                TerminalScreen(session: session)
            default:
                HomeView(session: session)
            }
        }
        .tint(.sanzuAccent)
    }
}

private struct TerminalScreen: View {
    var session: TerminalSessionModel

    @State private var showDisconnectConfirm = false
    @AppStorage("terminalFontSize") private var fontSize = 14.0

    var body: some View {
        ZStack(alignment: .topTrailing) {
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
            // Session close without typing exit (user request 2026-08-09).
            // Translucent so the terminal content underneath stays legible;
            // a confirmation guards against accidental taps.
            Button {
                showDisconnectConfirm = true
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.8))
                    .padding(10)
                    .background(.white.opacity(0.15), in: Circle())
            }
            .padding(.top, 8)
            .padding(.trailing, 12)
            .confirmationDialog(
                "Disconnect from the server?",
                isPresented: $showDisconnectConfirm,
                titleVisibility: .visible
            ) {
                Button("Disconnect", role: .destructive) {
                    session.disconnect()
                }
            }
        }
    }
}
