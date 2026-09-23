import Foundation
import Observation

/// A user-defined key on the keyboard bar (home › Custom Keys, or the
/// bar's own + key).
/// Tapping it types `text` into the focused pane, followed by Enter
/// when `sendsEnter` is on — the "commands I type ten times a day"
/// slot that a software keyboard makes painful.
struct CustomKey: Codable, Identifiable, Equatable {
    var id = UUID()
    /// Caption on the key; empty shows `text` itself.
    var label = ""
    /// What the key types, verbatim.
    var text = ""
    /// Run it (Enter) or leave it at the prompt to finish by hand.
    var sendsEnter = true

    /// Bytes the key sends. Enter is CR: a PTY expects it that way (LF
    /// would arrive as Ctrl+J), the same translation `paste` applies.
    var sequence: String { sendsEnter ? text + "\r" : text }

    var caption: String { label.isEmpty ? text : label }
}

/// What the key bar asks of the UI that hosts it: the + key, and the
/// long-press menu on a custom key. UIKit reports; SwiftUI presents the
/// editor or writes the store.
enum CustomKeyAction {
    case add
    case edit(CustomKey)
    case delete(CustomKey)
}

/// Persistence plus the live list for custom keys: JSON in Application
/// Support (the ConnectionStore pattern) mirrored in an observable
/// array. One shared instance is the single source of truth for the
/// editor and every key bar on screen, so a key saved from the bar's
/// editor sheet appears on the bar behind it in the same frame.
@MainActor
@Observable
final class CustomKeyStore {
    static let shared = CustomKeyStore()

    private(set) var keys: [CustomKey]

    @ObservationIgnored private let fileURL: URL

    init(fileURL: URL? = nil) {
        let url = fileURL ?? AppSupport.file("custom-keys.json")
        self.fileURL = url
        if let data = try? Data(contentsOf: url),
           let keys = try? JSONDecoder().decode([CustomKey].self, from: data) {
            self.keys = keys
        } else {
            self.keys = []
        }
    }

    /// Upsert by id.
    func save(_ key: CustomKey) {
        if let index = keys.firstIndex(where: { $0.id == key.id }) {
            keys[index] = key
        } else {
            keys.append(key)
        }
        write()
    }

    func delete(id: UUID) {
        keys.removeAll { $0.id == id }
        write()
    }

    /// List reorder in `onMove` terms; the bar shows keys in list order.
    func move(fromOffsets source: IndexSet, toOffset destination: Int) {
        keys.move(fromOffsets: source, toOffset: destination)
        write()
    }

    private func write() {
        guard let data = try? JSONEncoder().encode(keys) else { return }
        AppSupport.write(data, to: fileURL)
    }
}
