// Copyright 2026 ALTESSA SOLUTIONS INC.
// Use of this source code is governed by an MIT-style license that can be
// found in the LICENSE file.

import Foundation
import NIO
import NIOHTTP1
import NIOWebSocket
import Synchronization

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// A separate ephemeral listener per test makes interception independent of URLSession's backend.
final class ScriptedServer: Sendable {
    /// What the server does for one path.
    struct Script: Sendable {
        /// The HTTP status code of the answer.
        var status = 200
        /// Whether the answer is HTTP. When false the chunks are written as raw bytes.
        var isHTTP = true
        /// The URL to redirect to instead of answering.
        var redirectsTo: URL?
        /// Whether the answer declares its content length.
        var declaresLength = true
        /// The pieces of the body, or the fragments of a WebSocket message, sent one after another.
        var chunks: [Data] = []
        /// Whether the request is held without any answer.
        var parks = false
        /// The pause between two pieces of the body.
        var pace: TimeInterval = 0.005
        /// The index of the piece before which the answer stalls until the client stops; it resumes after five seconds.
        var stallsUntilStopped: Int?
        /// The response headers of the answer.
        var headers: [String: String] = [:]
        /// Whether the path accepts a WebSocket upgrade.
        var webSocket = false
        /// How many pings the WebSocket answers with a pong; later pings are ignored. Nil answers all.
        var pongLimit: Int?
    }

    /// What the server knows about one scripted path.
    fileprivate struct Exchange: Sendable {
        /// The script the path follows.
        let script: Script
        /// Whether a request for the path arrived.
        var reached = false
        /// How many pieces of the body were sent.
        var delivered = 0
        /// Whether the client closed its connection.
        var stopped = false
        /// The request headers of the request that arrived.
        var headers: [String: String] = [:]
    }

    /// The state the listener and its handlers share.
    fileprivate final class State: Sendable {
        /// The scripted paths and what happened on them.
        let exchanges = Mutex<[String: Exchange]>([:])
        /// The connections that are open.
        let clients = Mutex<[Channel]>([])
    }

    /// The state shared with the handlers.
    private let state = State()
    /// The event loop group the listener runs on.
    private let group: MultiThreadedEventLoopGroup
    /// The listening channel.
    private let listener: Channel
    /// Whether the server was already stopped.
    private let stopped = Mutex(false)

    /// Starts a listener on an ephemeral loopback port.
    init() throws {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        self.group = group
        let state = self.state

        do {
            listener = try ServerBootstrap(group: group)
                .childChannelInitializer { channel in
                    state.clients.withLock { $0.append(channel) }
                    let http = Handler(state: state)
                    let upgrader = NIOWebSocketServerUpgrader(
                        shouldUpgrade: { channel, head in
                            let accepts = state.exchanges.withLock { exchanges in
                                exchanges[head.uri]?.reached = true
                                exchanges[head.uri]?.headers = Dictionary(
                                    head.headers.map { ($0.name, $0.value) }, uniquingKeysWith: { first, _ in first }
                                )
                                return exchanges[head.uri]?.script.webSocket ?? false
                            }
                            return channel.eventLoop.makeSucceededFuture(accepts ? HTTPHeaders() : nil)
                        },
                        upgradePipelineHandler: { channel, head in
                            let script = state.exchanges.withLock { $0[head.uri]?.script ?? Script() }
                            return channel.pipeline.addHandler(WebSocketPeer(script: script))
                        })
                    // Each connection serves one script. Keep reading even when a parked
                    // response never finishes, so the peer's EOF reaches channelInactive.
                    return channel.pipeline.configureHTTPServerPipeline(
                        withPipeliningAssistance: false,
                        withServerUpgrade: (
                            upgraders: [upgrader],
                            completionHandler: { context in
                                context.pipeline.removeHandler(http, promise: nil)
                            }
                        )
                    ).flatMap { channel.pipeline.addHandler(http) }
                }
                .bind(host: "127.0.0.1", port: 0).wait()
        } catch {
            try? group.syncShutdownGracefully()
            throw error
        }
    }

    /// Closes the listener and every open connection. Calling it again does nothing.
    func stop() {
        guard
            stopped.withLock({ value in

                defer { value = true }

                return !value
            })
        else { return }
        try? listener.close().wait()

        for channel in state.clients.withLock({ $0 }) { try? channel.close().wait() }

        try? group.syncShutdownGracefully()
    }

    deinit { stop() }

    /// Registers a script and returns the URL that follows it. The host spelling picks the origin.
    func expect(_ script: Script, host: String = "sync.invalid") -> URL {
        // Different host spelling gives redirect tests a distinct origin on the same listener.
        let hostname = host == "sync.invalid" ? "127.0.0.1" : "localhost"
        let path = "/sync/v3/files/\(UUID().uuidString)"
        let url = URL.constant("http://\(hostname):\(listener.localAddress?.port ?? 0)\(path)")
        state.exchanges.withLock { $0[path] = Exchange(script: script) }
        return url
    }

    /// Whether a request for the URL arrived.
    func reached(_ url: URL) -> Bool { state.exchanges.withLock { $0[url.path]?.reached ?? false } }
    /// The request headers that arrived for the URL.
    func headers(_ url: URL) -> [String: String] { state.exchanges.withLock { $0[url.path]?.headers ?? [:] } }
    /// How many pieces of the body were sent for the URL.
    func delivered(_ url: URL) -> Int { state.exchanges.withLock { $0[url.path]?.delivered ?? 0 } }
    /// Waits for the client to close its connection to the URL, and reports whether it did.
    func stops(_ url: URL) async -> Bool {
        await until("the client to close its connection") {
            self.state.exchanges.withLock { $0[url.path]?.stopped ?? false }
        }
        return state.exchanges.withLock { $0[url.path]?.stopped ?? false }
    }

    /// An ephemeral session for the test; it reaches the listener through the URLs `expect` returns.
    func session(delegate: (any URLSessionDelegate)? = nil) -> URLSession {
        URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
    }

}

/// Serves a scripted WebSocket: sends the chunks as one fragmented message and answers pings.
///
/// The peer deliberately fragments text and interleaves control frames to exercise reassembly.
/// Mutable ping counts are confined to the channel event loop.
private final class WebSocketPeer: ChannelInboundHandler, @unchecked Sendable {
    /// The frames the peer reads.
    typealias InboundIn = WebSocketFrame
    /// The frames the peer writes.
    typealias OutboundOut = WebSocketFrame
    /// The script the peer follows.
    let script: ScriptedServer.Script
    /// How many pings arrived.
    var pings = 0

    /// Creates a peer that follows `script`.
    init(script: ScriptedServer.Script) { self.script = script }

    /// Sends the scripted chunks as the fragments of one text message when the upgrade completes.
    func handlerAdded(context: ChannelHandlerContext) {
        for (index, chunk) in script.chunks.enumerated() {
            var buffer = context.channel.allocator.buffer(capacity: chunk.count)
            buffer.writeBytes(chunk)
            let frame = WebSocketFrame(
                fin: index == script.chunks.count - 1,
                opcode: index == 0 ? .text : .continuation, data: buffer)
            context.writeAndFlush(wrapOutboundOut(frame), promise: nil)
        }
    }

    /// Answers a ping with a pong while the script allows it, and closes on a close frame.
    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let frame = unwrapInboundIn(data)

        if frame.opcode == .ping {
            pings += 1

            if let limit = script.pongLimit, pings > limit { return }

            context.writeAndFlush(
                wrapOutboundOut(WebSocketFrame(fin: true, opcode: .pong, data: frame.unmaskedData)), promise: nil)
        } else if frame.opcode == .connectionClose {
            context.close(promise: nil)
        }
    }
}

/// Answers an HTTP request by following the script registered for its path.
///
/// Handler state is confined to its channel's event loop, including scheduled writes.
private final class Handler: ChannelInboundHandler, RemovableChannelHandler, @unchecked Sendable {
    /// The request parts the handler reads.
    typealias InboundIn = HTTPServerRequestPart
    /// The response parts the handler writes.
    typealias OutboundOut = HTTPServerResponsePart
    /// The state shared with the server.
    let state: ScriptedServer.State
    /// The path of the request being answered.
    var path: String?

    /// Creates a handler over the shared state.
    init(state: ScriptedServer.State) { self.state = state }

    /// Looks up the script for the request path and answers according to it.
    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        guard case .head(let head) = unwrapInboundIn(data) else { return }

        path = head.uri
        guard
            let script = state.exchanges.withLock({ exchanges -> ScriptedServer.Script? in
                exchanges[head.uri]?.reached = true
                exchanges[head.uri]?.headers = Dictionary(
                    head.headers.map { ($0.name, $0.value) }, uniquingKeysWith: { first, _ in first }
                )
                return exchanges[head.uri]?.script
            })
        else {
            context.close(promise: nil)
            return
        }

        guard !script.parks else { return }

        if !script.isHTTP {
            // Write exactly the scripted bytes, bypassing all HTTP framing.
            var raw = context.channel.allocator.buffer(capacity: script.chunks.reduce(0) { $0 + $1.count })

            for chunk in script.chunks { raw.writeBytes(chunk) }

            let bytes = raw
            let channel = context.channel
            context.pipeline.context(handlerType: HTTPResponseEncoder.self).whenSuccess { encoder in
                encoder.writeAndFlush(NIOAny(bytes)).whenComplete { _ in channel.close(promise: nil) }
            }
            return
        }

        var headers = HTTPHeaders(script.headers.map { ($0.key, $0.value) })
        headers.add(name: "Connection", value: "close")

        if let target = script.redirectsTo {
            headers.add(name: "Location", value: target.absoluteString)
            headers.add(name: "Content-Length", value: "0")
            context.write(
                wrapOutboundOut(.head(.init(version: .http1_1, status: .found, headers: headers))), promise: nil)
            finish(context)
            return
        }

        if script.declaresLength {
            // An explicit length lets scripts exercise replies that close before the promised body arrives.
            if !headers.contains(name: "Content-Length") {
                headers.add(name: "Content-Length", value: String(script.chunks.reduce(0) { $0 + $1.count }))
            }
        } else {
            headers.add(name: "Transfer-Encoding", value: "chunked")
        }

        let responseHead = HTTPResponseHead(
            version: .http1_1, status: .init(statusCode: script.status), headers: headers)
        context.writeAndFlush(wrapOutboundOut(.head(responseHead)), promise: nil)
        write(script, index: 0, context: context)
    }

    /// Writes the piece at `index` and schedules the next one after the script's pace.
    private func write(_ script: ScriptedServer.Script, index: Int, context: ChannelHandlerContext) {
        guard context.channel.isActive else { return }

        if index == script.stallsUntilStopped {
            // A broken cancellation must fail the assertion rather than hang the test indefinitely.
            var resumed = script
            resumed.stallsUntilStopped = nil
            let remaining = resumed
            let boundContext = NIOLoopBound(context, eventLoop: context.eventLoop)
            context.eventLoop.scheduleTask(in: .seconds(5)) {
                self.write(remaining, index: index, context: boundContext.value)
            }
            return
        }

        guard index < script.chunks.count else {
            finish(context)
            return
        }

        var buffer = context.channel.allocator.buffer(capacity: script.chunks[index].count)
        buffer.writeBytes(script.chunks[index])
        context.writeAndFlush(wrapOutboundOut(.body(.byteBuffer(buffer))), promise: nil)

        if let path { state.exchanges.withLock { $0[path]?.delivered += 1 } }

        let boundContext = NIOLoopBound(context, eventLoop: context.eventLoop)
        context.eventLoop.scheduleTask(in: .nanoseconds(Int64(script.pace * 1_000_000_000))) {
            self.write(script, index: index + 1, context: boundContext.value)
        }
    }

    /// Ends the response.
    private func finish(_ context: ChannelHandlerContext) {
        let channel = context.channel
        context.writeAndFlush(wrapOutboundOut(.end(nil))).whenComplete { _ in channel.close(promise: nil) }
    }

    /// Marks the exchange as stopped when the client closes the connection.
    func channelInactive(context: ChannelHandlerContext) {
        if let path { state.exchanges.withLock { $0[path]?.stopped = true } }

        context.fireChannelInactive()
    }
}
