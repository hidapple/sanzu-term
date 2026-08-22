import SwiftUI

/// The terminal page: where a tab lives from the moment a connection
/// attempt starts. While connecting it shows a spinner and a Cancel button
/// over the terminal background, so starting a session reads as "going to
/// the terminal" rather than as an overlay on the home screen; once
/// connected it shows the cell grid. On failure the routing in ContentView
/// drops the tab back to the home page and the root alert reports the
/// error.
struct TerminalScreen: View {
    var session: TerminalSessionModel

    @AppStorage("terminalFontSize") private var fontSize = 14.0

    var body: some View {
        ZStack {
            Color(cgColor: (session.snapshot?.background ?? TermColor(r: 0, g: 0, b: 0)).cgColor())
                .ignoresSafeArea()
            switch session.state {
            case .connected:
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
                    },
                    onMouseTap: { x, y in
                        session.sendMouseTap(pixelX: x, pixelY: y)
                    })
            case .connecting:
                connectingView
            default:
                // Routing only shows this page while connecting/connected;
                // a cancel or failure swaps the page out on the next tick.
                EmptyView()
            }
        }
    }

    /// Connection-in-progress: spinner, target name, and a Cancel escape
    /// hatch (previously impossible — the attempt ran to timeout).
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
