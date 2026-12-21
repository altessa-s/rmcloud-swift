// Copyright 2026 ALTESSA SOLUTIONS INC.
// Use of this source code is governed by an MIT-style license that can be
// found in the LICENSE file.

import Foundation
import Testing

@testable import RMCloud

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

// What a redirect is allowed to carry.
//
// `URLSession` follows one on its own, and until now this package let it: all
// three delegates handed the request back exactly as it came, saying in as many
// words that they decided nothing. What travels on such a hop is the
// `Authorization` header — the user token — and a blob request is answered by
// storage, which is entitled to point at a signed URL on somebody else's host.
// The token is the one thing that must not go there.
//
// Two halves, as elsewhere: the rule, which is pure and can be asked every
// question; and the wiring, which needs a live session and a server, and which
// is the only way to know the rule is reached at all.

// MARK: - The rule

/// The authorization value the test requests carry.
private let token = "Bearer a-user-token"

/// The request that results from following a redirect from one URL to
/// another, or `nil` when the rule refuses the hop.
private func hop(from: String, to: String) -> URLRequest? {
    var request = URLRequest(url: URL.constant(to))
    request.setValue(token, forHTTPHeaderField: "Authorization")
    return Redirects.following(request, from: URL.constant(from))
}

/// Whether the request still carries the authorization token. A refused hop
/// (`nil`) carries nothing.
private func carriesToken(_ request: URLRequest?) -> Bool {
    request?.value(forHTTPHeaderField: "Authorization") == token
}

/// Follows redirects within one origin, including an explicit default port
/// and a different spelling of scheme and host, and expects the token to be
/// kept.
@Test("A redirect that stays on the origin keeps the token")
func aRedirectInsideTheOriginKeepsTheToken() {
    #expect(
        carriesToken(
            hop(
                from: "https://eu.tectonic.remarkable.com/sync/v3/files/abc",
                to: "https://eu.tectonic.remarkable.com/storage/abc"
            )
        )
    )
    // The port the scheme implies is the port it is on: an answer that spells
    // out 443 has not moved anywhere.
    #expect(
        carriesToken(hop(from: "https://sync.host/a", to: "https://sync.host:443/b"))
    )
    // Neither the scheme nor the host is case-sensitive, and a redirect that
    // only changes their spelling is not a redirect elsewhere.
    #expect(carriesToken(hop(from: "https://Sync.Host/a", to: "HTTPS://sync.host/b")))
}

/// Follows redirects between `ws`, `wss`, `http` and `https` URLs and expects
/// the token kept only when scheme equivalence, default port and host all
/// match the handshake origin. Checked both for `following` and for
/// `followed` from the original request.
@Test(
    "WebSocket redirects retain authorization only within the handshake origin",
    arguments: [
        ("wss://sync.host", "wss://sync.host:443", true),
        ("ws://sync.host", "ws://sync.host:80", true),
        ("wss://sync.host", "https://sync.host", true),
        ("http://sync.host:80", "ws://sync.host", true),
        ("wss://sync.host:8443", "https://sync.host:8443", true),
        ("wss://sync.host", "http://sync.host:443", false),
        ("ws://sync.host", "https://sync.host:80", false),
        ("wss://sync.host", "https://sync.host:8443", false),
        ("wss://sync.host", "https://other.host", false),
    ])
func webSocketRedirectAuthorization(from: String, to: String, expected: Bool) {
    let original = authorized(URL.constant(from))
    let redirect = URLRequest(url: URL.constant(to))

    #expect(carriesToken(hop(from: from, to: to)) == expected)
    #expect(carriesToken(Redirects.followed(redirect, from: original.url, startedAt: original)) == expected)
}

/// Follows a redirect off the origin and then a second one within the new
/// host, and expects neither to carry the token. A hop inside the original
/// origin must still carry it. The second hop must be judged against the
/// task's origin and not against the hop before it.
@Test("A second hop elsewhere is not handed the token back")
func aSecondHopElsewhereDoesNotGetTheTokenBack() {
    let started = authorized(
        URL.constant("https://eu.tectonic.remarkable.com/sync/v3/files/abc")
    )
    // Hop 1 leaves the origin, and the loading system hands its request over
    // with no header — which is what a delegate actually sees.
    let first = Redirects.followed(
        URLRequest(url: URL.constant("https://storage.invalid/signed/one")),
        from: URL.constant("https://eu.tectonic.remarkable.com/sync/v3/files/abc"),
        startedAt: started
    )
    #expect(!carriesToken(first))

    // Hop 2 stays on the host hop 1 was sent to: same-origin with the hop
    // before it, and nowhere near the task's. Read against `previous` this is
    // ours, and the storage host is handed a reMarkable credential.
    let second = Redirects.followed(
        URLRequest(url: URL.constant("https://storage.invalid/signed/two")),
        from: URL.constant("https://storage.invalid/signed/one"),
        startedAt: started
    )
    #expect(!carriesToken(second), "a hop inside the storage host got the user token back")

    // The other half, through the same wiring: a hop inside our own origin is
    // the same conversation and still gets the token back.
    let inside = Redirects.followed(
        URLRequest(url: URL.constant("https://eu.tectonic.remarkable.com/storage/abc")),
        from: URL.constant("https://eu.tectonic.remarkable.com/sync/v3/files/abc"),
        startedAt: started
    )
    #expect(carriesToken(inside))
}

/// Follows redirects to a storage host, to plain HTTP on the same host, to
/// another port and to another host, and expects the token dropped each time.
@Test("A redirect that leaves the origin does not carry the token")
func aRedirectOffTheOriginDropsTheToken() {
    // The case this exists for: storage answers with a signed URL of its own,
    // on a host that is not reMarkable's.
    #expect(
        !carriesToken(
            hop(
                from: "https://eu.tectonic.remarkable.com/sync/v3/files/abc",
                to: "https://storage.googleapis.com/signed/abc?X-Goog-Signature=…"
            )
        )
    )
    // A hop down to plain HTTP is off the origin as surely as one to another
    // host, and it is the one that puts the token on the wire in the clear.
    #expect(!carriesToken(hop(from: "https://sync.host/a", to: "http://sync.host/b")))
    #expect(!carriesToken(hop(from: "https://sync.host/a", to: "https://sync.host:8443/b")))
    // A sibling under the same domain is still another host. Nothing in the
    // rule is about who owns the name.
    #expect(!carriesToken(hop(from: "https://sync.host/a", to: "https://other.host/b")))
}

/// Follows a redirect whose source URL is nil and expects the token dropped.
@Test("A hop from nowhere identifiable does not carry the token")
func aHopFromAnUnknownOriginDropsTheToken() {
    var request = URLRequest(url: URL(string: "https://sync.host/b")!)
    request.setValue(token, forHTTPHeaderField: "Authorization")
    #expect(!carriesToken(Redirects.following(request, from: nil)))
}

/// Follows a redirect for a request that has no Authorization header and
/// expects the request returned with the same URL and still no header.
@Test("A redirect carrying no token is handed on untouched")
func aRedirectWithoutATokenIsUntouched() throws {
    let request = URLRequest(url: URL(string: "https://storage.host/b")!)
    let following = try #require(Redirects.following(request, from: URL(string: "https://sync.host/a")!))
    #expect(following.value(forHTTPHeaderField: "Authorization") == nil)
    #expect(following.url == request.url)
}

/// Follows a hop from HTTPS to plain HTTP, and from WSS to WS, on the same
/// host and on another one, with and without a token, and expects every one
/// refused: stripping the header would still put the rest of the request on
/// the wire in the clear.
@Test(
    "A redirect from HTTPS to plain HTTP is refused",
    arguments: [
        ("https://sync.host/a", "http://sync.host/b"),
        ("https://sync.host/a", "http://storage.invalid/b"),
        ("wss://sync.host/notifications", "ws://sync.host/notifications"),
        ("wss://sync.host/notifications", "http://sync.host/notifications"),
    ])
func aDowngradeIsRefused(from: String, to: String) {
    #expect(hop(from: from, to: to) == nil)
    #expect(Redirects.following(URLRequest(url: URL.constant(to)), from: URL.constant(from)) == nil)
}

/// Follows a 307 that keeps a POST, a PUT or a DELETE, once off the origin and once
/// inside it, and expects the cross-origin ones refused — the body would go
/// with them — while the same-origin ones and a cross-origin GET are still
/// followed.
@Test("A cross-origin redirect of a request with a body is refused")
func aCrossOriginPostIsRefused() throws {
    for method in ["POST", "PUT", "DELETE"] {
        var away = authorized(URL.constant("https://storage.invalid/upload"))
        away.httpMethod = method
        #expect(
            Redirects.following(away, from: URL.constant("https://sync.host/a")) == nil, "\(method) left the origin")

        var home = authorized(URL.constant("https://sync.host/b"))
        home.httpMethod = method
        let followed = try #require(Redirects.following(home, from: URL.constant("https://sync.host/a")))
        #expect(carriesToken(followed), "\(method) inside the origin lost the token")
    }

    var get = authorized(URL.constant("https://storage.invalid/blob"))
    get.httpMethod = "GET"
    let away = try #require(Redirects.following(get, from: URL.constant("https://sync.host/a")))
    #expect(!carriesToken(away))
}

// MARK: - That the rule is reached

/// The header as it arrived, whatever case the loading system spelled it in.
private func authorization(seen at: URL, server: ScriptedServer) -> String? {
    server.headers(at)
        .first { $0.key.caseInsensitiveCompare("Authorization") == .orderedSame }?
        .value
}

/// A request for `url` carrying the test token as its Authorization header.
private func authorized(_ url: URL) -> URLRequest {
    var request = URLRequest(url: url)
    request.setValue(token, forHTTPHeaderField: "Authorization")
    return request
}

/// Sends a request through a live session where the server redirects to
/// another host. Expects the body to arrive, the first request to carry the
/// token and the redirect target to receive none.
@Test("A small request redirected off the origin arrives without the token")
func aSmallRequestDropsTheTokenOffTheOrigin() async throws {
    let server = try ScriptedServer()

    defer { server.stop() }

    let target = server.expect(.init(chunks: [Data("the blob".utf8)]), host: "storage.invalid")
    let url = server.expect(.init(redirectsTo: target))
    let session = server.session(delegate: RedirectWatcher())

    defer { session.finishTasksAndInvalidate() }

    let (data, response) = try await URLSessionTransport(session: session).send(authorized(url))

    #expect(response.statusCode == 200)
    #expect(data == Data("the blob".utf8))
    #expect(authorization(seen: url, server: server) == token, "the first request went out without a token")
    #expect(
        authorization(seen: target, server: server) == nil,
        "the user token was carried to another origin: \(String(describing: authorization(seen: target, server: server)))"
    )
}

/// Sends a request through a live session where the server redirects within
/// the same origin and expects the target to receive the token. Stripping it
/// there would make the client's own requests fail with 401.
@Test("A small request redirected inside the origin keeps the token")
func aSmallRequestKeepsTheTokenInsideTheOrigin() async throws {
    let server = try ScriptedServer()

    defer { server.stop() }

    let target = server.expect(.init(chunks: [Data("the blob".utf8)]))
    let url = server.expect(.init(redirectsTo: target))
    let session = server.session(delegate: RedirectWatcher())

    defer { session.finishTasksAndInvalidate() }

    _ = try await URLSessionTransport(session: session).send(authorized(url))

    #expect(authorization(seen: target, server: server) == token, "a hop inside one origin lost the token")
}

/// Downloads a file through the router where the server redirects to another
/// host and expects status 200, the token on the first request and none on
/// the target. This is the path originals take and the one that gets a signed
/// storage URL.
@Test("A download redirected off the origin arrives without the token")
func aDownloadDropsTheTokenOffTheOrigin() async throws {
    let server = try ScriptedServer()

    defer { server.stop() }

    let body = Data("the contents of an original".utf8)
    let target = server.expect(.init(chunks: [body]), host: "storage.invalid")
    let url = server.expect(.init(redirectsTo: target))
    let router = DownloadRouter()
    let session = server.session(delegate: router)

    defer { session.finishTasksAndInvalidate() }

    let (file, response) = try await router.run(
        authorized(url),
        ceiling: DownloadCeiling(limitBytes: .max),
        onProgress: { _, _ in },
        in: session
    )

    defer { try? FileManager.default.removeItem(at: file) }

    #expect(response.statusCode == 200)
    #expect(authorization(seen: url, server: server) == token)
    #expect(authorization(seen: target, server: server) == nil, "the user token was carried to storage")
}

/// Asks `followRedirect` about a 307 from the device-token URL to a path on
/// the same origin and to another host, and expects the first to be followed
/// and the second to be refused with nil.
@Test("Credential exchanges can redirect only within their configured origin")
func credentialRedirectOrigin() {
    let origin = CloudEndpoints.production.newDeviceToken
    let session = URLSession(configuration: .ephemeral)

    defer { session.invalidateAndCancel() }

    let task = session.dataTask(with: ProtocolRequest.to(origin, method: "POST"))

    defer { task.cancel() }

    let response = HTTPURLResponse.fake(307, for: origin)
    let inside = URLRequest(url: origin.appending(path: "next"))
    let outside = URLRequest(url: URL.constant("https://storage.invalid/next"))
    #expect(followRedirect(response, to: inside, on: task)?.url == inside.url)
    #expect(followRedirect(response, to: outside, on: task) == nil)
}
