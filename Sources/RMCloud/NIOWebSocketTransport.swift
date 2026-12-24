// Copyright 2026 ALTESSA SOLUTIONS INC.
// Use of this source code is governed by an MIT-style license that can be
// found in the LICENSE file.

#if os(Linux)
    import Foundation
    #if canImport(FoundationNetworking)
        import FoundationNetworking
    #endif
    import NIO
    import NIOHTTP1
    import NIOWebSocket
    import NIOSSL
    import Synchronization

    /// The public connector keeps its historical name; only its platform backend changes.
    struct NIOWebSocketConnector: WebSocketConnecting {
        /// How long the upgrade handshake may take.
        var handshakeTimeout: TimeAmount = .seconds(30)
        /// How long a ping may wait for its pong.
        var pingTimeout: TimeAmount = .seconds(10)

        /// The shared event loop group.
        ///
        /// Connections share one bounded I/O thread rather than allocating a thread on every reconnect.
        private static let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)

        /// Open a web socket to the request's URL, completing the upgrade handshake before returning.
        func connect(to request: URLRequest) async throws -> any WebSocketReceiving {
            guard let url = request.url, let host = url.host,
                let scheme = url.scheme, ["ws", "wss"].contains(scheme)
            else {
                throw URLError(.badURL)
            }

            let tls = scheme == "wss"
            // Cleartext only where there is no wire to listen on: the service this
            // package talks to is `wss`, and a `ws` URL reaching a real host would
            // carry the socket token in the open. Loopback is allowed because the
            // tests have no certificate to present.
            let loopback = host == "127.0.0.1" || host == "::1" || host == "localhost"

            guard tls || loopback else { throw URLError(.secureConnectionFailed) }

            let port = url.port ?? (tls ? 443 : 80)
            let loop = Self.group.next()
            let ready = loop.makePromise(of: Void.self)
            let handshake = UpgradeResponse(request: request, ready: ready)
            let frames = Frames(pingTimeout: pingTimeout)
            let cancellation = ConnectionCancellation()
            return try await withTaskCancellationHandler {
                do {
                    try Task.checkCancellation()
                    let channel = try await ClientBootstrap(group: loop)
                        .connectTimeout(.seconds(30))
                        .channelInitializer { channel in
                            cancellation.install(channel)
                            return channel.eventLoop.makeCompletedFuture {
                                if tls {
                                    try channel.pipeline.syncOperations.addHandler(
                                        Self.makeTLSHandler(host: host, port: port))
                                }

                                try channel.pipeline.syncOperations.addHTTPClientHandlers(
                                    withClientUpgrade: (
                                        upgraders: [Self.makeUpgrader(frames: frames, handshake: handshake)],
                                        completionHandler: { _ in }
                                    )
                                )
                                try channel.pipeline.syncOperations.addHandler(handshake)
                            }
                        }
                        .connect(host: host, port: port).get()
                    let timeout = loop.scheduleTask(in: handshakeTimeout) {
                        handshake.fail(URLError(.timedOut))
                        channel.close(promise: nil)
                    }

                    defer { timeout.cancel() }

                    try await ready.futureResult.get()
                    try Task.checkCancellation()
                    let socket = Socket(channel: channel, frames: frames)
                    // Like the system backend, connect proves the peer answers before returning.
                    try await socket.ping()
                    return socket
                } catch {
                    loop.execute { handshake.fail(error) }
                    cancellation.cancel()
                    throw Self.connectionFailure(error)
                }
            } onCancel: {
                cancellation.cancel()
            }
        }

        /// The TLS handler for a `wss` connection to `host` on `port`, with
        /// the system's trust roots.
        ///
        /// An IP literal cannot appear in SNI, so none is sent for one; NIOSSL
        /// then verifies the peer's address against the certificate instead.
        private static func makeTLSHandler(host: String, port: Int) throws -> NIOSSLClientHandler {
            let context = try NIOSSLContext(configuration: .makeClientConfiguration())
            let serverName = (try? SocketAddress(ipAddress: host, port: port)) == nil ? host : nil
            return try NIOSSLClientHandler(context: context, serverHostname: serverName)
        }

        /// The upgrader that turns the HTTP connection into a web socket: a
        /// fresh random key, frames capped at `URLSessionWebSocket.frameLimit`,
        /// and, once the server agrees, `frames` put in the pipeline and
        /// `handshake` taken out of it and told the upgrade succeeded.
        private static func makeUpgrader(frames: Frames, handshake: UpgradeResponse) -> NIOWebSocketClientUpgrader {
            let key = Data((0..<16).map { _ in UInt8.random(in: .min ... .max) }).base64EncodedString()
            return NIOWebSocketClientUpgrader(
                requestKey: key,
                maxFrameSize: URLSessionWebSocket.frameLimit,
                automaticErrorHandling: true
            ) { channel, _ in
                channel.pipeline.addHandler(frames).flatMap {
                    channel.pipeline.removeHandler(handshake)
                }.map { handshake.succeed() }
            }
        }

        /// The error `connect` throws for `error`, in the names this
        /// package's callers know.
        ///
        /// A cancelled task always gets `CancellationError`, whatever the wire
        /// said meanwhile. A `URLError` is named as a transport failure. A
        /// `CloudError` is already named by the handshake — an HTTP refusal
        /// carries its status, which the caller acts on — and passes as it is.
        /// Anything else, a refused socket or a failed TLS handshake, becomes
        /// `CloudError.transport`: every caller knows one name for "the wire
        /// did not carry it".
        private static func connectionFailure(_ error: any Error) -> any Error {
            if Task.isCancelled { return CancellationError() }

            if let error = error as? URLError { return transportFailure(error) }

            if error is CloudError || error is CancellationError { return error }

            return CloudError.transport(code: (error as NSError).code)
        }
    }

    /// Lets a cancelled task close a channel that is still being opened.
    private final class ConnectionCancellation: Sendable {
        /// Whether cancellation was requested, and the channel once it exists.
        private let state = Mutex<(cancelled: Bool, channel: Channel?)>((false, nil))
        /// Remember the channel, closing it at once if cancellation came first.
        func install(_ channel: Channel) {
            let cancelled = state.withLock { value in
                value.channel = channel
                return value.cancelled
            }

            if cancelled { channel.close(promise: nil) }
        }
        /// Mark the connection cancelled and close the channel if there is one.
        func cancel() {
            let channel = state.withLock { value in
                value.cancelled = true
                return value.channel
            }
            channel?.close(promise: nil)
        }
    }

    /// The receiving end of an open NIO connection.
    private struct Socket: WebSocketReceiving {
        /// The underlying channel.
        let channel: Channel
        /// The handler that queues incoming frames.
        let frames: Frames

        /// Wait for the next frame, closing the channel if the task is cancelled.
        func receive() async throws -> NotificationFrame {
            try await withTaskCancellationHandler {
                let promise = channel.eventLoop.makePromise(of: NotificationFrame.self)
                channel.eventLoop.execute { frames.receive(promise) }
                return try await promise.futureResult.get()
            } onCancel: {
                cancel()
            }
        }

        /// Send a ping and wait for the matching pong.
        func ping() async throws {
            try await withTaskCancellationHandler {
                let promise = channel.eventLoop.makePromise(of: Void.self)
                channel.eventLoop.execute { frames.ping(promise, channel: channel) }
                try await promise.futureResult.get()
            } onCancel: {
                cancel()
            }
        }

        /// Close the channel.
        func cancel() { channel.close(promise: nil) }
    }

    /// Completes the HTTP upgrade by checking the server's response.
    ///
    /// NIO invokes handlers on one event loop; all mutable fields stay on that loop.
    private final class UpgradeResponse: ChannelInboundHandler, RemovableChannelHandler, @unchecked Sendable {
        /// The type read from the channel.
        typealias InboundIn = HTTPClientResponsePart
        /// The type written to the channel.
        typealias OutboundOut = HTTPClientRequestPart
        /// The upgrade request.
        let request: URLRequest
        /// Completed when the upgrade succeeds or fails.
        let ready: EventLoopPromise<Void>
        /// Whether the promise has been completed.
        var finished = false

        /// Create a handler for `request` that completes `ready`.
        init(request: URLRequest, ready: EventLoopPromise<Void>) {
            self.request = request
            self.ready = ready
        }

        /// Complete the promise successfully, once.
        func succeed() {
            guard !finished else { return }

            finished = true
            ready.succeed(())
        }

        /// Complete the promise with `error`, once.
        func fail(_ error: any Error) {
            guard !finished else { return }

            finished = true
            ready.fail(error)
        }

        /// Send the upgrade request as soon as the channel is active.
        func channelActive(context: ChannelHandlerContext) {
            guard let url = request.url, let host = url.host else {
                fail(URLError(.badURL))
                context.close(promise: nil)
                return
            }

            var headers = HTTPHeaders((request.allHTTPHeaderFields ?? [:]).map { ($0.key, $0.value) })
            let hostname = host.contains(":") ? "[\(host)]" : host
            headers.replaceOrAdd(name: "Host", value: url.port.map { "\(hostname):\($0)" } ?? hostname)
            // NIO's upgrader supplies Connection, Upgrade, the random key and version 13.
            let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
            let path = components?.percentEncodedPath ?? ""
            let uri = (path.isEmpty ? "/" : path) + (components?.percentEncodedQuery.map { "?" + $0 } ?? "")
            context.write(
                wrapOutboundOut(.head(.init(version: .http1_1, method: .GET, uri: uri, headers: headers))), promise: nil
            )
            context.writeAndFlush(wrapOutboundOut(.end(nil)), promise: nil)
            context.fireChannelActive()
        }

        /// Check the response head and finish the upgrade or fail with the matching error.
        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            if case .head(let head) = unwrapInboundIn(data) {
                let response = request.url.flatMap {
                    HTTPURLResponse(
                        url: $0, statusCode: Int(head.status.code), httpVersion: "HTTP/1.1",
                        headerFields: Dictionary(
                            head.headers.map { ($0.name, $0.value) }, uniquingKeysWith: { first, _ in first }))
                }
                fail(URLSessionWebSocket.refusal(URLError(.badServerResponse), response: response))
                context.close(promise: nil)
            }
        }

        /// Fail the upgrade and close the channel.
        func errorCaught(context: ChannelHandlerContext, error: any Error) {
            fail(error)
            context.close(promise: nil)
        }

        /// Fail the upgrade because the connection dropped.
        func channelInactive(context: ChannelHandlerContext) {
            fail(URLError(.networkConnectionLost))
            context.fireChannelInactive()
        }
    }

    /// Reads web socket frames, answers control frames and hands data frames to readers.
    ///
    /// Socket methods enqueue work on this handler's event loop before accessing its state.
    private final class Frames: ChannelInboundHandler, @unchecked Sendable {
        /// The type read from the channel.
        typealias InboundIn = WebSocketFrame
        /// The type written to the channel.
        typealias OutboundOut = WebSocketFrame
        /// How long a ping may wait for its pong.
        let pingTimeout: TimeAmount

        /// Create a handler with the given ping timeout.
        init(pingTimeout: TimeAmount) { self.pingTimeout = pingTimeout }

        /// Frames received and not yet read.
        var queued: [NotificationFrame] = []
        /// The total size of the queued frames.
        var queuedBytes = 0
        /// Callers waiting for a frame.
        var readers: [EventLoopPromise<NotificationFrame>] = []
        /// Pings in flight, keyed by payload, with the timeout that fails each.
        var pings: [String: (EventLoopPromise<Void>, Scheduled<Void>)] = [:]
        /// The error that ended the connection, if any.
        var failure: (any Error)?
        /// The opcode of the fragmented message being assembled.
        var fragmentedOpcode: WebSocketOpcode?
        /// The payload assembled so far from fragments.
        var fragments = Data()

        /// Give the caller the next queued frame, or park it until one arrives.
        func receive(_ promise: EventLoopPromise<NotificationFrame>) {
            if !queued.isEmpty {
                let frame = queued.removeFirst()
                queuedBytes -= frame.byteCount
                promise.succeed(frame)
            } else if let failure {
                promise.fail(failure)
            } else {
                readers.append(promise)
            }
        }

        /// Send a ping and complete `promise` when the matching pong arrives or the timeout passes.
        func ping(_ promise: EventLoopPromise<Void>, channel: Channel) {
            if let failure {
                promise.fail(failure)
                return
            }

            guard channel.isActive else {
                promise.fail(URLError(.networkConnectionLost))
                return
            }

            let key = UUID().uuidString
            let timeout = channel.eventLoop.scheduleTask(in: pingTimeout) {
                self.fail(URLError(.timedOut))
                channel.close(promise: nil)
            }
            pings[key] = (promise, timeout)
            var payload = channel.allocator.buffer(capacity: key.utf8.count)
            payload.writeString(key)
            channel.writeAndFlush(WebSocketFrame(fin: true, opcode: .ping, maskKey: .random(), data: payload))
                .whenFailure { error in
                    self.fail(error)
                    channel.close(promise: nil)
                }
        }

        /// Handle one incoming frame: control frames, fragments and complete messages.
        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            let frame = unwrapInboundIn(data)
            var payload = frame.unmaskedData

            guard Self.isWellFormed(frame, payload: payload) else {
                reject(context)
                return
            }

            switch frame.opcode {
            case .pong:
                settlePing(payload.readString(length: payload.readableBytes))
            case .ping:
                context.writeAndFlush(
                    wrapOutboundOut(WebSocketFrame(fin: true, opcode: .pong, maskKey: .random(), data: payload)),
                    promise: nil)
            case .connectionClose:
                answerClose(context, payload: payload)
            case .text, .binary, .continuation:
                switch assemble(frame, payload: payload) {
                case .incomplete:
                    break
                case .complete(let message):
                    deliver(message, context: context)
                case .invalid:
                    reject(context)
                }
            default: reject(context)
            }
        }

        /// Whether `frame` keeps the rules this client depends on before its
        /// opcode is looked at: unmasked, no reserved bits (no extensions were
        /// negotiated), and, for a control frame, final and at most 125 bytes.
        private static func isWellFormed(_ frame: WebSocketFrame, payload: ByteBuffer) -> Bool {
            guard frame.maskKey == nil, !frame.rsv1, !frame.rsv2, !frame.rsv3 else { return false }

            guard [.ping, .pong, .connectionClose].contains(frame.opcode) else { return true }

            return frame.fin && payload.readableBytes <= 125
        }

        /// Complete the ping whose payload was `key`, if one is waiting; a
        /// pong nobody asked for is ignored.
        private func settlePing(_ key: String?) {
            guard let key, let (promise, timer) = pings.removeValue(forKey: key) else { return }

            timer.cancel()
            promise.succeed(())
        }

        /// The server is closing: fail every waiter, echo the close frame with
        /// its `payload`, and close the channel once the echo has gone.
        private func answerClose(_ context: ChannelHandlerContext, payload: ByteBuffer) {
            fail(URLError(.networkConnectionLost))
            let channel = context.channel
            let reply = WebSocketFrame(fin: true, opcode: .connectionClose, maskKey: .random(), data: payload)
            context.writeAndFlush(wrapOutboundOut(reply)).whenComplete { _ in
                channel.close(promise: nil)
            }
        }

        /// What one data frame did to the message being put together.
        private enum Assembly {
            /// More fragments are to come.
            case incomplete
            /// The final fragment arrived and this is the whole message.
            case complete(NotificationFrame)
            /// The frame broke the protocol and the connection must end.
            case invalid
        }

        /// Add a text, binary or continuation frame to the message being
        /// assembled and say whether it is now whole.
        ///
        /// A new message may not start inside another, a continuation needs one
        /// to continue, the whole may not pass `URLSessionWebSocket.frameLimit`,
        /// and a text message must be UTF-8.
        private func assemble(_ frame: WebSocketFrame, payload: ByteBuffer) -> Assembly {
            if frame.opcode != .continuation {
                guard fragmentedOpcode == nil else { return .invalid }

                fragmentedOpcode = frame.opcode
            } else if fragmentedOpcode == nil {
                return .invalid
            }

            guard fragments.count + payload.readableBytes <= URLSessionWebSocket.frameLimit else { return .invalid }

            fragments.append(contentsOf: payload.readableBytesView)

            guard frame.fin else { return .incomplete }

            let message: NotificationFrame

            if fragmentedOpcode == .text {
                guard let text = String(data: fragments, encoding: .utf8) else { return .invalid }

                message = .text(text)
            } else {
                message = .binary(fragments)
            }

            fragments = Data()
            fragmentedOpcode = nil
            return .complete(message)
        }

        /// Hand a whole message to the first waiting reader, or queue it
        /// while the queue stays within 1024 messages and
        /// `URLSessionWebSocket.frameLimit` bytes; past that the connection is
        /// rejected, since a peer must not allocate unbounded memory while the
        /// consumer is busy.
        private func deliver(_ message: NotificationFrame, context: ChannelHandlerContext) {
            if !readers.isEmpty {
                readers.removeFirst().succeed(message)
                return
            }

            guard queued.count < 1024, queuedBytes + message.byteCount <= URLSessionWebSocket.frameLimit else {
                reject(context)
                return
            }

            queued.append(message)
            queuedBytes += message.byteCount
        }

        /// End the connection with `error`, failing every waiting caller and pending ping.
        func fail(_ error: any Error) {
            guard failure == nil else { return }

            failure = error

            for reader in readers { reader.fail(error) }

            readers.removeAll()

            for (promise, timer) in pings.values {
                timer.cancel()
                promise.fail(error)
            }

            pings.removeAll()
        }

        /// Fail with a bad-server-response error and close the channel.
        private func reject(_ context: ChannelHandlerContext) {
            fail(URLError(.badServerResponse))
            context.close(promise: nil)
        }

        /// Fail the connection and close the channel.
        func errorCaught(context: ChannelHandlerContext, error: any Error) {
            fail(error)
            context.close(promise: nil)
        }

        /// Fail the connection because it dropped.
        func channelInactive(context: ChannelHandlerContext) {
            fail(URLError(.networkConnectionLost))
            context.fireChannelInactive()
        }
    }
#endif
