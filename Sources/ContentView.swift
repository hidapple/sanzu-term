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

private struct ConnectForm: View {
    enum AuthMethod: Hashable {
        case password
        case key
    }

    @Bindable var session: TerminalSessionModel

    @State private var host = ""
    @State private var port = "22"
    @State private var username = ""
    @State private var password = ""
    @State private var authMethod: AuthMethod = .password
    @State private var selectedKeyID: UUID?
    @State private var showKeyPicker = false

    private let keyStore = KeyStore()

    private var selectedKey: SSHKeyInfo? {
        guard let selectedKeyID else { return nil }
        return keyStore.list().first { $0.id == selectedKeyID }
    }

    var body: some View {
        form
            .alert(
                session.hostKeyPrompt?.storedFingerprint == nil
                    ? "First Time Connecting to This Server"
                    : "⚠️ Server Key Has Changed",
                isPresented: Binding(
                    get: { session.hostKeyPrompt != nil },
                    set: { if !$0 { session.respondToHostKeyPrompt(accept: false) } }
                ),
                presenting: session.hostKeyPrompt
            ) { prompt in
                Button(
                    prompt.storedFingerprint == nil
                        ? "Trust and Connect" : "Trust New Key and Connect",
                    role: prompt.storedFingerprint == nil ? nil : .destructive
                ) {
                    session.respondToHostKeyPrompt(accept: true)
                }
                Button("Cancel", role: .cancel) {
                    session.respondToHostKeyPrompt(accept: false)
                }
            } message: { prompt in
                let server = "\(prompt.host):\(prompt.port)"
                let key = "\(prompt.candidate.fingerprint) (\(prompt.candidate.keyType))"
                if let stored = prompt.storedFingerprint {
                    Text("The key for \(server) does not match the recorded one. The server may have been reconfigured, or this could be a man-in-the-middle attack.\n\nRecorded: \(stored)\nPresented: \(key)\n\nDo not connect unless you expected this change.")
                } else {
                    Text("Key fingerprint for \(server):\n\n\(key)\n\nVerify it matches the server's own key, e.g. by running: ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub")
                }
            }
    }

    private var form: some View {
        Form {
            Section("Server") {
                TextField("Host", text: $host)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                TextField("Port", text: $port)
                    .keyboardType(.numberPad)
                TextField("Username", text: $username)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            }
            Section("Authentication") {
                Picker("Method", selection: $authMethod) {
                    Text("Password").tag(AuthMethod.password)
                    Text("SSH Key").tag(AuthMethod.key)
                }
                .pickerStyle(.segmented)
                switch authMethod {
                case .password:
                    SecureField("Password", text: $password)
                case .key:
                    Button {
                        showKeyPicker = true
                    } label: {
                        HStack {
                            Text("Key")
                            Spacer()
                            Text(selectedKey?.name ?? "Select…")
                                .foregroundStyle(.secondary)
                        }
                    }
                    .foregroundStyle(.primary)
                }
            }
            Section {
                Button(session.state == .connecting ? "Connecting…" : "Connect") {
                    connectFromForm()
                }
                .disabled(
                    session.state == .connecting || host.isEmpty || username.isEmpty
                        || (authMethod == .key && selectedKey == nil))
            }
            if case .failed(let message) = session.state {
                Section("Error") {
                    Text(message)
                        .font(.callout.monospaced())
                        .foregroundStyle(.red)
                }
            }
        }
        .sheet(isPresented: $showKeyPicker) {
            KeysView(selectedKeyID: $selectedKeyID)
        }
        .onAppear(perform: autoConnectFromDevConfig)
    }

    private func connectFromForm() {
        let auth: SSHConnectionConfig.Auth
        switch authMethod {
        case .password:
            auth = .password(password)
        case .key:
            guard let selectedKeyID,
                  let privateKey = keyStore.privateKey(id: selectedKeyID)
            else { return }
            auth = .ed25519Key(privateKey)
        }
        session.connect(config: SSHConnectionConfig(
            host: host,
            port: Int(port) ?? 22,
            username: username,
            auth: auth,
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
            var autoTrustHostKey: Bool?
        }
        guard session.state == .disconnected,
              let path = ProcessInfo.processInfo.environment["SANZU_DEV_SSH"],
              let data = FileManager.default.contents(atPath: path),
              let config = try? JSONDecoder().decode(DevConfig.self, from: data),
              let pem = try? String(contentsOfFile: config.keyPath, encoding: .utf8),
              let key = try? OpenSSHPrivateKey.parseEd25519(pem: pem)
        else { return }
        session.autoTrustNewHostKeys = config.autoTrustHostKey ?? false
        session.connect(config: SSHConnectionConfig(
            host: config.host,
            port: config.port,
            username: config.user,
            auth: .ed25519Key(key),
            cols: TerminalSessionModel.cols,
            rows: TerminalSessionModel.rows))
    }
}
