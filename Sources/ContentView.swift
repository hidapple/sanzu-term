import SwiftUI
import Observation

/// Demo screen for the rendering layer: feeds a VT showcase into
/// `TerminalEngine` and draws it with `TerminalGridView`. A clock in the
/// top-right corner updates every second to exercise the snapshot loop.
/// Real input (SSH, IME) comes in later layers.
struct ContentView: View {
    @State private var model = TerminalDemoModel()
    private let clock = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        ZStack {
            Color(cgColor: (model.snapshot?.background ?? TermColor(r: 0, g: 0, b: 0)).cgColor())
                .ignoresSafeArea()
            ScrollView([.horizontal, .vertical]) {
                TerminalGridView(snapshot: model.snapshot)
                    .fixedSize()
                    .padding()
            }
        }
        .onAppear { model.start() }
        .onReceive(clock) { _ in model.tick() }
    }
}

@Observable
final class TerminalDemoModel {
    private(set) var snapshot: TerminalSnapshot?
    @ObservationIgnored private var engine: TerminalEngine?
    @ObservationIgnored
    private let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    func start() {
        guard engine == nil, let engine = TerminalEngine(cols: 80, rows: 24) else { return }
        self.engine = engine
        engine.feed(Self.demoFeed())
        tick()
    }

    func tick() {
        guard let engine else { return }
        let time = timeFormatter.string(from: Date())
        // Save cursor, stamp the clock into the top-right corner, restore.
        engine.feed("\u{1b}7\u{1b}[1;73H\u{1b}[1;33m\(time)\u{1b}[0m\u{1b}8")
        snapshot = engine.snapshot()
    }

    private static func demoFeed() -> String {
        let e = "\u{1b}"
        var s = ""
        s += "\(e)[1;35mSanzuTerm\(e)[0m \(e)[2mlibghostty-vt render state → CoreText cell grid\(e)[0m\r\n"
        s += "\r\n"

        s += "ANSI 16  : "
        for i in 0..<8 { s += "\(e)[4\(i)m  " }
        s += "\(e)[0m "
        for i in 0..<8 { s += "\(e)[10\(i)m  " }
        s += "\(e)[0m\r\n"

        s += "256色    : "
        for i in stride(from: 16, to: 232, by: 6) { s += "\(e)[48;5;\(i)m " }
        s += "\(e)[0m\r\n"

        s += "TrueColor: "
        for i in 0..<60 {
            let r = 40 + i * 215 / 59
            let b = 255 - i * 215 / 59
            s += "\(e)[48;2;\(r);80;\(b)m "
        }
        s += "\(e)[0m\r\n"
        s += "\r\n"

        s += "スタイル : \(e)[1mbold\(e)[0m \(e)[3mitalic\(e)[0m \(e)[4munderline\(e)[0m "
        s += "\(e)[9mstrike\(e)[0m \(e)[7m inverse \(e)[0m \(e)[2mfaint\(e)[0m "
        s += "\(e)[1;4;31mまとめて\(e)[0m\r\n"

        s += "日本語   : こんにちは、世界 👻 全角(ワイド)と半角の混在テスト\r\n"
        s += "\r\n"

        s += "罫線     : ┌─────────────┐\r\n"
        s += "           │ 箱の中身 OK │\r\n"
        s += "           └─────────────┘\r\n"
        s += "\r\n"

        s += "\(e)[1;32muser@ipad\(e)[0m:\(e)[1;34m~/dev/sanzu-term\(e)[0m$ "
        return s
    }
}
