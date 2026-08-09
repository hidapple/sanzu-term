import Foundation
import CryptoKit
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

/// One SSH session running a remote shell on a PTY.
///
/// Owns the NIO event loop; `onOutput`/`onClose` fire on NIO threads, so
/// consumers must hop to their own actor/queue. `send` may be called from
/// any thread.
final class SSHConnection: @unchecked Sendable {
    private let group: MultiThreadedEventLoopGroup
    private let channel: Channel // child session channel carrying shell IO

    private init(group: MultiThreadedEventLoopGroup, channel: Channel) {
        self.group = group
        self.channel = channel
    }

    /// Connect, authenticate, and start a shell on a PTY.
    ///
    /// `validateHostKey` decides whether the server's host key is trusted
    /// (TOFU check + user prompt live in the app layer).
    static func connect(
        config: SSHConnectionConfig,
        validateHostKey: @escaping HostKeyValidator,
        onOutput: @escaping @Sendable ([UInt8]) -> Void,
        onClose: @escaping @Sendable (String?) -> Void
    ) async throws -> SSHConnection {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        do {
            let clientConfig = SSHClientConfiguration(
                userAuthDelegate: SingleShotAuthDelegate(config: config),
                serverAuthDelegate: PromptingHostKeyDelegate(validator: validateHostKey))

            let bootstrap = ClientBootstrap(group: group)
                .channelOption(.socketOption(.so_reuseaddr), value: 1)
                .channelInitializer { channel in
                    channel.pipeline.addHandlers([
                        NIOSSHHandler(
                            role: .client(clientConfig),
                            allocator: channel.allocator,
                            inboundChildChannelInitializer: nil),
                    ])
                }

            let transport = try await bootstrap.connect(
                host: config.host, port: config.port).get()

            let child = try await createShellChannel(
                transport: transport, config: config,
                onOutput: onOutput, onClose: onClose)

            // Transport dying (network drop, server exit) must also report
            // closure; the child channel usually closes first and wins.
            transport.closeFuture.whenComplete { _ in onClose(nil) }

            return SSHConnection(group: group, channel: child)
        } catch {
            try? await group.shutdownGracefully()
            throw error
        }
    }

    private static func createShellChannel(
        transport: Channel,
        config: SSHConnectionConfig,
        onOutput: @escaping @Sendable ([UInt8]) -> Void,
        onClose: @escaping @Sendable (String?) -> Void
    ) async throws -> Channel {
        let handler = try await transport.pipeline
            .handler(type: NIOSSHHandler.self).get()

        let promise = transport.eventLoop.makePromise(of: Channel.self)
        // createChannel is only safe on the transport's event loop.
        transport.eventLoop.execute {
            handler.createChannel(promise) { child, _ in
                child.setOption(ChannelOptions.allowRemoteHalfClosure, value: true)
                    .flatMap {
                        child.pipeline.addHandlers([
                            ShellSessionHandler(
                                config: config, onOutput: onOutput, onClose: onClose)
                        ])
                    }
            }
        }
        return try await promise.futureResult.get()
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

    func disconnect() {
        let group = self.group
        channel.eventLoop.execute { [channel] in
            channel.close(promise: nil)
        }
        Task.detached { try? await group.shutdownGracefully() }
    }
}

/// Child-channel handler: requests PTY + shell on activation, unwraps
/// inbound `SSHChannelData` to raw bytes, reports errors/closure.
private final class ShellSessionHandler: ChannelInboundHandler {
    typealias InboundIn = SSHChannelData

    private let config: SSHConnectionConfig
    private let onOutput: @Sendable ([UInt8]) -> Void
    private let onClose: @Sendable (String?) -> Void
    private var reportedError: String?

    init(
        config: SSHConnectionConfig,
        onOutput: @escaping @Sendable ([UInt8]) -> Void,
        onClose: @escaping @Sendable (String?) -> Void
    ) {
        self.config = config
        self.onOutput = onOutput
        self.onClose = onClose
    }

    func channelActive(context: ChannelHandlerContext) {
        let pty = SSHChannelRequestEvent.PseudoTerminalRequest(
            wantReply: false,
            term: "xterm-256color",
            terminalCharacterWidth: config.cols,
            terminalRowHeight: config.rows,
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

/// Offers the configured credential once, then gives up so a bad password
/// fails fast instead of looping.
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
            nextChallengePromise.succeed(nil)
            return
        }
        offered = true

        let offer: NIOSSHUserAuthenticationOffer.Offer
        switch config.auth {
        case .password(let password):
            guard availableMethods.contains(.password) else {
                nextChallengePromise.succeed(nil)
                return
            }
            offer = .password(.init(password: password))
        case .ed25519Key(let key):
            guard availableMethods.contains(.publicKey) else {
                nextChallengePromise.succeed(nil)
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
