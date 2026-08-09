import Foundation
import CryptoKit

/// Minimal parser for OpenSSH private key files ("openssh-key-v1" format,
/// the `-----BEGIN OPENSSH PRIVATE KEY-----` PEM). V1 supports unencrypted
/// ed25519 keys only — enough for dev testing and the most common modern
/// key type. RSA/ECDSA and passphrase-protected keys come later with the
/// real key-management UI.
enum OpenSSHPrivateKey {
    enum ParseError: Error, CustomStringConvertible {
        case notOpenSSHKey
        case encrypted
        case unsupportedKeyType(String)
        case malformed

        var description: String {
            switch self {
            case .notOpenSSHKey: "not an OpenSSH private key"
            case .encrypted: "passphrase-protected keys are not supported yet"
            case .unsupportedKeyType(let t): "unsupported key type: \(t) (only ssh-ed25519)"
            case .malformed: "malformed OpenSSH key data"
            }
        }
    }

    static func parseEd25519(pem: String) throws -> Curve25519.Signing.PrivateKey {
        let lines = pem.split(whereSeparator: \.isNewline).map(String.init)
        guard let begin = lines.firstIndex(where: { $0.contains("BEGIN OPENSSH PRIVATE KEY") }),
              let end = lines.firstIndex(where: { $0.contains("END OPENSSH PRIVATE KEY") }),
              begin < end
        else { throw ParseError.notOpenSSHKey }

        let base64 = lines[(begin + 1)..<end].joined()
        guard let blob = Data(base64Encoded: base64) else { throw ParseError.malformed }

        var reader = Reader(data: blob)
        let magic = "openssh-key-v1\0"
        guard reader.bytes(magic.utf8.count).map({ String(decoding: $0, as: UTF8.self) }) == magic
        else { throw ParseError.notOpenSSHKey }

        guard let cipher = reader.sshString().map(asString),
              let kdf = reader.sshString().map(asString),
              reader.sshString() != nil, // kdf options
              let keyCount = reader.uint32()
        else { throw ParseError.malformed }
        guard cipher == "none", kdf == "none" else { throw ParseError.encrypted }
        guard keyCount == 1,
              reader.sshString() != nil, // public key blob
              let privateBlock = reader.sshString()
        else { throw ParseError.malformed }

        var priv = Reader(data: privateBlock)
        guard let check1 = priv.uint32(), let check2 = priv.uint32(), check1 == check2
        else { throw ParseError.malformed }
        guard let keyType = priv.sshString().map(asString) else { throw ParseError.malformed }
        guard keyType == "ssh-ed25519" else { throw ParseError.unsupportedKeyType(keyType) }
        guard priv.sshString() != nil, // public key (32 bytes)
              let keyPair = priv.sshString(), keyPair.count == 64
        else { throw ParseError.malformed }

        // The 64-byte field is seed || public key; CryptoKit wants the seed.
        return try Curve25519.Signing.PrivateKey(rawRepresentation: keyPair.prefix(32))
    }

    private static func asString(_ data: Data) -> String {
        String(decoding: data, as: UTF8.self)
    }

    /// Cursor over the SSH wire format: big-endian uint32 and
    /// length-prefixed strings (RFC 4251).
    private struct Reader {
        let data: Data
        var offset = 0

        mutating func bytes(_ count: Int) -> Data? {
            guard count >= 0, data.count - offset >= count else { return nil }
            defer { offset += count }
            return data.subdata(in: (data.startIndex + offset)..<(data.startIndex + offset + count))
        }

        mutating func uint32() -> UInt32? {
            bytes(4).map { $0.reduce(0) { ($0 << 8) | UInt32($1) } }
        }

        mutating func sshString() -> Data? {
            uint32().flatMap { bytes(Int($0)) }
        }
    }
}
