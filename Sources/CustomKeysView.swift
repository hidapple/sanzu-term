import SwiftUI
import UIKit

/// The home screen's Custom Keys category: the keyboard bar's
/// user-defined keys as a list in bar order — drag to reorder (Edit),
/// swipe to delete, tap to edit, + to add. The bar offers add/edit/
/// delete in place too (+ key, long press); this list is where
/// reordering lives. Every change goes straight to the shared store,
/// so every open key bar updates as you save.
struct CustomKeysView: View {
    @State private var editingKey: CustomKey?

    private var store: CustomKeyStore { .shared }

    var body: some View {
        List {
            ForEach(store.keys) { key in
                Button {
                    editingKey = key
                } label: {
                    row(key)
                }
                .foregroundStyle(.primary)
                .swipeActions {
                    Button("Delete", role: .destructive) { store.delete(id: key.id) }
                }
            }
            .onDelete { offsets in
                for id in offsets.map({ store.keys[$0].id }) {
                    store.delete(id: id)
                }
            }
            .onMove { source, destination in
                store.move(fromOffsets: source, toOffset: destination)
            }
        }
        .overlay {
            if store.keys.isEmpty {
                ContentUnavailableView(
                    "No Custom Keys",
                    systemImage: "keyboard.badge.ellipsis",
                    description: Text("Add commands you type often, here or with the + key on the keyboard bar. Each one becomes a key after the arrow keys."))
            }
        }
        // No pane title: the home category names it (same as the other
        // categories).
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    editingKey = CustomKey()
                } label: {
                    Image(systemName: "plus")
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                if !store.keys.isEmpty {
                    EditButton()
                }
            }
        }
        .sheet(item: $editingKey) { key in
            CustomKeyEditor(key: key)
        }
    }

    private func row(_ key: CustomKey) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(key.caption)
                if !key.label.isEmpty {
                    Text(key.text)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer()
            if key.sendsEnter {
                // Mirrors the editor's "Send Enter" toggle at a glance.
                Image(systemName: "return")
                    .foregroundStyle(.secondary)
            }
        }
    }
}

/// Add/edit sheet for one key, presented from the home list and from
/// the key bar itself (+ key, long-press Edit). A new key
/// (`CustomKey()`) and an existing one go through the same form; Save
/// upserts by id.
struct CustomKeyEditor: View {
    @State private var draft: CustomKey
    private let isNew: Bool

    @Environment(\.dismiss) private var dismiss

    init(key: CustomKey) {
        _draft = State(initialValue: key)
        isNew = !CustomKeyStore.shared.keys.contains { $0.id == key.id }
    }

    private var canSave: Bool {
        !draft.text.trimmingCharacters(in: .whitespaces).isEmpty
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Label", text: $draft.label)
                    CommandField(text: $draft.text, placeholder: String(localized: "Command"))
                } footer: {
                    Text("The label is the key's caption. Leave it empty to show the command itself.")
                }
                Section {
                    Toggle("Send Enter", isOn: $draft.sendsEnter)
                } footer: {
                    Text("On, the command runs as soon as you tap the key. Off, it is typed at the prompt for you to finish.")
                }
            }
            .navigationTitle(isNew ? "New Key" : "Edit Key")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        CustomKeyStore.shared.save(draft)
                        dismiss()
                    }
                    .disabled(!canSave)
                }
            }
        }
    }
}

/// A `UITextField` in a Form row with every "smart" transformation off.
/// SwiftUI's `TextField` has no smart-quotes switch, and a shell command
/// with curly quotes (`echo “hi”`) is a different command — the same
/// reason the terminal grid disables these traits for typing.
private struct CommandField: UIViewRepresentable {
    @Binding var text: String
    var placeholder: String

    func makeUIView(context: Context) -> UITextField {
        let field = UITextField()
        field.font = .monospacedSystemFont(
            ofSize: UIFont.preferredFont(forTextStyle: .body).pointSize, weight: .regular)
        field.autocorrectionType = .no
        field.autocapitalizationType = .none
        field.spellCheckingType = .no
        field.smartQuotesType = .no
        field.smartDashesType = .no
        field.smartInsertDeleteType = .no
        field.returnKeyType = .done
        field.addAction(
            UIAction { [unowned field] _ in text = field.text ?? "" },
            for: .editingChanged)
        field.addAction(
            UIAction { [unowned field] _ in field.resignFirstResponder() },
            for: .primaryActionTriggered)
        // Fill the row like a SwiftUI TextField would instead of sizing
        // to the placeholder.
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return field
    }

    func updateUIView(_ field: UITextField, context: Context) {
        if field.text != text {
            field.text = text
        }
        field.placeholder = placeholder
    }
}
