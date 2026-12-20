// Copyright 2026 ALTESSA SOLUTIONS INC.
// Use of this source code is governed by an MIT-style license that can be
// found in the LICENSE file.

import Foundation
import Testing

@testable import RMCloud

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

// What the transport must never do with an answered request: keep it.
//
// Traffic is not what these ask about, and cannot be — a test has no server,
// and the leak was never in one request but in the configuration every one of
// them ran under. So the configuration is what is asked. On a live account:
// 20 MB and 686 answered requests in the extension's container, fifteen days
// old, holding the root index, every document index and the reply that carries
// the user token.

/// Builds a transport with no configuration and expects its session to have
/// no URL cache and to ignore locally cached data.
@Test("A transport nobody configured writes no answers to a cache")
func defaultTransportSessionKeepsNothing() {
    let configuration = URLSessionTransport().session.configuration

    // Falling back to `URLSession.shared` would inherit its cache,
    // `URLCache.shared` — a directory on disk, in the host's container.
    #expect(configuration.urlCache == nil)
    #expect(configuration.requestCachePolicy == .reloadIgnoringLocalCacheData)
}

/// Expects the shared download session to have no URL cache and to ignore
/// locally cached data.
@Test("The session every download shares keeps nothing either")
func downloadSessionKeepsNothing() {
    let configuration = URLSessionTransport.downloads.configuration

    // Download tasks do not fill `URLCache` — the bodies in the cache
    // top out at 86 KB while hundreds of megabytes go through here — so
    // this session is the one place the rule costs nothing and is asserted
    // rather than relied upon.
    #expect(configuration.urlCache == nil)
    #expect(configuration.requestCachePolicy == .reloadIgnoringLocalCacheData)
}

/// Expects the shared download session and the transport constant to both
/// cap connections per host at 6. A session per download made this a limit of
/// one against one, and Finder materialises a whole selection at once.
@Test("Every download together holds a bounded number of connections")
func downloadSessionBoundsItsConnections() {
    #expect(URLSessionTransport.downloads.configuration.httpMaximumConnectionsPerHost == 6)
    #expect(URLSessionTransport.maximumConnectionsPerHost == 6)
}

#if canImport(Darwin)
    /// Expects the WebSocket handshake to run on the small-requests session,
    /// which has no cache and a redirect-watching delegate, and not on
    /// `URLSession.shared`. The upgrade is an HTTP request, and on `.shared` a
    /// redirect to a signed storage URL would receive the Bearer token. Only
    /// the Apple backend performs the upgrade through a URLSession.
    @Test("The websocket handshake runs on the small requests' session, not on .shared")
    func webSocketSessionIsTheRequestsSession() {
        let session = URLSessionWebSocket().session

        #expect(session === URLSessionTransport.requests)
        #expect(session !== URLSession.shared)
        #expect(session.configuration.urlCache == nil)
        #expect(session.delegate is RedirectWatcher)
    }

#endif

/// Strips the cache from the configuration of `URLSession.shared`, which
/// carries `URLCache.shared`, and expects no cache and ignored local data. An
/// upload builds its session from the transport's configuration, and a
/// transport can be built over a session from outside.
@Test("An upload keeps no cache it was handed")
func uploadConfigurationDropsAnInheritedCache() {
    // An upload builds its session from the transport's configuration, and a
    // transport can be built over a session from outside. `URLSession.shared`
    // is the worst such session there is and the honest thing to hand in: its
    // configuration arrives carrying `URLCache.shared`.
    let inherited = URLSession.shared.configuration
    #expect(inherited.urlCache != nil, "the premise: this is what a cache-bearing configuration looks like")

    let configuration = URLSessionTransport.withoutCache(inherited)

    #expect(configuration.urlCache == nil)
    #expect(configuration.requestCachePolicy == .reloadIgnoringLocalCacheData)
}
