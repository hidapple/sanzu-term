import Foundation
import Observation

/// Glue between one SSH connection and one terminal engine: remote output
/// feeds the engine and refreshes the snapshot; user input goes out over
/// SSH. Lives on the main actor — SSH callbacks hop here via Task.
@MainActor
@Observable
final class TerminalSessionModel {
    enum State: Equatable {
        case disconnected
        case connecting
        case connected
        case failed(String)
    }

    private(set) var state: State = .disconnected
    private(set) var snapshot: TerminalSnapshot?

    @ObservationIgnored private var engine: TerminalEngine?
    @ObservationIgnored private var connection: SSHConnection?

    static let cols = 80
    static let rows = 24

    func connect(config: SSHConnectionConfig) {
        guard state != .connecting, state != .connected else { return }
        guard let engine = TerminalEngine(
            cols: UInt16(Self.cols), rows: UInt16(Self.rows))
        else {
            state = .failed("terminal engine init failed")
            return
        }
        // Query responses (DA1, DSR, …) must round-trip to the remote shell
        // or it stalls waiting; fires synchronously inside feed, so the
        // connection is always set by the time responses can occur.
        engine.onResponse = { [weak self] bytes in
            self?.connection?.send(bytes)
        }
        self.engine = engine
        snapshot = engine.snapshot()
        state = .connecting

        Task {
            do {
                let connection = try await SSHConnection.connect(
                    config: config,
                    onOutput: { [weak self] bytes in
                        Task { @MainActor in self?.didReceive(bytes) }
                    },
                    onClose: { [weak self] error in
                        Task { @MainActor in self?.didClose(error) }
                    })
                self.connection = connection
                self.state = .connected
            } catch {
                self.state = .failed(String(describing: error))
                self.engine = nil
            }
        }
    }

    func send(_ text: String) {
        connection?.send(text)
    }

    func disconnect() {
        connection?.disconnect()
        connection = nil
        // State settles via didClose.
    }

    private func didReceive(_ bytes: [UInt8]) {
        guard let engine else { return }
        engine.feed(bytes)
        snapshot = engine.snapshot()
    }

    private func didClose(_ error: String?) {
        guard state == .connected || state == .connecting else { return }
        connection = nil
        if let error {
            state = .failed(error)
        } else {
            state = .disconnected
        }
    }
}
