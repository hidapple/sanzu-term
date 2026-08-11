import Foundation

/// A saved connection. Everything here is non-secret metadata — the
/// password (if any) lives in the Keychain keyed by this connection's id,
/// and key auth references a KeyStore key by id.
struct SavedConnection: Codable, Identifiable, Equatable {
    enum AuthRef: Codable, Equatable {
        case password
        case key(UUID)
    }

    var id = UUID()
    var name = ""
    var host: String
    var port = 22
    var username: String
    var auth = AuthRef.password

    var displayName: String {
        name.isEmpty ? "\(username)@\(host)" : name
    }
}

/// Persistence for saved connections: metadata as JSON in Application
/// Support (same pattern as KnownHostsStore), passwords as individual
/// Keychain items (device-only, readable while unlocked).
struct ConnectionStore {
    private static let passwordService = "com.hidapple.sanzuterm.passwords"

    private let fileURL: URL

    init(fileURL: URL? = nil) {
        self.fileURL = fileURL ?? AppSupport.file("connections.json")
    }

    func list() -> [SavedConnection] {
        guard let data = try? Data(contentsOf: fileURL),
              let connections = try? JSONDecoder().decode([SavedConnection].self, from: data)
        else { return [] }
        return connections
    }

    /// Upsert. `password` nil leaves any stored password untouched
    /// (used when editing without re-entering it); non-nil replaces it.
    func save(_ connection: SavedConnection, password: String?) {
        var connections = list()
        if let index = connections.firstIndex(where: { $0.id == connection.id }) {
            connections[index] = connection
        } else {
            connections.append(connection)
        }
        write(connections)
        if let password {
            setPassword(password, for: connection.id)
        }
    }

    func delete(id: UUID) {
        write(list().filter { $0.id != id })
        deletePassword(for: id)
    }

    private func write(_ connections: [SavedConnection]) {
        guard let data = try? JSONEncoder().encode(connections) else { return }
        AppSupport.write(data, to: fileURL)
    }

    // MARK: Passwords (Keychain)

    func password(for id: UUID) -> String? {
        guard let data = Keychain.read(service: Self.passwordService, account: id.uuidString)
        else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    private func setPassword(_ password: String, for id: UUID) {
        guard !password.isEmpty else {
            deletePassword(for: id)
            return
        }
        Keychain.write(
            service: Self.passwordService, account: id.uuidString,
            data: Data(password.utf8))
    }

    private func deletePassword(for id: UUID) {
        Keychain.delete(service: Self.passwordService, account: id.uuidString)
    }
}
