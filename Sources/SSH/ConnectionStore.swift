import Foundation
import Security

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
        if let fileURL {
            self.fileURL = fileURL
        } else {
            let base = FileManager.default.urls(
                for: .applicationSupportDirectory, in: .userDomainMask)[0]
            self.fileURL = base
                .appendingPathComponent("SanzuTerm", isDirectory: true)
                .appendingPathComponent("connections.json")
        }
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
        try? FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: fileURL, options: .atomic)
    }

    // MARK: Passwords (Keychain)

    func password(for id: UUID) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.passwordService,
            kSecAttrAccount as String: id.uuidString,
            kSecReturnData as String: true,
        ]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data
        else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    private func setPassword(_ password: String, for id: UUID) {
        deletePassword(for: id)
        guard !password.isEmpty else { return }
        let attributes: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.passwordService,
            kSecAttrAccount as String: id.uuidString,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
            kSecValueData as String: Data(password.utf8),
        ]
        SecItemAdd(attributes as CFDictionary, nil)
    }

    private func deletePassword(for id: UUID) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.passwordService,
            kSecAttrAccount as String: id.uuidString,
        ]
        SecItemDelete(query as CFDictionary)
    }
}
