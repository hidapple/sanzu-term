import SwiftUI
import GhosttyVt

/// Smoke test view: feeds VT escape sequences (including Japanese wide
/// characters) into libghostty-vt and shows the parsed screen as plain text.
/// This only proves the library links and works; the real renderer comes later.
struct ContentView: View {
    var body: some View {
        ScrollView {
            Text(Self.smokeTest())
                .font(.system(.body, design: .monospaced))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
        }
    }

    static func smokeTest() -> String {
        var terminal: GhosttyTerminal? = nil
        guard ghostty_terminal_new(nil, &terminal, 80, 24) == GHOSTTY_SUCCESS,
              let terminal
        else { return "ghostty_terminal_new failed" }
        defer { ghostty_terminal_free(terminal) }

        let input = "\u{1b}[1;31mHello\u{1b}[0m from libghostty-vt \(ghosttyVersion())\r\n"
            + "こんにちは、世界 👻\r\n"
            + "\u{1b}[3Cindented by cursor-forward\r\n"
        let bytes = Array(input.utf8)
        bytes.withUnsafeBufferPointer { buf in
            ghostty_terminal_vt_write(terminal, buf.baseAddress, buf.count)
        }

        var opts = GhosttyFormatterTerminalOptions()
        opts.size = MemoryLayout<GhosttyFormatterTerminalOptions>.size
        opts.emit = GHOSTTY_FORMATTER_FORMAT_PLAIN
        opts.trim = true

        var formatter: GhosttyFormatter? = nil
        guard ghostty_formatter_terminal_new(nil, &formatter, terminal, opts) == GHOSTTY_SUCCESS,
              let formatter
        else { return "ghostty_formatter_terminal_new failed" }
        defer { ghostty_formatter_free(formatter) }

        var ptr: UnsafeMutablePointer<UInt8>? = nil
        var len: size_t = 0
        guard ghostty_formatter_format_alloc(formatter, nil, &ptr, &len) == GHOSTTY_SUCCESS,
              let ptr
        else { return "ghostty_formatter_format_alloc failed" }
        defer { ghostty_free(nil, ptr, len) }

        return String(decoding: UnsafeBufferPointer(start: ptr, count: len), as: UTF8.self)
    }

    private static func ghosttyVersion() -> String {
        "" // build_info API hookup comes later; placeholder for now
    }
}
