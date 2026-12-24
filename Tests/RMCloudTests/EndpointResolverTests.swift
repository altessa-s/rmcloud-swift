// Copyright 2026 ALTESSA SOLUTIONS INC.
// Use of this source code is governed by an MIT-style license that can be
// found in the LICENSE file.

import Foundation
import Synchronization
import Testing

@testable import RMCloud

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

// Where this client sends a Bearer token is decided by `EndpointResolver`, and
// two of its inputs come from outside: a claim inside a token, and a public
// JSON file anybody's network can answer for. Both are checked here without a
// server — the transport is a port, so a captive portal, a foreign region and
// a host that is not there are all fixtures.

/// A user token carrying the claims a test wants to talk about.
private func token(region: String? = nil, expiringAt seconds: Int = 4_102_444_800) -> String {
    var claims: [String] = ["\"exp\": \(seconds)"]

    if let region { claims.append("\"tectonic\": \"\(region)\"") }

    return syntheticToken(claims: "{\(claims.joined(separator: ","))}")
}

/// A token provider holding a token that never needs buying.
private func provider(region: String?) throws -> TokenProvider {
    let secrets = InMemorySecrets()
    try secrets.save("device", as: .deviceToken)
    try secrets.save(token(region: region), as: .userToken)
    return TokenProvider(transport: ScriptedTransport([]), secrets: secrets)
}

/// A discovery answer as the live service shapes it: bare hosts, no scheme.
private func discovery(
    notifications: String,
    webapp: String = "webapp-prod.cloud.remarkable.engineering"
) -> ScriptedTransport.Reply {
    .init(
        body:
            #"{"notifications":"\#(notifications)","webapp":"\#(webapp)","mqttbroker":"vernemq-prod.cloud.remarkable.engineering"}"#
    )
}

// MARK: - The region comes from the token, and from nowhere else

/// Resolves endpoints for a token with the `tectonic` claim `eu` and expects
/// the sync host to be `eu.tectonic.remarkable.com` while the auth host stays
/// the production one.
@Test("The account's region names the sync host")
func theClaimNamesTheSyncHost() async throws {
    let resolver = EndpointResolver(tokens: try provider(region: "eu"))
    #expect(await resolver.endpoints().syncHost.host() == "eu.tectonic.remarkable.com")
    // The auth host is not the region's business: tokens are redeemed where
    // this build says, and the claim does not move that.
    #expect(await resolver.endpoints().authHost == CloudEndpoints.production.authHost)
}

/// Resolves endpoints for a token with no region claim and expects the
/// production sync host.
@Test("A token without the claim leaves the configured host alone")
func noClaimKeepsTheConfiguredHost() async throws {
    let resolver = EndpointResolver(tokens: try provider(region: nil))
    #expect(await resolver.endpoints().syncHost == CloudEndpoints.production.syncHost)
}

/// Resolves endpoints for a token whose region claim is a dotted host, a path
/// trick, too short, too long, empty, non-ASCII or padded, and expects the
/// production sync host each time. A claim is a server string that lands in a
/// hostname, so read straight, `"eu.evil.example.com/"` would build a host
/// that is not reMarkable's and receive the token.
@Test(
    "A claim that is not a plain region is refused",
    arguments: [
        "eu.evil.example.com", "eu/../us", "e", "toolongregionname", "", "ЕU", "eu ",
    ])
func aStrangeClaimIsRefused(claim: String) async throws {
    let resolver = EndpointResolver(tokens: try provider(region: claim))
    #expect(await resolver.endpoints().syncHost == CloudEndpoints.production.syncHost)
}

/// Builds a resolver pinned to a loopback endpoint with an `eu` token and
/// expects the sync and notification hosts to stay on the pinned host with no
/// discovery request sent, since a published file gets no vote once a host is
/// named.
@Test("A pinned resolver goes where it was told, claim or no claim")
func pinnedIgnoresTheClaim() async throws {
    let fake = CloudEndpoints(
        authHost: URL(string: "https://127.0.0.1:8443")!,
        syncHost: URL(string: "https://127.0.0.1:8443")!
    )
    let transport = ScriptedTransport([discovery(notifications: "eu.tectonic.remarkable.com")])
    let resolver = EndpointResolver(
        configured: fake,
        pinned: true,
        transport: transport,
        tokens: try provider(region: "eu")
    )
    #expect(await resolver.endpoints().syncHost == fake.syncHost)
    #expect(await resolver.notificationsHost().host() == "127.0.0.1")
    // And it did not ask: whoever names a host has said where this client
    // goes, and a published file does not get a vote.
    #expect(transport.requests.isEmpty)
}

// MARK: - Discovery, and what may be believed of it

/// Resolves the notification host from a discovery document naming the `eu`
/// host for an `eu` account and expects that host with the websocket path. The
/// discovery request must carry no Authorization header.
@Test("The published socket host is used when it belongs to our region")
func theSocketHostComesFromDiscovery() async throws {
    let transport = ScriptedTransport([discovery(notifications: "eu.tectonic.remarkable.com")])
    let resolver = EndpointResolver(transport: transport, tokens: try provider(region: "eu"))
    let host = await resolver.notificationsHost()
    #expect(host.host() == "eu.tectonic.remarkable.com")
    #expect(host.path() == "/notifications/ws/json/1")
    // Asked without a token: the path wants none, and sending one to a file
    // the whole world reads would be a gift.
    #expect(transport.requests.first?.value(forHTTPHeaderField: "Authorization") == nil)
}

/// Feeds a discovery document naming the `eu` host to a `us` account and
/// expects the `us` host. The document is public and the same for every
/// account, so following it would send the Bearer token to a region the
/// account does not belong to.
@Test("A published host from another region is not followed")
func aForeignRegionIsNotFollowed() async throws {
    let transport = ScriptedTransport([discovery(notifications: "eu.tectonic.remarkable.com")])
    let resolver = EndpointResolver(transport: transport, tokens: try provider(region: "us"))
    #expect(await resolver.notificationsHost().host() == "us.tectonic.remarkable.com")
}

/// Feeds discovery documents whose notification host is a look-alike domain,
/// carries a port or a path, or is a URL, and expects the account's own region
/// host instead.
@Test(
    "A published host outside reMarkable's domains is refused",
    arguments: [
        "eu.tectonic.remarkable.com.evil.example", "evil.example", "eu.tectonic.remarkable.com:8443",
        "eu.tectonic.remarkable.com/ws", "https://eu.tectonic.remarkable.com",
    ])
func aForeignHostIsRefused(published: String) async throws {
    let transport = ScriptedTransport([discovery(notifications: published)])
    let resolver = EndpointResolver(transport: transport, tokens: try provider(region: "eu"))
    #expect(await resolver.notificationsHost().host() == "eu.tectonic.remarkable.com")
}

/// Answers discovery with HTML, a wrongly typed field, an empty array or an
/// empty body, all with status 200, and expects the region host fallback. A
/// hotel network answers 200 and HTML for every address, and only parsing the
/// path's own shape rejects that.
@Test(
    "A 200 that is not the answer leaves the fallback standing",
    arguments: [
        "<html><body>Sign in to the network</body></html>",
        "{\"notifications\": 7}",
        "[]",
        "",
    ])
func rubbishLeavesTheFallback(body: String) async throws {
    let transport = ScriptedTransport([.init(body: body)])
    let resolver = EndpointResolver(transport: transport, tokens: try provider(region: "eu"))
    #expect(await resolver.notificationsHost().host() == "eu.tectonic.remarkable.com")
}

/// Looks up the notification host three times and expects a single discovery
/// request.
@Test("Discovery is asked once, not once per request")
func discoveryIsCached() async throws {
    let transport = ScriptedTransport([discovery(notifications: "eu.tectonic.remarkable.com")])
    let resolver = EndpointResolver(transport: transport, tokens: try provider(region: "eu"))
    _ = await resolver.notificationsHost()
    _ = await resolver.notificationsHost()
    _ = await resolver.notificationsHost()
    #expect(transport.requests.count == 1)
}

/// Moves the clock to 3599 seconds after discovery and expects the cached
/// answer, then 2 seconds further and expects a second request. The second
/// scripted reply is a failure, so a resolver that asked early would lose the
/// host it already had.
@Test("The answer outlives the hour it declares, and no longer")
func discoveryExpires() async throws {
    let clock = Mutex(Date(timeIntervalSince1970: 1_000_000))
    let transport = ScriptedTransport([
        discovery(notifications: "eu.tectonic.remarkable.com"),
        .init(status: 500, body: ""),
    ])
    let resolver = EndpointResolver(
        transport: transport,
        tokens: try provider(region: "eu"),
        now: { clock.withLock { $0 } }
    )
    #expect(await resolver.notificationsHost().host() == "eu.tectonic.remarkable.com")
    clock.withLock { $0 = $0.addingTimeInterval(3599) }
    _ = await resolver.notificationsHost()
    #expect(transport.requests.count == 1)
    clock.withLock { $0 = $0.addingTimeInterval(2) }
    _ = await resolver.notificationsHost()
    #expect(transport.requests.count == 2)
}

// MARK: - When the region host is not there at all

/// Reports the region sync host as failed and expects the production host
/// from then on, including on a later lookup, because the failure looks just
/// like the network coming and going.
@Test("A host that does not answer is given up on, once")
func theRegionHostIsGivenUpOn() async throws {
    let resolver = EndpointResolver(tokens: try provider(region: "eu"))
    #expect(await resolver.endpoints().syncHost.host() == "eu.tectonic.remarkable.com")
    await resolver.syncHostFailed()
    #expect(await resolver.endpoints().syncHost == CloudEndpoints.production.syncHost)
    // And it does not creep back: the failure being avoided looks exactly
    // like the network coming and going.
    #expect(await resolver.endpoints().syncHost == CloudEndpoints.production.syncHost)
}

/// Reports the sync host failed while a discovery request is still in flight,
/// with a valid and with an empty answer, and expects the pending and later
/// notification lookups to use the production socket.
@Test(
    "Demotion during discovery applies to the pending socket and later lookups",
    arguments: [
        #"{"notifications":"eu.tectonic.remarkable.com"}"#, "",
    ])
func notificationDemotionDuringDiscovery(body: String) async throws {
    let transport = GatedTransport(body: body)
    let resolver = EndpointResolver(transport: transport, tokens: try provider(region: "eu"))
    let lookup = Task { await resolver.notificationsHost() }
    await until("discovery to begin") { !transport.requests.isEmpty }
    await resolver.syncHostFailed()
    transport.release()

    #expect(await lookup.value == CloudEndpoints.production.notifications)
    #expect(await resolver.notificationsHost() == CloudEndpoints.production.notifications)
}

/// Reports the sync host failed while the region cross-check is waiting on a
/// token renewal and expects the pending lookup to use the production socket.
@Test("Demotion while cross-checking the discovered region uses the configured socket")
func notificationDemotionDuringRegionCheck() async throws {
    let original = token(region: "eu")
    let renewal = GatedTransport(body: token(region: "eu", expiringAt: 4_102_444_801))
    let secrets = InMemorySecrets([.deviceToken: "device", .userToken: original])
    let tokens = TokenProvider(transport: renewal, secrets: secrets)
    let discovery = GatedTransport(body: #"{"notifications":"eu.tectonic.remarkable.com"}"#)
    let resolver = EndpointResolver(transport: discovery, tokens: tokens)

    let lookup = Task { await resolver.notificationsHost() }
    await until("discovery to begin") { !discovery.requests.isEmpty }
    await tokens.invalidateUserToken(original)
    discovery.release()
    await until("the region cross-check to renew the token") { !renewal.requests.isEmpty }
    await resolver.syncHostFailed()
    renewal.release()

    #expect(await lookup.value == CloudEndpoints.production.notifications)
}

/// Expects only cannotFindHost, cannotConnectToHost and dnsLookupFailed, not
/// offline, timeout or an HTTP 404, to mean the region host is wrong. A device
/// out of range answers `-1009` for every address, and treating that as a bad
/// host would move an account off its own host when it leaves Wi-Fi range.
@Test("Only 'the host is not there' means the host is not there")
func whichFailuresMeanTheHostIsWrong() {
    #expect(CloudError.transport(code: URLError.cannotFindHost.rawValue).meansHostIsNotThere)
    #expect(CloudError.transport(code: URLError.cannotConnectToHost.rawValue).meansHostIsNotThere)
    #expect(CloudError.transport(code: URLError.dnsLookupFailed.rawValue).meansHostIsNotThere)
    #expect(!CloudError.transport(code: URLError.notConnectedToInternet.rawValue).meansHostIsNotThere)
    #expect(!CloudError.transport(code: URLError.timedOut.rawValue).meansHostIsNotThere)
    #expect(!CloudError.http(status: 404, path: "/sync/v4/root").meansHostIsNotThere)
}

// MARK: - The auth host is not up for discussion

/// A transport on which nothing answers, and whose discovery — were anybody to
/// ask it — names another auth host.
private final class MovedHostTransport: HTTPTransporting {
    /// The host and path of every request, in order.
    private let seen = Mutex<[String]>([])

    /// The requests that reached the transport.
    var requests: [String] { seen.withLock { $0 } }

    /// Records the request and answers it.
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let host = request.url?.host() ?? ""
        seen.withLock { $0.append("\(host)\(request.url?.path() ?? "")") }

        if request.url?.path().contains("discovery") == true {
            let body = #"{"webapp":"webapp-next.cloud.remarkable.engineering"}"#
            let response = HTTPURLResponse.fake(for: request)
            return (Data(body.utf8), response)
        }

        throw CloudError.transport(code: URLError.cannotFindHost.rawValue)
    }
}

/// Buys a token while discovery names another auth host and every request
/// fails with a missing host. Expects every attempt to go to the host this
/// build names and the final error to be reported. The published list is
/// public and unauthenticated and the device token outlives every other
/// secret, so `EndpointResolver` only logs the `webapp` value and never acts
/// on it.
@Test("A token is never bought anywhere but the configured auth host")
func theAuthHostIsNeverTakenFromDiscovery() async throws {
    let transport = MovedHostTransport()
    let secrets = InMemorySecrets()
    try secrets.save("device", as: .deviceToken)
    let tokens = TokenProvider(transport: transport, secrets: secrets, sleeper: RecordingSleeper())

    await #expect(throws: CloudError.transport(code: URLError.cannotFindHost.rawValue)) {
        _ = try await tokens.userToken()
    }
    // Every request — the exchange retries a host that is not there, like any
    // other request — went to the host this build names. Discovery was not
    // asked, and the host it would have published was not tried.
    #expect(transport.requests.count == RetryPolicy.default.maxAttempts)
    #expect(Set(transport.requests) == ["webapp-prod.cloud.remarkable.engineering/token/json/2/user/new"])
}

// MARK: - The rule the two above share

/// Checks `trustedHost(named:)` accepts reMarkable's own hosts, lowercases
/// upper-case input, and rejects look-alike domains, userinfo, a fragment and
/// an empty name.
@Test("A bare hostname is only trusted inside reMarkable's own domains")
func trustedHostsAreNarrow() {
    #expect(CloudEndpoints.trustedHost(named: "eu.tectonic.remarkable.com") != nil)
    #expect(CloudEndpoints.trustedHost(named: "webapp-prod.cloud.remarkable.engineering") != nil)
    // Upper case is a hostname's own business; the rest are not hostnames.
    #expect(CloudEndpoints.trustedHost(named: "EU.Tectonic.Remarkable.com")?.host() == "eu.tectonic.remarkable.com")
    #expect(CloudEndpoints.trustedHost(named: "remarkable.com.evil.example") == nil)
    #expect(CloudEndpoints.trustedHost(named: "user@eu.tectonic.remarkable.com") == nil)
    #expect(CloudEndpoints.trustedHost(named: "eu.tectonic.remarkable.com#") == nil)
    #expect(CloudEndpoints.trustedHost(named: "") == nil)
}
