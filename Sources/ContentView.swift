import SwiftUI

/// Entry screen: SSH connection form, then the live terminal.
struct ContentView: View {
    @State private var session = TerminalSessionModel()

    var body: some View {
        switch session.state {
        case .connected:
            TerminalScreen(session: session)
        default:
            ConnectForm(session: session)
        }
    }
}

private struct TerminalScreen: View {
    var session: TerminalSessionModel

    var body: some View {
        ZStack {
            Color(cgColor: (session.snapshot?.background ?? TermColor(r: 0, g: 0, b: 0)).cgColor())
                .ignoresSafeArea()
            ScrollView([.horizontal, .vertical]) {
                TerminalGridView(
                    snapshot: session.snapshot,
                    onInput: { session.send($0) })
                .fixedSize()
                .padding()
            }
        }
    }
}

private struct ConnectForm: View {
    var session: TerminalSessionModel

    @State private var host = ""
    @State private var port = "22"
    @State private var username = ""
    @State private var password = ""

    var body: some View {
        Form {
            Section("接続先") {
                TextField("ホスト", text: $host)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                TextField("ポート", text: $port)
                    .keyboardType(.numberPad)
                TextField("ユーザー名", text: $username)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                SecureField("パスワード", text: $password)
            }
            Section {
                Button(session.state == .connecting ? "接続中…" : "接続") {
                    connectFromForm()
                }
                .disabled(session.state == .connecting || host.isEmpty || username.isEmpty)
            }
            if case .failed(let message) = session.state {
                Section("エラー") {
                    Text(message)
                        .font(.callout.monospaced())
                        .foregroundStyle(.red)
                }
            }
        }
        .onAppear(perform: autoConnectFromDevConfig)
    }

    private func connectFromForm() {
        session.connect(config: SSHConnectionConfig(
            host: host,
            port: Int(port) ?? 22,
            username: username,
            auth: .password(password),
            cols: TerminalSessionModel.cols,
            rows: TerminalSessionModel.rows))
    }

    /// Dev-only shortcut: SANZU_DEV_SSH points at a JSON file
    /// {"host":..,"port":..,"user":..,"keyPath":..} with an unencrypted
    /// ed25519 key. Lets CLI-driven simulator runs connect to a local test
    /// sshd without touching the form. No-op when the variable is unset.
    private func autoConnectFromDevConfig() {
        struct DevConfig: Decodable {
            var host: String
            var port: Int
            var user: String
            var keyPath: String
        }
        guard session.state == .disconnected,
              let path = ProcessInfo.processInfo.environment["SANZU_DEV_SSH"],
              let data = FileManager.default.contents(atPath: path),
              let config = try? JSONDecoder().decode(DevConfig.self, from: data),
              let pem = try? String(contentsOfFile: config.keyPath, encoding: .utf8),
              let key = try? OpenSSHPrivateKey.parseEd25519(pem: pem)
        else { return }
        session.connect(config: SSHConnectionConfig(
            host: config.host,
            port: config.port,
            username: config.user,
            auth: .ed25519Key(key),
            cols: TerminalSessionModel.cols,
            rows: TerminalSessionModel.rows))
    }
}
