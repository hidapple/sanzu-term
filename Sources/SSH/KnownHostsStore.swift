import Foundation
import CryptoKit

/// A server host key as presented during the SSH handshake, in a form
/// suitable for fingerprinting and persistence.
struct HostKeyCandidate: Sendable, Equatable {
    /// Algorithm identifier, e.g. "ssh-ed25519".
    var keyType: String
    /// The raw public key blob (SSH wire format).
    var keyBlob: Data

    /// OpenSSH-style fingerprint: SHA256 of the key blob, base64 without
    /// padding — matches `ssh-keygen -lf` output for easy comparison.
    var fingerprint: String {
        let digest = SHA256.hash(data: keyBlob)
        let base64 = Data(digest).base64EncodedString()
        return "SHA256:" + base64.trimmingCharacters(in: CharacterSet(charactersIn: "="))
    }

    /// Parse the "algorithm-id base64-key" form produced by
    /// `String(openSSHPublicKey:)`.
    init?(openSSHString: String) {
        let parts = openSSHString.split(separator: " ")
        guard parts.count >= 2, let blob = Data(base64Encoded: String(parts[1]))
        else { return nil }
        self.keyType = String(parts[0])
        self.keyBlob = blob
    }
}

/// Persistent trust store for the trust-on-first-use (TOFU) model, the
/// same idea as OpenSSH's ~/.ssh/known_hosts: remember the key seen on
/// first connect, then require it to match forever after.
///
/// Host keys are public information, so a plain JSON file in Application
/// Support is appropriate (OpenSSH likewise uses a plain file).
struct KnownHostsStore {
    struct Entry: Codable, Equatable {
        var keyType: String
        var keyBlob: Data
    }

    private let fileURL: URL

    init(fileURL: URL? = nil) {
        if let fileURL {
            self.fileURL = fileURL
        } else {
            let base = FileManager.default.urls(
                for: .applicationSupportDirectory, in: .userDomainMask)[0]
            self.fileURL = base
                .appendingPathComponent("SanzuTerm", isDirectory: true)
                .appendingPathComponent("known_hosts.json")
        }
    }

    private func hostKey(_ host: String, _ port: Int) -> String {
        "\(host):\(port)"
    }

    private func load() -> [String: Entry] {
        guard let data = try? Data(contentsOf: fileURL),
              let entries = try? JSONDecoder().decode([String: Entry].self, from: data)
        else { return [:] }
        return entries
    }

    func lookup(host: String, port: Int) -> Entry? {
        load()[hostKey(host, port)]
    }

    /// A trusted host as shown in the management UI.
    struct KnownHost: Identifiable {
        var host: String
        var port: Int
        var entry: Entry

        var id: String { "\(host):\(port)" }
        var fingerprint: String { KnownHostsStore.fingerprint(of: entry) }
    }

    /// All recorded hosts (for the settings management screen).
    func listAll() -> [KnownHost] {
        load().compactMap { key, entry in
            // Keys are "host:port"; split on the LAST colon so IPv6-ish
            // hosts containing colons survive.
            guard let separator = key.lastIndex(of: ":"),
                  let port = Int(key[key.index(after: separator)...])
            else { return nil }
            return KnownHost(host: String(key[..<separator]), port: port, entry: entry)
        }
        .sorted { $0.id < $1.id }
    }

    /// Forget a host's key — the ssh-keygen -R equivalent. The next
    /// connection to it prompts as first-time again.
    func remove(host: String, port: Int) {
        var entries = load()
        entries.removeValue(forKey: hostKey(host, port))
        guard let data = try? JSONEncoder().encode(entries) else { return }
        try? data.write(to: fileURL, options: .atomic)
    }

    func store(_ candidate: HostKeyCandidate, host: String, port: Int) {
        var entries = load()
        entries[hostKey(host, port)] = Entry(
            keyType: candidate.keyType, keyBlob: candidate.keyBlob)
        guard let data = try? JSONEncoder().encode(entries) else { return }
        try? FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true)
        try? data.write(to: fileURL, options: .atomic)
    }

    /// The stored entry's fingerprint, for mismatch warnings.
    static func fingerprint(of entry: Entry) -> String {
        HostKeyCandidate(keyType: entry.keyType, keyBlob: entry.keyBlob).fingerprint
    }
}

extension HostKeyCandidate {
    init(keyType: String, keyBlob: Data) {
        self.keyType = keyType
        self.keyBlob = keyBlob
    }

    func matches(_ entry: KnownHostsStore.Entry) -> Bool {
        keyType == entry.keyType && keyBlob == entry.keyBlob
    }
}
