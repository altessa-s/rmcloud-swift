// Copyright 2026 ALTESSA SOLUTIONS INC.
// Use of this source code is governed by an MIT-style license that can be
// found in the LICENSE file.

import Foundation
import Synchronization
import Testing

@testable import RMCloud

// The socket nobody speaks on.
//
// The channel is receive-only and can be silent for hours, and until now the
// only thing ever written to it was the ping that forces the handshake. A
// connection dropped in the middle — a NAT table, a proxy, a sleeping laptop's
// network — looks to a reader exactly like a quiet one: the read never returns
// and never fails, so push stops and only the poller's interval covers it. A
// keepalive is both halves of the answer: it keeps the path open, and it is the
// one thing that fails when the path is gone.
//
// These run against the doubles rather than the wire, and the interval is
// named in milliseconds so that "every so often" is something a test can
// outlive.

/// Builds a notification stream over `sockets` with a stored device token and
/// a long-lived user token, a recording sleeper and the given ping interval.
private func stream(
    over sockets: any WebSocketConnecting,
    every interval: Duration,
    onSignal: @escaping @Sendable (NotificationSignal) -> Void = { _ in }
) throws -> NotificationStream {
    let secrets = InMemorySecrets()
    try secrets.save("device", as: .deviceToken)
    try secrets.save(liveToken(), as: .userToken)
    return NotificationStream(
        tokens: TokenProvider(transport: ScriptedTransport([]), secrets: secrets),
        sockets: sockets,
        sleeper: RecordingSleeper(),
        pingInterval: interval,
        onSignal: onSignal
    )
}

/// Holds a socket open that sends no frames and expects at least two pings,
/// which shows the keepalive repeats instead of stopping after the first.
@Test("A silent socket is pinged while it is held open")
func aSilentSocketIsKeptAlive() async throws {
    // No frames at all: the socket parks, which is exactly the state this
    // exists for — hours of nothing, and no way to tell it from a dead line.
    let sockets = ScriptedSockets([.success([])])
    let live = try stream(over: sockets, every: .milliseconds(10))

    await live.start()
    await until("the socket to be pinged more than once") {
        (sockets.sockets.first?.pingCount ?? 0) >= 2
    }
    await live.stop()

    let socket = try #require(sockets.sockets.first)
    #expect(socket.pingCount >= 2, "the keepalive stopped after the first ping")
}

/// Fails the first socket's ping and expects that socket to be closed, a
/// second socket to be opened, and its frame to be delivered after a second
/// "connected" signal. An unanswered ping is the only news a reader gets about
/// a thrown-away connection, so the socket has to come down and reconnect.
@Test("A ping that goes unanswered takes the socket down and brings a new one up")
func anUnansweredPingReconnects() async throws {
    let frame = NotificationFrame.text(#"{"message":{"attributes":{"event":"SyncComplete"}}}"#)
    let sockets = ScriptedSockets(
        [
            .success([]),  // parks — and its keepalive is not answered
            .success([frame]),  // the connection that replaces it
        ],
        failingPingOn: [1]
    )
    let seen = SignalLog()
    let live = try stream(over: sockets, every: .milliseconds(10)) { seen.record($0) }

    await live.start()
    await until("the frame from the second socket") { seen.all.contains("SyncComplete") }
    await live.stop()

    #expect(sockets.attempts == 2, "the dead socket was held rather than replaced")
    let first = try #require(sockets.sockets.first)
    #expect(first.isClosed, "the socket that failed its ping was left open")
    #expect(seen.all.filter { $0 == "connected" }.count == 2)
}

/// A sleeper for the keepalive whose waits end only when the test says so,
/// and which reports a wait ended by cancellation. With it a test counts
/// pings by the waits it releases rather than by how long it slept.
private final class HeldSleeper: Sleeping {
    /// What the sleeper has seen, under one lock.
    private struct State {
        /// Releases granted that no wait has used yet.
        var permits = 0
        /// The waits parked now, by the number each was given on arrival.
        var parked: [Int: CheckedContinuation<Void, any Error>] = [:]
        /// How many waits have begun, which also numbers the next one.
        var started = 0
        /// How many waits ended because their task was cancelled.
        var cancelled = 0
    }

    /// The sleeper's state.
    private let state = Mutex(State())

    /// How many waits have ended by cancellation.
    var cancellations: Int { state.withLock { $0.cancelled } }

    /// How many waits the keepalive has begun, parked or not. Two means it
    /// has pinged once and come back for the next interval.
    var waitsBegun: Int { state.withLock { $0.started } }

    /// Park until `release()` lets this wait through, or throw
    /// `CancellationError` when the task is cancelled first. `duration` is
    /// ignored: the test decides when the interval has passed.
    func sleep(for duration: Duration) async throws {
        let id = state.withLock { value in
            defer { value.started += 1 }

            return value.started
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                let verdict = state.withLock { value -> Bool? in
                    // Checked under the lock the handler takes too, so a
                    // cancellation that came first is seen here.
                    if Task.isCancelled {
                        value.cancelled += 1
                        return false
                    }

                    if value.permits > 0 {
                        value.permits -= 1
                        return true
                    }

                    value.parked[id] = continuation
                    return nil
                }

                switch verdict {
                case true?: continuation.resume()
                case false?: continuation.resume(throwing: CancellationError())
                case nil: break
                }
            }
        } onCancel: {
            let parked = state.withLock { value -> CheckedContinuation<Void, any Error>? in
                guard let parked = value.parked.removeValue(forKey: id) else { return nil }

                value.cancelled += 1
                return parked
            }
            parked?.resume(throwing: CancellationError())
        }
    }

    /// Let one wait through: the oldest parked one, or the next to arrive.
    func release() {
        let waiter = state.withLock { value -> CheckedContinuation<Void, any Error>? in
            guard let first = value.parked.keys.min() else {
                value.permits += 1
                return nil
            }

            return value.parked.removeValue(forKey: first)
        }
        waiter?.resume()
    }
}

/// Lets the keepalive through exactly one interval, waits until it has come
/// back for the second, stops the stream, and expects that second wait to
/// end by cancellation. The keepalive is a task of its own and must not
/// outlive the stream. The cancelled wait is the real check: the loop leaves
/// on it, so no later ping can happen. The ping count only confirms that no
/// extra interval slipped through before the stop. No clock is involved.
@Test("A stopped stream stops pinging")
func aStoppedStreamStopsPinging() async throws {
    let sockets = ScriptedSockets([.success([])])
    let pings = HeldSleeper()
    let secrets = InMemorySecrets()
    try secrets.save("device", as: .deviceToken)
    try secrets.save(liveToken(), as: .userToken)
    let live = NotificationStream(
        tokens: TokenProvider(transport: ScriptedTransport([]), secrets: secrets),
        sockets: sockets,
        sleeper: RecordingSleeper(),
        pingSleeper: pings,
        pingInterval: .seconds(30),
        onSignal: { _ in }
    )

    await live.start()
    pings.release()
    await until("the keepalive to come back for its second wait") { pings.waitsBegun >= 2 }
    await live.stop()
    await until("the keepalive's next wait to be cancelled") { pings.cancellations >= 1 }

    let socket = try #require(sockets.sockets.first)
    #expect(socket.pingCount == 1, "the keepalive outlived the stream it belonged to")
}

/// Drops the last reference to a started stream and expects the stream to
/// deallocate and its socket to be closed within a second.
@Test("Releasing a listening stream closes its socket")
func releasingStreamClosesSocket() async throws {
    let sockets = ScriptedSockets([.success([])])
    var live: NotificationStream? = try stream(over: sockets, every: .milliseconds(10))
    let owner = { [weak live] in live }
    await live?.start()
    await until("the reader to park") { (sockets.sockets.first?.pingCount ?? 0) >= 1 }

    live = nil
    #expect(owner() == nil)
    await until("the socket to close", within: 1) { sockets.sockets.first?.isClosed == true }
    await owner()?.stop()
}

/// Starts a stream against an `https` or `http` host and expects the socket
/// request URL to use `wss` or `ws` with the notifications path.
@Test("The stream hands the connector a WebSocket request", arguments: [("https", "wss"), ("http", "ws")])
func streamUsesSocketScheme(scheme: String, expected: String) async throws {
    let host = URL.constant("\(scheme)://localhost:8080")
    let sockets = ScriptedSockets([.success([])])
    let tokens = TokenProvider(secrets: InMemorySecrets([.userToken: liveToken()]))
    let live = NotificationStream(
        resolver: .pinned(to: CloudEndpoints(authHost: host, syncHost: host)),
        tokens: tokens, sockets: sockets, onSignal: { _ in })
    await live.start()
    await until("the socket request") { sockets.attempts == 1 }
    await live.stop()
    #expect(
        sockets.urls.withLock { $0.first?.absoluteString } == "\(expected)://localhost:8080/notifications/ws/json/1")
}
