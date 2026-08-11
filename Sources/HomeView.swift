import SwiftUI

/// The app's landing screen: saved connections. Tap a row to connect,
/// swipe to delete, long-press to edit. Keys management and (later)
/// settings and known-hosts management hang off the toolbar.
struct HomeView: View {
    @Bindable var session: TerminalSessionModel

    @State private var connections: [SavedConnection] = []
    @State private var editingConnection: SavedConnection?
    @State private var showSettings = false

    private let store = ConnectionStore()
    private let keyStore = KeyStore()

    var body: some View {
        NavigationStack {
            List {
                if !connections.isEmpty {
                    Section("Connections") {
                        ForEach(connections) { connection in
                            Button {
                                connect(connection)
                            } label: {
                                row(connection)
                            }
                            .foregroundStyle(.primary)
                            .disabled(session.state == .connecting)
                            .swipeActions {
                                Button("Delete", role: .destructive) { delete(connection) }
                            }
                            .contextMenu {
                                Button("Edit") { editingConnection = connection }
                                Button("Delete", role: .destructive) { delete(connection) }
                            }
                        }
                    }
                }
                // Few enough top-level features that SSH resources earn
                // home-screen rows instead of hiding behind settings
                // (user feedback 2026-08-11).
                Section("SSH") {
                    NavigationLink {
                        KeysListView()
                    } label: {
                        sshRowLabel("SSH Keys", systemImage: "key.fill")
                    }
                    NavigationLink {
                        KnownHostsView()
                    } label: {
                        sshRowLabel("Known Hosts", systemImage: "checkmark.shield.fill")
                    }
                }
            }
            .overlay {
                if connections.isEmpty {
                    ContentUnavailableView(
                        "No Saved Connections",
                        systemImage: "server.rack",
                        description: Text("Tap + to add a server."))
                }
                if session.state == .connecting {
                    ProgressView("Connecting…")
                        .padding(24)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                }
            }
            .listStyle(.insetGrouped)
            // Full-bleed rows sprawl on a 13-inch iPad; cap the content
            // width like iPad settings-style apps do.
            .frame(maxWidth: 680)
            .frame(maxWidth: .infinity)
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle("SanzuTerm")
            // Inline: the title lives in the bar with the toolbar buttons
            // instead of scrolling with content (user preference over the
            // default large-title collapse).
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button {
                        showSettings = true
                    } label: {
                        Image(systemName: "gearshape")
                    }
                    Button {
                        editingConnection = SavedConnection(host: "", username: "")
                    } label: {
                        Image(systemName: "plus")
                    }
                }
            }
        }
        .sheet(item: $editingConnection, onDismiss: reload) { connection in
            ConnectionEditView(
                connection: connection,
                isNew: !connections.contains { $0.id == connection.id },
                onConnect: { saved in connect(saved) })
        }
        .sheet(isPresented: $showSettings, onDismiss: reload) {
            SettingsView()
        }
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
        .alert(
            "Connection Failed",
            isPresented: Binding(
                get: { session.lastError != nil },
                set: { if !$0 { session.clearError() } }
            ),
            presenting: session.lastError
        ) { _ in
            Button("OK", role: .cancel) { session.clearError() }
        } message: { error in
            Text(error)
        }
        .onAppear {
            reload()
            consumeNewConnectionRequest()
            autoConnectFromDevConfig()
        }
        .onChange(of: session.wantsNewConnectionSheet) { _, _ in
            consumeNewConnectionRequest()
        }
    }

    /// A NavigationLink label with an explicitly-colored icon. A plain
    /// `Label(_:systemImage:)` lets the icon inherit the row tint, and after
    /// pushing then popping the destination the row keeps a highlighted
    /// state that repaints the icon in the system accent (blue). Pinning
    /// the foreground style makes the icon immune to that transient state.
    private func sshRowLabel(_ title: LocalizedStringKey, systemImage: String) -> some View {
        Label {
            Text(title)
        } icon: {
            Image(systemName: systemImage)
                .foregroundStyle(Color.sanzuAccent)
        }
    }

    private func row(_ connection: SavedConnection) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "server.rack")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(.white)
                .frame(width: 32, height: 32)
                .background(Color.sanzuAccent.gradient, in: RoundedRectangle(cornerRadius: 8))
            VStack(alignment: .leading, spacing: 1) {
                Text(connection.displayName)
                    .font(.body)
                Text(rowSubtitle(connection))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            // Auth badge: key vs password at a glance.
            Image(systemName: {
                if case .key = connection.auth { return "key.fill" }
                return "lock.fill"
            }())
            .font(.footnote)
            .foregroundStyle(.tertiary)
        }
    }

    private func rowSubtitle(_ connection: SavedConnection) -> String {
        let target = "\(connection.username)@\(connection.host):\(connection.port)"
        switch connection.auth {
        case .password:
            return target
        case .key(let keyID):
            let keyName = keyStore.list().first { $0.id == keyID }?.name
            return "\(target) · \(keyName ?? "?")"
        }
    }

    private func connect(_ connection: SavedConnection) {
        ConnectionLauncher.connect(connection, in: session)
    }

    private func delete(_ connection: SavedConnection) {
        store.delete(id: connection.id)
        reload()
    }

    private func reload() {
        connections = store.list()
    }

    /// Opened via the tab strip's "New Connection…": present the editor.
    private func consumeNewConnectionRequest() {
        guard session.wantsNewConnectionSheet else { return }
        session.wantsNewConnectionSheet = false
        editingConnection = SavedConnection(host: "", username: "")
    }

    /// Dev-only: SANZU_DEV_SSH env var points at JSON
    /// {"host":..,"port":..,"user":..,"keyPath":..} with an unencrypted
    /// ed25519 key; auto-connects for CLI-driven simulator runs.
    /// Fires once per process (not per tab — every new tab shows a fresh
    /// HomeView and would otherwise reconnect).
    private static var devAutoConnectFired = false

    private func autoConnectFromDevConfig() {
        struct DevConfig: Decodable {
            var host: String
            var port: Int
            var user: String
            var keyPath: String
            var autoTrustHostKey: Bool?
        }
        guard !Self.devAutoConnectFired,
              session.state == .disconnected,
              let path = ProcessInfo.processInfo.environment["SANZU_DEV_SSH"],
              let data = FileManager.default.contents(atPath: path),
              let config = try? JSONDecoder().decode(DevConfig.self, from: data),
              let pem = try? String(contentsOfFile: config.keyPath, encoding: .utf8),
              let key = try? OpenSSHPrivateKey.parseEd25519(pem: pem)
        else { return }
        Self.devAutoConnectFired = true
        session.autoTrustNewHostKeys = config.autoTrustHostKey ?? false
        session.title = config.host
        session.connect(config: SSHConnectionConfig(
            host: config.host,
            port: config.port,
            username: config.user,
            auth: .ed25519Key(key),
            cols: TerminalSessionModel.cols,
            rows: TerminalSessionModel.rows))
    }
}

/// Create/edit sheet for a saved connection. Secrets policy: the
/// password field starts empty when editing; leaving it empty keeps the
/// stored password (it is never read back into the UI).
struct ConnectionEditView: View {
    @State var connection: SavedConnection
    var isNew: Bool
    var onConnect: (SavedConnection) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var password = ""
    @State private var selectedKeyID: UUID?
    @State private var showKeyPicker = false

    private let store = ConnectionStore()
    private let keyStore = KeyStore()

    private var selectedKey: SSHKeyInfo? {
        guard let selectedKeyID else { return nil }
        return keyStore.list().first { $0.id == selectedKeyID }
    }

    private var usesKey: Binding<Bool> {
        Binding(
            get: {
                if case .key = connection.auth { return true }
                return false
            },
            set: { useKey in
                connection.auth = useKey ? .key(selectedKeyID ?? UUID()) : .password
            })
    }

    private var isValid: Bool {
        guard !connection.host.isEmpty, !connection.username.isEmpty else { return false }
        if case .key = connection.auth, selectedKey == nil { return false }
        return true
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Server") {
                    TextField("Name (optional)", text: $connection.name)
                    TextField("Host", text: $connection.host)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                    TextField("Port", value: $connection.port, format: .number.grouping(.never))
                        .keyboardType(.numberPad)
                    TextField("Username", text: $connection.username)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
                Section("Authentication") {
                    // Key first: key auth is the SSH-idiomatic default,
                    // and new connections start in key mode.
                    Picker("Method", selection: usesKey) {
                        Text("SSH Key").tag(true)
                        Text("Password").tag(false)
                    }
                    .pickerStyle(.segmented)
                    if usesKey.wrappedValue {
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
                    } else {
                        SecureField(
                            isNew ? "Password" : "Password (unchanged if empty)",
                            text: $password)
                    }
                }
                Section {
                    Button("Save & Connect") {
                        let saved = save()
                        dismiss()
                        onConnect(saved)
                    }
                    .disabled(!isValid)
                }
            }
            .navigationTitle(isNew ? "New Connection" : "Edit Connection")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        _ = save()
                        dismiss()
                    }
                    .disabled(!isValid)
                }
            }
            .sheet(isPresented: $showKeyPicker) {
                KeysView(selectedKeyID: $selectedKeyID)
            }
            .onAppear {
                if case .key(let keyID) = connection.auth {
                    selectedKeyID = keyID
                } else if isNew {
                    // New connections default to key auth. A sole key is
                    // preselected; otherwise the picker asks (and offers
                    // generation for users with no keys yet).
                    let keys = keyStore.list()
                    selectedKeyID = keys.count == 1 ? keys[0].id : nil
                    connection.auth = .key(selectedKeyID ?? UUID())
                }
            }
            .onChange(of: selectedKeyID) { _, newValue in
                if let newValue, case .key = connection.auth {
                    connection.auth = .key(newValue)
                }
            }
        }
    }

    private func save() -> SavedConnection {
        if case .key = connection.auth, let selectedKeyID {
            connection.auth = .key(selectedKeyID)
        }
        store.save(connection, password: password.isEmpty ? nil : password)
        return connection
    }
}
