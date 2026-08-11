import Foundation

/// Locations and helpers for the app's non-secret on-disk state.
///
/// SanzuTerm keeps its plain-JSON stores (saved connections, known hosts)
/// under Application Support/SanzuTerm. Secrets never live here — passwords
/// and private keys go to the Keychain (see `Keychain`).
enum AppSupport {
    /// A file under Application Support/SanzuTerm (the directory is created
    /// lazily on first write).
    static func file(_ name: String) -> URL {
        let base = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base
            .appendingPathComponent("SanzuTerm", isDirectory: true)
            .appendingPathComponent(name)
    }

    /// Atomically write data to `url`, creating the enclosing directory if
    /// needed. Failures are swallowed: these stores degrade to empty rather
    /// than crash if the disk is unavailable.
    static func write(_ data: Data, to url: URL) {
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }
}
