import SwiftUI

/// Settings pane: terminal preferences (font size, agent panel) and
/// about info. Two homes:
/// - a category in the home screen's navigator (chromeless — the tab
///   names it), and
/// - a sheet from the terminal's tab strip ⚙ (`isSheet`), where it gets
///   a title and a Close button, and font size changes apply live to the
///   session visible behind the sheet.
/// Wraps its own NavigationStack so "Licenses" pushes within the pane.
struct SettingsView: View {
    var isSheet = false

    @Environment(\.dismiss) private var dismiss
    @AppStorage("terminalFontSize") private var fontSize = 14.0
    @AppStorage("agentPanelEnabled") private var agentPanelEnabled = true

    var body: some View {
        NavigationStack {
            Form {
                Section("Terminal") {
                    Stepper(value: $fontSize, in: 10...24, step: 1) {
                        HStack {
                            Label("Font Size", systemImage: "textformat.size")
                            Spacer()
                            Text("\(Int(fontSize)) pt")
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }
                    }
                    // Opt-out for the whole agent feature: hides the panel
                    // and its strip toggle, and stops the ps polling.
                    Toggle(isOn: $agentPanelEnabled) {
                        Label("Agent Panel", systemImage: "sparkles")
                    }
                }
                Section("About") {
                    LabeledContent("Version", value: Self.appVersion)
                    NavigationLink("Licenses") {
                        LicensesView()
                    }
                }
            }
            // Embedded in home: no pane title (the tab already labels it).
            // As a sheet there is no such label, so add title + Close.
            .navigationTitle(isSheet ? "Settings" : "")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if isSheet {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Close") { dismiss() }
                    }
                }
            }
        }
    }

    private static var appVersion: String {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String
        switch (version, build) {
        case (let v?, let b?): return "\(v) (\(b))"
        case (let v?, nil): return v
        default: return "dev"
        }
    }
}

/// Trusted server keys recorded by TOFU, with removal — the app's
/// ssh-keygen -R. Removing a host makes the next connection prompt as
/// first-time again. Reached from the home screen's SSH section.
struct KnownHostsView: View {
    @State private var hosts: [KnownHostsStore.KnownHost] = []

    private let store = KnownHostsStore()

    var body: some View {
        List {
            ForEach(hosts) { host in
                VStack(alignment: .leading, spacing: 2) {
                    Text(host.id)
                    Text("\(host.fingerprint) (\(host.entry.keyType))")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .swipeActions {
                    Button("Delete", role: .destructive) {
                        store.remove(host: host.host, port: host.port)
                        reload()
                    }
                }
            }
        }
        .overlay {
            if hosts.isEmpty {
                ContentUnavailableView(
                    "No Trusted Hosts",
                    systemImage: "checkmark.shield",
                    description: Text("Server keys are recorded here when you trust them on first connect."))
            }
        }
        // No pane title: named by the sidebar category.
        .onAppear(perform: reload)
    }

    private func reload() {
        hosts = store.listAll()
    }
}

/// Third-party acknowledgments. Full license texts should ship before
/// App Store release; names and license kinds for now.
private struct LicensesView: View {
    private static let entries: [(name: String, license: String)] = [
        ("libghostty-vt (Ghostty)", "MIT License"),
        ("SwiftNIO SSH", "Apache License 2.0"),
        ("SwiftNIO", "Apache License 2.0"),
        ("Swift Crypto", "Apache License 2.0"),
    ]

    var body: some View {
        List {
            Section {
                ForEach(Self.entries, id: \.name) { entry in
                    LabeledContent(entry.name, value: entry.license)
                }
            } footer: {
                Text("SanzuTerm is built on these open-source projects.")
            }
        }
        .navigationTitle("Licenses")
    }
}
