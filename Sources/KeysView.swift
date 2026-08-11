import SwiftUI

/// Sheet wrapper for key management/selection (the connection editor's
/// key picker). The settings screen pushes `KeysListView` directly.
///
/// Selection: when `selectedKeyID` is provided, tapping a row selects the
/// key for the connection and dismisses.
struct KeysView: View {
    var selectedKeyID: Binding<UUID?>?

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            KeysListView(selectedKeyID: selectedKeyID)
                // The picker is a standalone sheet with no sidebar to name
                // it, so it keeps a title (unlike the home detail pane).
                .navigationTitle("SSH Keys")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Close") { dismiss() }
                    }
                }
        }
    }
}

/// SSH key management list: generate, paste-import, inspect, delete.
/// Chrome-less so it works both pushed (settings) and wrapped in a
/// sheet (picker).
struct KeysListView: View {
    var selectedKeyID: Binding<UUID?>? = nil

    @Environment(\.dismiss) private var dismiss
    @State private var keys: [SSHKeyInfo] = []
    @State private var creatingName = ""
    @State private var showCreate = false
    @State private var showImport = false
    @State private var detailKey: SSHKeyInfo?

    private let store = KeyStore()

    var body: some View {
            List {
                if keys.isEmpty {
                    Text("No keys yet. Generate one and add its public key to the server's authorized_keys.")
                        .foregroundStyle(.secondary)
                }
                ForEach(keys) { key in
                    Button {
                        if let selection = selectedKeyID {
                            selection.wrappedValue = key.id
                            dismiss()
                        } else {
                            detailKey = key
                        }
                    } label: {
                        keyRowContent(key)
                    }
                    .foregroundStyle(.primary)
                    .swipeActions {
                        Button("Delete", role: .destructive) { delete(key) }
                    }
                    .contextMenu {
                        Button("Copy Public Key") {
                            UIPasteboard.general.string = key.publicKeyOpenSSH
                        }
                        Button("Show Details") { detailKey = key }
                        Button("Delete", role: .destructive) { delete(key) }
                    }
                }
            }
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Button("Generate New Key") {
                            creatingName = ""
                            showCreate = true
                        }
                        Button("Import (Paste)") { showImport = true }
                    } label: {
                        Image(systemName: "plus")
                    }
                }
            }
            .alert("Generate New Key", isPresented: $showCreate) {
                TextField("Name (e.g. iPad Air)", text: $creatingName)
                Button("Generate") {
                    _ = try? store.create(name: creatingName.isEmpty ? "Unnamed Key" : creatingName)
                    reload()
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("An ed25519 key is created on this device; the private key never leaves it.")
            }
            .sheet(isPresented: $showImport) {
                ImportKeyView(onDone: reload)
            }
            .sheet(item: $detailKey) { key in
                KeyDetailView(key: key)
            }
            .onAppear(perform: reload)
    }

    private func keyRowContent(_ key: SSHKeyInfo) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(key.name)
                Text(key.fingerprint)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            if selectedKeyID?.wrappedValue == key.id {
                Image(systemName: "checkmark")
                    .foregroundStyle(.tint)
            }
        }
    }

    private func delete(_ key: SSHKeyInfo) {
        store.delete(id: key.id)
        if selectedKeyID?.wrappedValue == key.id {
            selectedKeyID?.wrappedValue = nil
        }
        reload()
    }

    private func reload() {
        keys = store.list()
    }
}

/// Read-only key details. Shows the public key (copyable) — the private
/// key is intentionally not exportable (decision 2026-08-10).
private struct KeyDetailView: View {
    let key: SSHKeyInfo

    @Environment(\.dismiss) private var dismiss
    @State private var copied = false

    var body: some View {
        NavigationStack {
            Form {
                Section("Public Key") {
                    Text(key.publicKeyOpenSSH)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                    Button(copied ? "Copied" : "Copy Public Key") {
                        UIPasteboard.general.string = key.publicKeyOpenSSH
                        copied = true
                    }
                }
                Section("Fingerprint") {
                    Text(key.fingerprint)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                }
                Section {
                    Text("Add the public key to ~/.ssh/authorized_keys on the server. The private key stays on this device and cannot be exported.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle(key.name)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
            }
        }
    }
}

/// Paste-import for an existing OpenSSH ed25519 private key. Secondary
/// path — generation is preferred because pasted keys transit the
/// clipboard.
private struct ImportKeyView: View {
    var onDone: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var pem = ""
    @State private var errorMessage: String?

    private let store = KeyStore()

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Name", text: $name)
                }
                Section("Private Key (OpenSSH format)") {
                    TextEditor(text: $pem)
                        .font(.caption.monospaced())
                        .frame(minHeight: 160)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                }
                if let errorMessage {
                    Section {
                        Text(errorMessage).foregroundStyle(.red)
                    }
                }
                Section {
                    Text("Generating a key in the app is safer: a pasted private key has passed through the clipboard.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Import Key")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Import") {
                        do {
                            _ = try store.importKey(
                                name: name.isEmpty ? "Imported Key" : name, pem: pem)
                            onDone()
                            dismiss()
                        } catch {
                            errorMessage = String(describing: error)
                        }
                    }
                    .disabled(pem.isEmpty)
                }
            }
        }
    }
}
