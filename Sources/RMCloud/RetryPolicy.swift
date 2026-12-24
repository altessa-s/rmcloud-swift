// Copyright 2026 ALTESSA SOLUTIONS INC.
// Use of this source code is governed by an MIT-style license that can be
// found in the LICENSE file.

import Foundation

/// The wait between attempts. A separate type so that tests do not really
/// sleep.
public protocol Sleeping: Sendable {
    /// Pause for `duration`, throwing if the task is cancelled meanwhile.
    func sleep(for duration: Duration) async throws
}

/// A sleeper that uses the system clock.
public struct SystemSleeper: Sleeping {
    /// Create a sleeper.
    public init() {}

    /// Sleep for `duration` with `Task.sleep`.
    public func sleep(for duration: Duration) async throws {
        try await Task.sleep(for: duration)
    }
}

/// When to repeat a request and after how long.
public struct RetryPolicy: Sendable {
    /// Attempts in total, the first one included.
    public var maxAttempts: Int
    /// The delay before the second attempt.
    public var baseDelay: Duration
    /// How many times over the delay grows.
    public var multiplier: Double
    /// The delay ceiling: a server that has asked to wait an hour must not
    /// hang syncing — better to return an error and retry on schedule.
    public var maxDelay: Duration
    /// The random spread around the computed delay, as a fraction of it.
    /// The library is read with up to eight concurrent requests: one server
    /// hiccup fails several of them at once, and without a spread they all
    /// come back in a synchronized burst.
    public var jitter: Double

    /// Create a policy; the defaults are the ones the client ships with.
    public init(
        maxAttempts: Int = 3,
        baseDelay: Duration = .milliseconds(300),
        multiplier: Double = 3,
        maxDelay: Duration = .seconds(20),
        jitter: Double = 0.2
    ) {
        self.maxAttempts = maxAttempts
        self.baseDelay = baseDelay
        self.multiplier = multiplier
        self.maxDelay = maxDelay
        self.jitter = jitter
    }

    /// The policy the client uses unless told otherwise.
    public static let `default` = RetryPolicy()

    /// We repeat only what may go through on a second try: the network, 5xx
    /// and an explicit request to wait. A wrong token, a 400 and a broken
    /// schema will not be fixed by repeating.
    public func shouldRetry(_ error: CloudError) -> Bool {
        switch error {
        case .transport, .rateLimited:
            true
        // Missing here is a fact about the platform, not about the attempt.
        case .unsupportedOnThisPlatform:
            false
        case .http(let status, _), .writeRejected(let status, _):
            (500...599).contains(status)
        // A root conflict does get retried, but not here: repeating the same
        // write would point the root at a tree built on a generation that has
        // stopped being current. The writer above re-reads the root and
        // rebuilds before trying again.
        // `missingHash` is ours rather than the server's: asking again with
        // the same nothing would get the same nothing.
        // `noRootYet` is a state and not a failure: repeating the request would
        // get the same truthful 404 until the tablet syncs something.
        // `oversizedResponse` says the answer was not the protocol's at all,
        // which asking again does not mend.
        // `notOnThisPlan` least of all: a subscription does not appear because
        // it was asked twice.
        // `nothingToAsk` is ours as well, and the plainest of them: a request
        // that was never sent has nothing to send again.
        case .notOnThisPlan, .nothingToAsk,
            .notRegistered, .invalidOneTimeCode, .unauthorized,
            .unsupportedSchema, .malformedIndex, .malformedResponse, .hashMismatch,
            .rootConflict, .missingHash, .noRootYet, .accountWithoutTablet,
            .oversizedResponse:
            false
        }
    }

    /// The delay before attempt number `attempt` (numbered from 1). The
    /// server's `Retry-After` outranks our formula — and gets no jitter: the
    /// server named the time itself — but is under the ceiling too. The
    /// arithmetic is the same as `SNRetryPolicy.delay` in SNCloud, and should
    /// stay so.
    ///
    /// `random` is a parameter for the tests' sake: delays with real
    /// randomness in them cannot be compared to exact values.
    public func delay(
        beforeAttempt attempt: Int,
        retryAfter: TimeInterval?,
        random: (ClosedRange<Double>) -> Double = { .random(in: $0) }
    ) -> Duration {
        // Clamped as numbers, before any becomes a `Duration`: the header is
        // the server's to write, and `.seconds(_:)` traps on an infinite, NaN
        // or enormous value instead of saturating. A negative or NaN
        // multiplier or jitter counts as zero for the same reason: a policy is
        // the caller's to build, and nothing it holds may make a delay
        // negative or unrepresentable.
        guard maxDelay > .zero else { return .zero }

        let ceiling = maxDelay.rmSeconds
        func bounded(_ seconds: Double) -> Duration {
            seconds >= ceiling ? maxDelay : .seconds(max(0, seconds))
        }

        // An explicit zero is the server saying "now", and is honoured; only
        // a missing, unreadable or negative value leaves it to the formula.
        if let retryAfter, retryAfter >= 0 {
            return bounded(retryAfter)
        }

        guard baseDelay > .zero else { return .zero }

        let exponent = max(2, attempt) - 2
        let seconds = max(0, min(baseDelay.rmSeconds * pow(max(0, multiplier), Double(exponent)), ceiling))
        let spread = seconds * max(0, jitter)

        // Random sampling requires a finite width even for a caller-supplied policy.
        guard (spread * 2).isFinite else { return bounded(seconds) }

        let delay = seconds + random(-spread...spread)
        return delay.isFinite ? bounded(delay) : maxDelay
    }
}

/// Duration arithmetic for the retry delays.
extension Duration {
    /// Seconds as a number, for delay arithmetic and comparisons in tests.
    /// Internal and prefixed: a public `seconds` on a standard type collides
    /// with the same extension in any other module a client imports, which
    /// is why `SNCloud` spells its own `snSeconds`.
    var rmSeconds: Double {
        Double(components.seconds) + Double(components.attoseconds) / 1e18
    }
}

/// Run an operation with retries according to a policy.
///
/// Returns the result of the first successful attempt; when the attempts run
/// out it throws the last error rather than one of its own: the caller needs
/// the reason, not the fact of exhaustion.
public func withRetry<T>(
    policy: RetryPolicy = .default,
    sleeper: any Sleeping = SystemSleeper(),
    operation: () async throws -> T
) async throws -> T {
    var attempt = 1

    while true {
        do {
            return try await operation()
        } catch let error as CloudError {
            guard attempt < policy.maxAttempts, policy.shouldRetry(error) else { throw error }

            var retryAfter: TimeInterval?
            if case .rateLimited(let interval) = error { retryAfter = interval }

            attempt += 1
            try await sleeper.sleep(for: policy.delay(beforeAttempt: attempt, retryAfter: retryAfter))
        }
    }
}
