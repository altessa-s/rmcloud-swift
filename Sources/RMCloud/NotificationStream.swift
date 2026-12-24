// Copyright 2026 ALTESSA SOLUTIONS INC.
// Use of this source code is governed by an MIT-style license that can be
// found in the LICENSE file.

import Foundation
import RedactLog

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// The cloud's push channel: a websocket that carries "SyncComplete" when
/// another client finishes writing the root — the `broadcast` flag of the
/// root PUT feeds exactly this stream. Verified live: the sync host accepts
/// the connection with a Bearer user token. Which host that is comes from
/// `EndpointResolver` — discovery publishes one under `notifications`, and on
/// this account it was the sync host itself, which is also what is used when
/// the published name cannot be trusted.
///
/// The stream accelerates the poller, it does not replace it: any frame
/// means "something changed in the account" and wakes an immediate check,
/// while polling stays as the fallback for the stretches when the socket is
/// down. Frames are deliberately not trusted for their contents — the poller
/// re-reads the root anyway, so a spurious wake costs one cheap request.
public actor NotificationStream {
    /// The reconnecting loop and everything it needs.
    private let listener: Listener
    /// The running connection task, `nil` until `start()` is called.
    private var connection: Task<Void, Never>?

    /// Create a stream; nothing connects until `start()`.
    public init(
        // Pinned to production by default, which is what naming no host has
        // always meant here: a stream built without one goes where the
        // shipped configuration says and looks no further.
        resolver: EndpointResolver = .pinned(to: .production),
        tokens: TokenProvider,
        sockets: any WebSocketConnecting = URLSessionWebSocket(),
        sleeper: any Sleeping = SystemSleeper(),
        pingInterval: Duration = .seconds(30),
        onSignal: @escaping @Sendable (NotificationSignal) -> Void
    ) {
        self.init(
            resolver: resolver, tokens: tokens, sockets: sockets, sleeper: sleeper,
            pingSleeper: SystemSleeper(), pingInterval: pingInterval, onSignal: onSignal
        )
    }

    /// Create a stream whose keepalive waits on `pingSleeper` rather than the
    /// system clock — for a test that counts pings by releasing each wait
    /// itself instead of outliving an interval.
    init(
        resolver: EndpointResolver = .pinned(to: .production),
        tokens: TokenProvider,
        sockets: any WebSocketConnecting,
        sleeper: any Sleeping,
        pingSleeper: any Sleeping,
        pingInterval: Duration,
        onSignal: @escaping @Sendable (NotificationSignal) -> Void
    ) {
        self.listener = Listener(
            resolver: resolver, tokens: tokens, sockets: sockets, sleeper: sleeper,
            pingSleeper: pingSleeper, onSignal: onSignal, pingInterval: pingInterval
        )
    }

    deinit { connection?.cancel() }

    /// Begin listening, once. Further calls do nothing.
    public func start() {
        guard connection == nil else { return }

        // The listening task must not keep the stream that owns it alive.
        connection = Task { [listener] in await listener.run() }
    }

    /// Wait for the current run to release its socket before a restart.
    public func stop() async {
        guard let running = connection else { return }

        running.cancel()
        await running.value

        if connection == running { connection = nil }
    }
}

/// State and logic of the reconnecting listener, kept apart from the actor that owns the task.
private struct Listener: Sendable {
    /// Finds the notifications host.
    let resolver: EndpointResolver
    /// Supplies tokens for the handshake.
    let tokens: TokenProvider
    /// Opens the notifications socket for each connection attempt.
    let sockets: any WebSocketConnecting
    /// Waits between reconnection attempts.
    let sleeper: any Sleeping
    /// Waits out `pingInterval` between keepalive pings: the system clock,
    /// except in a test that releases each wait itself.
    let pingSleeper: any Sleeping
    /// Receives each signal read from the socket.
    let onSignal: @Sendable (NotificationSignal) -> Void

    /// Reconnect pauses: starts small, doubles to a ceiling. A dropped
    /// socket is routine — sleep, network changes — not an error.
    private static let reconnectBase: Duration = .seconds(1)
    /// The longest pause between reconnection attempts.
    private static let reconnectCeiling: Duration = .seconds(60)

    /// How long the socket may stay silent before it is asked whether it is
    /// still there.
    ///
    /// Under the minute an idle connection is commonly given by the things
    /// between here and the service — a NAT table, a proxy — because the point
    /// is to speak before one of them decides nobody is using this. It is not
    /// the service's number: nothing in the protocol states one.
    let pingInterval: Duration

    /// Connect, listen and reconnect with growing pauses until the task is cancelled.
    func run() async {
        var failures = 0

        while !Task.isCancelled {
            // Which token this attempt went out with. A 401 has to name it:
            // by the time a refusal is back the provider may hold a newer
            // token, bought by whoever was refused a moment earlier.
            var sent: String?
            do {
                let token = try await tokens.userToken()
                sent = token
                let opened = try await connect(using: token)

                defer { opened.cancel() }

                // The handshake can finish after the stop that cancelled us —
                // it is a round trip, and cancelling only asks. A stream
                // nobody is listening to must not announce itself.
                guard !Task.isCancelled else { break }

                failures = 0
                Log.cloud.info("notification socket connected")
                onSignal(.connected)
                // Which device the service will call us in a frame it sends
                // because of our own writing. Read off the token that opened
                // this socket rather than out of the store: it is the claim the
                // service itself associates with what this client does, and it
                // costs no request — the token is in hand either way.
                // Closing the socket releases a receive already parked in the transport.
                try await withTaskCancellationHandler {
                    try await listen(to: opened, ownDevice: TokenProvider.device(fromUserToken: token))
                } onCancel: {
                    opened.cancel()
                }
            } catch {
                guard !Task.isCancelled else { break }

                // A 401 means the user token aged out mid-connection: refuse
                // the one that was sent, so the next attempt fetches a fresh
                // one and nothing newer is thrown away with it.
                if isUnauthorized(error), let sent {
                    await tokens.invalidateUserToken(sent)
                }

                // Nothing to reconnect to: this platform has no socket at all.
                // The caller hears it once through `onSignal` and the task ends.
                if case .unsupportedOnThisPlatform = error as? CloudError {
                    onSignal(.dropped(error))
                    return
                }

                Log.cloud.debug(
                    "notification socket dropped: \(String(describing: error), .public)"
                )
                onSignal(.dropped(error))
            }

            failures += 1
            let backoff = min(
                Self.reconnectBase * (1 << min(failures, 6)),
                Self.reconnectCeiling
            )
            try? await sleeper.sleep(for: backoff)
        }
    }

    /// Open a socket authenticated with `token`.
    private func connect(using token: String) async throws -> any WebSocketReceiving {
        let endpoint = await resolver.notificationsHost()

        guard var address = URLComponents(url: endpoint, resolvingAgainstBaseURL: false) else {
            throw URLError(.badURL)
        }

        // The resolver shares the sync service's HTTP origin with the socket.
        switch address.scheme?.lowercased() {
        case "http": address.scheme = "ws"
        case "https": address.scheme = "wss"
        default: break
        }

        guard let url = address.url else { throw URLError(.badURL) }

        var request = ProtocolRequest.to(url)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        return try await sockets.connect(to: request)
    }

    /// Read frames from `socket` and report signals, ignoring events from `ownDevice`.
    private func listen(to socket: any WebSocketReceiving, ownDevice: String?) async throws {
        // The keepalive runs beside the reading rather than between two frames.
        // The channel goes quiet for hours at a time, and reading is the one
        // thing that cannot tell a live socket from one that something in the
        // middle dropped without telling either end.
        let keepingAlive = Task { await keepAlive(socket) }

        defer { keepingAlive.cancel() }

        while !Task.isCancelled {
            let frame = try await socket.receive()

            guard !Task.isCancelled else { return }

            guard let event = NotificationEvent(frame: frame, ownDevice: ownDevice) else {
                Log.cloud.debug("notification event: unparsed")
                onSignal(.unreadableFrame(frame))
                continue
            }

            Log.cloud.debug("notification event: \(event.event ?? "unnamed", .public)")
            onSignal(.event(event))
        }
    }

    /// Ping while the channel is silent, and end the turn when a ping is not
    /// answered.
    ///
    /// Two things at once, and neither is available any other way. Speaking
    /// keeps the path open: the connection is idle by design — receive-only,
    /// with nothing to say for hours — and idle is what a NAT table or a proxy
    /// collects. And a ping that fails is the only news there is: a connection
    /// thrown away in the middle looks, to the reader, exactly like a quiet
    /// one, so without this push simply stops and the library goes back to
    /// being polled on its interval, late but not wrong.
    ///
    /// `pingSleeper` rather than `sleeper`. That one is the retry backoff's,
    /// faked to return at once, and a keepalive on it would ping in a loop as
    /// fast as the socket could answer. A test that wants this reach either
    /// names a short interval and waits for it, or hands in a sleeper of its
    /// own and lets each wait end when it chooses.
    private func keepAlive(_ socket: any WebSocketReceiving) async {
        while !Task.isCancelled {
            do {
                try await pingSleeper.sleep(for: pingInterval)
                try await socket.ping()
            } catch is CancellationError {
                return
            } catch {
                Log.cloud.debug(
                    "notification socket did not answer a ping: \(String(describing: error), .public)"
                )
                // Closing is what ends the turn: the read is parked and is no
                // cancellation point, so this is the same door `stop()` uses.
                socket.cancel()
                return
            }
        }
    }

    /// Whether the socket was refused for the token rather than for anything
    /// else.
    ///
    /// A question the transport now answers, and it is the only one that can:
    /// the handshake's status lives on the task's response, and every failed
    /// upgrade — 401, 403, 500, a proxy's page — reaches this far as the same
    /// `-1011`. Deciding by that code alone meant a good token was thrown away
    /// on every reconnect while the service was merely unwell, and buying a
    /// new one each time is how the recovery earned itself a 429.
    private func isUnauthorized(_ error: any Error) -> Bool {
        if case CloudError.unauthorized = error { return true }

        return false
    }
}
