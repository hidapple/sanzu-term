import Foundation
import CryptoKit
import Security

/// A stored SSH key as shown in UI: everything except the private part.
struct SSHKeyInfo: Identifiable, Equatable {
    let id: UUID
    var name: String
    /// "ssh-ed25519 AAAA..." — safe to display, copy, and put on servers.
    var publicKeyOpenSSH: String

    var fingerprint: String {
        guard let candidate = HostKeyCandidate(openSSHString: publicKeyOpenSSH)
        else { return "invalid" }
        return candidate.fingerprint
    }
}

/// Keychain-backed store for the app's SSH private keys.
///
/// Design decisions (2026-08-10, discussed with the user):
/// - Multiple named keys; generation on device is the primary path so the
///   private key never leaves the device. Paste import is secondary.
/// - Private keys are NOT exportable: once stored, only the public key
///   can be read back out of the UI.
/// - Keychain accessibility is WhenUnlockedThisDeviceOnly: device-local
///   (no iCloud sync), available only while unlocked. No per-use biometry
///   in v1 (friction; revisit as a settings candidate).
///
/// Each key is one generic-password item: service = fixed identifier,
/// account = key UUID, value = JSON {name, seed}. The 32-byte seed is the
/// whole ed25519 private key (CryptoKit rawRepresentation).
struct KeyStore {
    private static let service = "com.hidapple.sanzuterm.ssh-keys"

    private struct Record: Codable {
        var name: String
        var seed: Data
        /// nil (pre-existing records) means generated in the app.
        var imported: Bool?
    }

    enum KeyStoreError: Error, CustomStringConvertible {
        case keychain(OSStatus)
        case malformedRecord

        var description: String {
            switch self {
            case .keychain(let status): "keychain error (\(status))"
            case .malformedRecord: "stored key record is malformed"
            }
        }
    }

    // MARK: Queries

    func list() -> [SSHKeyInfo] {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecMatchLimit as String: kSecMatchLimitAll,
            kSecReturnAttributes as String: true,
            kSecReturnData as String: true,
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let items = result as? [[String: Any]] else {
            return []
        }
        return items.compactMap { item in
            guard let account = item[kSecAttrAccount as String] as? String,
                  let id = UUID(uuidString: account),
                  let data = item[kSecValueData as String] as? Data,
                  let record = try? JSONDecoder().decode(Record.self, from: data),
                  let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: record.seed)
            else { return nil }
            return SSHKeyInfo(
                id: id,
                name: record.name,
                publicKeyOpenSSH: Self.openSSHPublicKey(
                    of: key, comment: Self.comment(for: record)))
        }
        .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    func privateKey(id: UUID) -> Curve25519.Signing.PrivateKey? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: id.uuidString,
            kSecReturnData as String: true,
        ]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data,
              let record = try? JSONDecoder().decode(Record.self, from: data)
        else { return nil }
        return try? Curve25519.Signing.PrivateKey(rawRepresentation: record.seed)
    }

    // MARK: Mutations

    /// Generate a fresh ed25519 key on device. The private part goes
    /// straight into the keychain and is never surfaced again.
    func create(name: String) throws -> SSHKeyInfo {
        try store(name: name, key: Curve25519.Signing.PrivateKey(), imported: false)
    }

    /// Import a pasted OpenSSH private key (unencrypted ed25519 only).
    func importKey(name: String, pem: String) throws -> SSHKeyInfo {
        try store(name: name, key: OpenSSHPrivateKey.parseEd25519(pem: pem), imported: true)
    }

    func rename(id: UUID, to name: String) throws {
        guard let record = record(id: id) else { throw KeyStoreError.malformedRecord }
        var renamed = record
        renamed.name = name
        try update(id: id, record: renamed)
    }

    func delete(id: UUID) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: id.uuidString,
        ]
        SecItemDelete(query as CFDictionary)
    }

    private func record(id: UUID) -> Record? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: id.uuidString,
            kSecReturnData as String: true,
        ]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data
        else { return nil }
        return try? JSONDecoder().decode(Record.self, from: data)
    }

    private func store(
        name: String, key: Curve25519.Signing.PrivateKey, imported: Bool
    ) throws -> SSHKeyInfo {
        let id = UUID()
        let record = Record(name: name, seed: key.rawRepresentation, imported: imported)
        let data = try JSONEncoder().encode(record)
        let attributes: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: id.uuidString,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
            kSecValueData as String: data,
        ]
        let status = SecItemAdd(attributes as CFDictionary, nil)
        guard status == errSecSuccess else { throw KeyStoreError.keychain(status) }
        return SSHKeyInfo(
            id: id, name: name,
            publicKeyOpenSSH: Self.openSSHPublicKey(
                of: key, comment: Self.comment(for: record)))
    }

    private func update(id: UUID, record: Record) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: id.uuidString,
        ]
        let data = try JSONEncoder().encode(record)
        let status = SecItemUpdate(
            query as CFDictionary,
            [kSecValueData as String: data] as CFDictionary)
        guard status == errSecSuccess else { throw KeyStoreError.keychain(status) }
    }

    // MARK: Public key derivation

    /// Build the "ssh-ed25519 <base64> <comment>" authorized_keys form:
    /// the base64 payload is the SSH wire format — length-prefixed
    /// "ssh-ed25519" string followed by the length-prefixed 32-byte
    /// public key. The comment is a free-form label ignored by servers
    /// but invaluable for telling keys apart in authorized_keys.
    static func openSSHPublicKey(
        of key: Curve25519.Signing.PrivateKey, comment: String = ""
    ) -> String {
        var blob = Data()
        appendSSHString(&blob, Data("ssh-ed25519".utf8))
        appendSSHString(&blob, key.publicKey.rawRepresentation)
        let base = "ssh-ed25519 " + blob.base64EncodedString()
        let sanitized = comment
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespaces)
        return sanitized.isEmpty ? base : base + " " + sanitized
    }

    /// "iPad Air (Generated by SanzuTerm)" — the key's name plus its
    /// provenance, so multiple app keys stay identifiable server-side.
    private static func comment(for record: Record) -> String {
        record.imported == true
            ? record.name
            : "\(record.name) (Generated by SanzuTerm)"
    }

    private static func appendSSHString(_ data: inout Data, _ value: Data) {
        var length = UInt32(value.count).bigEndian
        withUnsafeBytes(of: &length) { data.append(contentsOf: $0) }
        data.append(value)
    }
}
