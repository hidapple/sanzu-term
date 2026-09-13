import Foundation
import CryptoKit
import NIOConcurrencyHelpers
import NIOCore
import NIOPosix
import NIOSSH

struct SSHConnectionConfig {
    enum Auth {
        case password(String)
        case ed25519Key(Curve25519.Signing.PrivateKey)
    }

    var host: String
    var port: Int = 22
    var username: String
    var auth: Auth
    var cols: Int = 80
    var rows: Int = 24
}

/// Asks the app whether to trust a server host key. Called on a NIO
/// thread during the handshake; the decision callback may be invoked from
/// any thread, later (e.g. after showing UI).
typealias HostKeyValidator = @Sendable (
    HostKeyCandidate, _ decision: @escaping @Sendable (Bool) -> Void
) -> Void

struct HostKeyRejectedError: Error, CustomStringConvertible {
    var description: String { "host key rejected" }
}

/// Connection failures annotated with the phase they occurred in, so an
/// error like "End of file" says whether TCP ever connected and to which
/// resolved address the SSH handshake was talking.
struct SSHConnectError: Error, CustomStringConvertible {
    enum Phase {
        case tcpConnect(host: String, port: Int)
        case sshSession(peer: String)
    }

    var phase: Phase
    var underlying: any Error

    var description: String {
        switch phase {
        case .tcpConnect(let host, let port):
            "TCP connect to \(host):\(port) failed: \(underlying)"
        case .sshSession(let peer):
            "SSH session to \(peer) failed: \(underlying)"
        }
    }
}

/// One authenticated SSH transport (TCP + key exchange + auth), shared by
/// every shell opened on it. A pane holds an `SSHShell`; sibling panes
/// of a split reuse the connection (`openShell`) instead of dialing and
/// authenticating again. The connection tears itself down when its last
/// shell closes — a connection with no shell has no user.
///
/// Owns the NIO event loop; `onOutput`/`onClose` fire on NIO threads, so
/// consumers must hop to their own actor/queue. `send` may be called from
/// any thread.
final class SSHConnection: @unchecked Sendable {
    private let group: MultiThreadedEventLoopGroup
    private let transport: Channel // TCP+SSH transport (child channels hang off it)
    /// Shell channels open (or opening) on this transport. Touched only
    /// on the transport's event loop.
    private var openShells = 0
    private var tornDown = false

    private init(group: MultiThreadedEventLoopGroup, transport: Channel) {
        self.group = group
        self.transport = transport
    }

    /// Connect, authenticate, and start a shell on a PTY. Returns the
    /// shell; its `connection` is the transport to open more shells on.
    ///
    /// `validateHostKey` decides whether the server's host key is trusted
    /// (TOFU check + user prompt live in the app layer).
    static func connect(
        config: SSHConnectionConfig,
        validateHostKey: @escaping HostKeyValidator,
        onOutput: @escaping @Sendable ([UInt8]) -> Void,
        onClose: @escaping @Sendable (String?) -> Void
    ) async throws -> SSHShell {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        do {
            let clientConfig = SSHClientConfiguration(
                userAuthDelegate: SingleShotAuthDelegate(config: config),
                serverAuthDelegate: PromptingHostKeyDelegate(validator: validateHostKey))

            // NIOSSH surfaces failures (bad auth, protocol errors) as
            // pipeline errors and nothing more; without a terminal error
            // handler the error evaporates, the connection stays open, and
            // the "failure" manifests as a hang until the server's
            // LoginGraceTime closes it. Record the first error for
            // reporting and close immediately.
            let firstError = NIOLockedValueBox<(any Error)?>(nil)
            let bootstrap = ClientBootstrap(group: group)
                // Explicit TCP connect deadline (matches NIO's default,
                // stated here so the policy is visible). The app layer
                // adds an overall attempt deadline on top — see the
                // watchdog in TerminalSessionModel.connect.
                .connectTimeout(.seconds(10))
                .channelOption(.socketOption(.so_reuseaddr), value: 1)
                .channelInitializer { channel in
                    channel.pipeline.addHandlers([
                        NIOSSHHandler(
                            role: .client(clientConfig),
                            allocator: channel.allocator,
                            inboundChildChannelInitializer: nil),
                        TransportErrorHandler(firstError: firstError),
                    ])
                }

            let transport: Channel
            do {
                transport = try await bootstrap.connect(
                    host: config.host, port: config.port).get()
            } catch {
                throw SSHConnectError(
                    phase: .tcpConnect(host: config.host, port: config.port),
                    underlying: error)
            }

            let connection = SSHConnection(group: group, transport: transport)
            do {
                return try await connection.openShell(
                    cols: config.cols, rows: config.rows,
                    onOutput: onOutput, onClose: onClose)
            } catch {
                let peer = transport.remoteAddress.map(String.init(describing:)) ?? "unknown peer"
                // The failed open already retired the transport (shell
                // count back to zero). The channel-creation error is
                // usually a generic "channel closed"; the recorded
                // transport error (e.g. auth failure) is the story worth
                // telling.
                throw SSHConnectError(
                    phase: .sshSession(peer: peer),
                    underlying: firstError.withLockedValue { $0 } ?? error)
            }
        } catch {
            // Nothing else owns the group before the first shell exists
            // (tearDown's shutdown, if it ran, tolerates a second call).
            try? await group.shutdownGracefully()
            throw error
        }
    }

    /// Open an interactive shell (PTY + shell request) on this
    /// connection. For a split pane this is the whole story: no TCP
    /// dial, no re-authentication, no host-key prompt. Fails, rather
    /// than hangs, when the server refuses another session (sshd
    /// `MaxSessions`) or the transport is already gone, so the caller
    /// can fall back to a fresh connection.
    func openShell(
        cols: Int, rows: Int,
        onOutput: @escaping @Sendable ([UInt8]) -> Void,
        onClose: @escaping @Sendable (String?) -> Void
    ) async throws -> SSHShell {
        let handler = try await transport.pipeline
            .handler(type: NIOSSHHandler.self).get()

        let promise = transport.eventLoop.makePromise(of: Channel.self)
        // createChannel is only safe on the transport's event loop.
        transport.eventLoop.execute {
            // A shell counts from the moment it is requested until its
            // channel closes (or the request fails), so the transport
            // cannot retire underneath a split that is still opening.
            self.openShells += 1
            handler.createChannel(promise) { child, _ in
                child.setOption(ChannelOptions.allowRemoteHalfClosure, value: true)
                    .flatMap {
                        child.pipeline.addHandlers([
                            ShellSessionHandler(
                                cols: cols, rows: rows,
                                onOutput: onOutput, onClose: onClose)
                        ])
                    }
            }
            promise.futureResult.whenComplete { result in
                switch result {
                case .success(let child):
                    child.closeFuture.whenComplete { _ in self.shellDidClose() }
                case .failure:
                    self.shellDidClose()
                }
            }
        }
        let child = try await promise.futureResult.get()

        // Transport dying (network drop, server exit) must also report
        // closure; the child channel usually closes first and wins.
        transport.closeFuture.whenComplete { _ in onClose(nil) }

        return SSHShell(connection: self, channel: child)
    }

    /// Transport-loop only: the last shell closing retires the transport.
    private func shellDidClose() {
        openShells -= 1
        if openShells == 0 { tearDown() }
    }

    /// Transport-loop only. Idempotent: reached from the shell count and
    /// (defensively) from a failed first open.
    private func tearDown() {
        guard !tornDown else { return }
        tornDown = true
        transport.close(promise: nil)
        let group = self.group
        Task.detached { try? await group.shutdownGracefully() }
    }

    /// Run a command on the server over a fresh exec child channel of the
    /// SAME authenticated connection (no new TCP/auth) and return its
    /// stdout. Used by agent discovery (`ps` polling); the interactive
    /// shell channel is untouched. The timeout closes the child channel,
    /// resolving with whatever arrived.
    func exec(_ command: String, timeout: TimeAmount = .seconds(10)) async throws -> String {
        let handler = try await transport.pipeline
            .handler(type: NIOSSHHandler.self).get()
        let promise = transport.eventLoop.makePromise(of: String.self)
        let childPromise = transport.eventLoop.makePromise(of: Channel.self)
        transport.eventLoop.execute {
            handler.createChannel(childPromise) { child, _ in
                child.setOption(ChannelOptions.allowRemoteHalfClosure, value: true)
                    .flatMap {
                        child.pipeline.addHandlers([
                            ExecCollectorHandler(command: command, promise: promise)
                        ])
                    }
            }
        }
        // Watchdog: a stuck command must not leak the child channel.
        let watchdog = transport.eventLoop.scheduleTask(in: timeout) {
            childPromise.futureResult.whenSuccess { $0.close(promise: nil) }
        }
        childPromise.futureResult.whenFailure { promise.fail($0) }
        defer { watchdog.cancel() }
        return try await promise.futureResult.get()
    }
}

/// One interactive shell — a session child channel with a PTY — on a
/// shared `SSHConnection`. A pane holds exactly one. Closing it closes
/// only this channel (the server hangs up that shell); the connection
/// retires itself once no shell is left on it.
final class SSHShell: @unchecked Sendable {
    let connection: SSHConnection
    private let channel: Channel

    fileprivate init(connection: SSHConnection, channel: Channel) {
        self.connection = connection
        self.channel = channel
    }

    /// Send input bytes (keystrokes) to the remote shell.
    func send(_ bytes: [UInt8]) {
        let channel = self.channel
        channel.eventLoop.execute {
            var buffer = channel.allocator.buffer(capacity: bytes.count)
            buffer.writeBytes(bytes)
            channel.writeAndFlush(
                SSHChannelData(type: .channel, data: .byteBuffer(buffer)),
                promise: nil)
        }
    }

    func send(_ text: String) {
        send(Array(text.utf8))
    }

    /// Tell the remote PTY the terminal grid changed size (the server
    /// delivers SIGWINCH so full-screen programs re-layout).
    func resize(cols: Int, rows: Int) {
        let channel = self.channel
        channel.eventLoop.execute {
            let event = SSHChannelRequestEvent.WindowChangeRequest(
                terminalCharacterWidth: cols,
                terminalRowHeight: rows,
                terminalPixelWidth: 0,
                terminalPixelHeight: 0)
            channel.triggerUserOutboundEvent(event, promise: nil)
        }
    }

    func close() {
        channel.eventLoop.execute { [channel] in
            channel.close(promise: nil)
        }
    }
}

/// Exec child-channel handler: requests command execution on activation,
/// accumulates stdout, and resolves the promise exactly once when the
/// channel goes inactive (commands end with EOF + close).
private final class ExecCollectorHandler: ChannelInboundHandler {
    typealias InboundIn = SSHChannelData

    private let command: String
    private let promise: EventLoopPromise<String>
    private var collected: [UInt8] = []
    private var resolved = false

    init(command: String, promise: EventLoopPromise<String>) {
        self.command = command
        self.promise = promise
    }

    func channelActive(context: ChannelHandlerContext) {
        let exec = SSHChannelRequestEvent.ExecRequest(command: command, wantReply: false)
        context.triggerUserOutboundEvent(exec, promise: nil)
        context.fireChannelActive()
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let channelData = unwrapInboundIn(data)
        guard channelData.type == .channel,
              case .byteBuffer(var buffer) = channelData.data,
              let bytes = buffer.readBytes(length: buffer.readableBytes)
        else { return }
        collected.append(contentsOf: bytes)
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        if !resolved {
            resolved = true
            promise.fail(error)
        }
        context.close(promise: nil)
    }

    func channelInactive(context: ChannelHandlerContext) {
        if !resolved {
            resolved = true
            promise.succeed(String(decoding: collected, as: UTF8.self))
        }
        context.fireChannelInactive()
    }
}

/// Terminal (in the pipeline sense) error handler for the SSH transport
/// channel: records the first error and closes the connection. Must sit
/// after NIOSSHHandler so fireErrorCaught reaches it.
private final class TransportErrorHandler: ChannelInboundHandler {
    typealias InboundIn = Any

    private let firstError: NIOLockedValueBox<(any Error)?>

    init(firstError: NIOLockedValueBox<(any Error)?>) {
        self.firstError = firstError
    }

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        firstError.withLockedValue { if $0 == nil { $0 = error } }
        context.close(promise: nil)
    }
}

/// Child-channel handler: requests PTY + shell on activation, unwraps
/// inbound `SSHChannelData` to raw bytes, reports errors/closure.
private final class ShellSessionHandler: ChannelInboundHandler {
    typealias InboundIn = SSHChannelData

    private let cols: Int
    private let rows: Int
    private let onOutput: @Sendable ([UInt8]) -> Void
    private let onClose: @Sendable (String?) -> Void
    private var reportedError: String?

    init(
        cols: Int, rows: Int,
        onOutput: @escaping @Sendable ([UInt8]) -> Void,
        onClose: @escaping @Sendable (String?) -> Void
    ) {
        self.cols = cols
        self.rows = rows
        self.onOutput = onOutput
        self.onClose = onClose
    }

    func channelActive(context: ChannelHandlerContext) {
        let pty = SSHChannelRequestEvent.PseudoTerminalRequest(
            wantReply: false,
            term: "xterm-256color",
            terminalCharacterWidth: cols,
            terminalRowHeight: rows,
            terminalPixelWidth: 0,
            terminalPixelHeight: 0,
            terminalModes: SSHTerminalModes([:]))
        let shell = SSHChannelRequestEvent.ShellRequest(wantReply: false)
        context.triggerUserOutboundEvent(pty, promise: nil)
        context.triggerUserOutboundEvent(shell, promise: nil)
        context.fireChannelActive()
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let channelData = unwrapInboundIn(data)
        // .stdErr only occurs without a PTY; with one, everything is .channel.
        guard case .byteBuffer(var buffer) = channelData.data,
              let bytes = buffer.readBytes(length: buffer.readableBytes)
        else { return }
        onOutput(bytes)
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        reportedError = String(describing: error)
        context.close(promise: nil)
    }

    func channelInactive(context: ChannelHandlerContext) {
        onClose(reportedError)
        context.fireChannelInactive()
    }
}

struct AuthenticationFailedError: Error, CustomStringConvertible {
    var reason: String
    var description: String { "authentication failed: \(reason)" }
}

/// Offers the configured credential once, then gives up so a bad password
/// fails fast instead of looping.
///
/// When no offer can be made the promise must be FAILED — succeeding it
/// with nil deadlocks NIOSSH 0.15.0 (nothing is sent, the state machine's
/// no-more-methods path is never taken) and the connection hangs until
/// the server's LoginGraceTime kills it.
private final class SingleShotAuthDelegate: NIOSSHClientUserAuthenticationDelegate {
    private let config: SSHConnectionConfig
    private var offered = false

    init(config: SSHConnectionConfig) {
        self.config = config
    }

    func nextAuthenticationType(
        availableMethods: NIOSSHAvailableUserAuthenticationMethods,
        nextChallengePromise: EventLoopPromise<NIOSSHUserAuthenticationOffer?>
    ) {
        guard !offered else {
            nextChallengePromise.fail(AuthenticationFailedError(
                reason: "the server rejected the credentials"))
            return
        }
        offered = true

        let offer: NIOSSHUserAuthenticationOffer.Offer
        switch config.auth {
        case .password(let password):
            guard availableMethods.contains(.password) else {
                nextChallengePromise.fail(AuthenticationFailedError(
                    reason: "the server does not accept password authentication"
                        + " (try public key authentication)"))
                return
            }
            offer = .password(.init(password: password))
        case .ed25519Key(let key):
            guard availableMethods.contains(.publicKey) else {
                nextChallengePromise.fail(AuthenticationFailedError(
                    reason: "the server does not accept public key authentication"))
                return
            }
            offer = .privateKey(.init(privateKey: NIOSSHPrivateKey(ed25519Key: key)))
        }
        nextChallengePromise.succeed(.init(
            username: config.username, serviceName: "", offer: offer))
    }
}

/// Bridges NIOSSH's host key check to the app-level validator: serialize
/// the key, hand it to the app, and complete the handshake promise with
/// the (possibly much later, user-driven) decision.
private final class PromptingHostKeyDelegate: NIOSSHClientServerAuthenticationDelegate {
    private let validator: HostKeyValidator

    init(validator: @escaping HostKeyValidator) {
        self.validator = validator
    }

    func validateHostKey(
        hostKey: NIOSSHPublicKey,
        validationCompletePromise: EventLoopPromise<Void>
    ) {
        guard let candidate = HostKeyCandidate(
            openSSHString: String(openSSHPublicKey: hostKey))
        else {
            validationCompletePromise.fail(HostKeyRejectedError())
            return
        }
        validator(candidate) { trusted in
            if trusted {
                validationCompletePromise.succeed(())
            } else {
                validationCompletePromise.fail(HostKeyRejectedError())
            }
        }
    }
}
