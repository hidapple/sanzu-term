import Foundation

/// Starts a session for a saved connection: resolves the secret
/// (Keychain password or private key), names the tab, and connects.
/// Shared by the home screen's connection list and the tab strip's
/// + menu.
@MainActor
enum ConnectionLauncher {
    static func connect(_ connection: SavedConnection, in session: TerminalSessionModel) {
        let store = ConnectionStore()
        let keyStore = KeyStore()
        let auth: SSHConnectionConfig.Auth
        switch connection.auth {
        case .password:
            auth = .password(store.password(for: connection.id) ?? "")
        case .key(let keyID):
            guard let privateKey = keyStore.privateKey(id: keyID) else {
                session.reportError("The key for this connection no longer exists.")
                return
            }
            auth = .ed25519Key(privateKey)
        }
        session.title = connection.displayName
        session.connect(config: SSHConnectionConfig(
            host: connection.host,
            port: connection.port,
            username: connection.username,
            auth: auth,
            cols: TerminalSessionModel.cols,
            rows: TerminalSessionModel.rows))
    }
}
