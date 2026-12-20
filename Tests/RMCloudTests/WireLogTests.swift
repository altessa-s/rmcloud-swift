// Copyright 2026 ALTESSA SOLUTIONS INC.
// Use of this source code is governed by an MIT-style license that can be
// found in the LICENSE file.

import Foundation
import RedactLog
import Testing

@testable import RMCloud

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// The lines as a person would see them. A message is built with tags and
/// rendered by whatever masker the process installed; a test renders it with
/// the shipped one and reads the result, which is the same thing the log
/// holds.
extension [LogMessage] {
    /// Renders every message with the shipped masker.
    fileprivate func rendered() -> [String] { map { $0.rendered(with: DigestMasker()) } }
}

// A debug log is the one place where a mistake is not a wrong answer but a
// leaked credential, and it is written to be read by a person who is already
// past caring about anything else. So what it may print is held here, and the
// lines are built by pure functions precisely so that they can be.

/// Parses the wire-log environment value and expects off for nil, empty and
/// unknown text, headers level for `headers`, `1` and `on`, and bodies level
/// for `bodies`, `full`, `2` and `Body`, ignoring case.
@Test(
    "The switch is off unless it is turned on, and reads what a person types",
    arguments: [
        (nil, WireLog.Level.off), ("", .off), ("no", .off), ("verbose", .off),
        ("headers", .headers), ("1", .headers), ("on", .headers), ("HEADERS", .headers),
        ("bodies", .bodies), ("full", .bodies), ("2", .bodies), ("Body", .bodies),
    ])
func theLevelIsReadFromTheEnvironment(value: String?, expected: WireLog.Level) {
    #expect(WireLog.Level(named: value) == expected)
}

/// Prints credential-bearing headers under several names and expects the token
/// never to appear while the Bearer scheme does, and a TTL hint header to print
/// as is. `Authorization` is only the name we expect, since the server may call
/// a field `x-auth-token` and carry the same thing.
@Test("A credential never reaches the log in the clear")
func credentialsAreMasked() {
    let masker = DigestMasker()
    let token = "eyJhbGciOiJI.eyJleHAiOjF9.signature"
    func printed(_ field: String, _ value: String) -> String {
        WireLog.headerLine(field: field, value: value, arrow: "  →").rendered(with: masker)
    }

    for field in ["Authorization", "authorization", "X-Auth-Token", "Cookie", "x-goog-signature"] {
        #expect(WireLog.tag(for: field) == .secret)
        let line = printed(field, "Bearer \(token)")
        #expect(!line.contains(token))
        #expect(!line.contains("eyJleHAiOjF9"))
    }

    // The scheme survives — telling a Bearer from a Basic in a log is worth
    // having, and it is not the secret.
    #expect(printed("Authorization", "Bearer \(token)").contains("Bearer <len:"))
    // A value with no scheme is masked whole rather than half.
    #expect(!printed("rm-token", token).contains(token))
    // Everything else is printed as it came: that is what the log is for.
    #expect(printed("rm-filename", "root.docSchema").hasSuffix("rm-filename: root.docSchema"))
    // Including the one header the rule above would otherwise close over: the
    // TTL hint is named like a credential and is a count of seconds.
    #expect(WireLog.tag(for: "rm-token-ttl-hint") == .public)
    #expect(printed("rm-token-ttl-hint", "4653").hasSuffix("4653"))
}

/// Describes a response to the user-token exchange at bodies level and
/// expects the token body absent and a "credential exchange" note instead,
/// while an ordinary response body still prints. The registration answer is
/// the device token and the renewal answer is the user token, so no masking
/// can save a printed body there.
@Test("The auth exchange's body is never printed, even at bodies")
func credentialExchangeBodiesStayOut() {
    let masker = DigestMasker()
    var request = URLRequest(
        url: URL.constant("https://webapp-prod.cloud.remarkable.engineering/token/json/2/user/new")
    )
    request.httpMethod = "POST"
    let response = HTTPURLResponse.fake(for: request, headers: ["Content-Type": "text/plain"])
    let lines = WireLog.describe(
        response, body: Data("header.eyJleHAiOjF9.signature".utf8), for: request, level: .bodies
    ).map { $0.rendered(with: masker) }.joined(separator: "\n")
    #expect(!lines.contains("eyJleHAiOjF9"))
    #expect(lines.contains("credential exchange"))

    // An ordinary body still prints — that is what the level is for.
    let plain = URLRequest(url: URL(string: "https://cloud.example/sync/v3/root")!)
    let ordinary = WireLog.describe(
        response, body: Data(#"{"hash":"h"}"#.utf8), for: plain, level: .bodies
    ).map { $0.rendered(with: masker) }.joined()
    #expect(ordinary.contains("hash"))
}

/// Prints a signed storage URL and expects the signature gone and a count of
/// query items shown, while a plain URL prints unchanged. The request line is
/// written for every request and a signed URL carries its signature in the
/// query.
@Test("A URL is printed without its query")
func queriesAreNotPrinted() {
    let signed = URL(string: "https://storage.googleapis.com/blob?X-Goog-Signature=abcdef&Expires=1")!
    let printed = WireLog.safe(signed)
    #expect(!printed.contains("abcdef"))
    #expect(printed.contains("storage.googleapis.com/blob"))
    #expect(printed.contains("+2 query items"))
    // A plain URL keeps its path: the hash in it is the one readable thing.
    #expect(WireLog.safe(URL(string: "https://host/sync/v3/files/abc")!) == "https://host/sync/v3/files/abc")
}

/// Asks for a printable body of JSON text at bodies and headers levels and
/// with JSON, plain text, XML, PDF, octet-stream and no content type. Expects
/// text only at bodies level and only for text types.
@Test("Bodies are printed only when asked for, and only when they are readable")
func bodiesFollowTheLevelAndTheType() {
    let json = Data(#"{"hash":"abc"}"#.utf8)
    #expect(WireLog.bodyText(json, contentType: "application/json", level: .bodies) != nil)
    #expect(WireLog.bodyText(json, contentType: "text/plain; charset=utf-8", level: .bodies) != nil)
    #expect(WireLog.bodyText(json, contentType: "application/xml", level: .bodies) != nil)
    // Not at the lesser level, whatever the type.
    #expect(WireLog.bodyText(json, contentType: "application/json", level: .headers) == nil)
    // And never for the things that are documents.
    #expect(WireLog.bodyText(json, contentType: "application/pdf", level: .bodies) == nil)
    #expect(WireLog.bodyText(json, contentType: "application/octet-stream", level: .bodies) == nil)
    #expect(WireLog.bodyText(json, contentType: nil, level: .bodies) == nil)
}

/// Prints a plain-text body twice the body limit and expects a shorter text
/// that states the full byte count. An index of ten thousand documents is text,
/// and a log is no place for a megabyte of it.
@Test("A long body is cut, and says that it was")
func longBodiesAreCut() throws {
    let long = Data(String(repeating: "a", count: WireLog.bodyLimit * 2).utf8)
    let printed = try #require(WireLog.bodyText(long, contentType: "text/plain", level: .bodies))
    #expect(printed.count < long.count)
    #expect(printed.contains("\(long.count) bytes in all"))
}

/// Describes a GET with Authorization and `rm-filename` headers at headers
/// level and expects the request line first, the filename header present, the
/// token absent, and no lines at all when logging is off.
@Test("A request is written as its line, its headers and nothing else")
func aRequestIsDescribed() throws {
    var request = URLRequest(url: URL(string: "https://eu.tectonic.remarkable.com/sync/v4/root")!)
    request.httpMethod = "GET"
    request.setValue("Bearer secret-token-value", forHTTPHeaderField: "Authorization")
    request.setValue("roothash", forHTTPHeaderField: "rm-filename")

    let lines = WireLog.describe(request, level: .headers).rendered()
    #expect(lines.first == "→ GET https://eu.tectonic.remarkable.com/sync/v4/root")
    // Header names are case-insensitive, and the loading system on each
    // platform normalises them its own way: matched without the case.
    #expect(lines.contains { $0.lowercased() == "  → rm-filename: roothash" })
    #expect(!lines.joined().contains("secret-token-value"))
    // Off is off: no line at all, whatever the request holds.
    #expect(WireLog.describe(request, level: .off).isEmpty)
}

/// Describes a 400 response at bodies level and expects the status line, the
/// TTL header and the body message. At headers level it expects only the body
/// size.
@Test("A response is written with its status, its headers and its body")
func aResponseIsDescribed() throws {
    let url = URL(string: "https://host/sync/v3/check-files")!
    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    let response = try #require(
        HTTPURLResponse(
            url: url,
            statusCode: 400,
            httpVersion: "HTTP/1.1",
            headerFields: ["content-type": "application/json", "rm-token-ttl-hint": "4653"]
        ))
    let body = Data(#"{"message":"invalid root schema"}"#.utf8)

    let lines = WireLog.describe(response, body: body, for: request, level: .bodies).rendered()
    #expect(lines.first == "← 400 POST https://host/sync/v3/check-files")
    #expect(lines.contains { $0.lowercased() == "  ← rm-token-ttl-hint: 4653" })
    // The sentence in the body is the reason this level exists: a 400 from
    // this service explains itself there and nowhere else.
    #expect(lines.contains { $0.contains("invalid root schema") })
    // At the lesser level the same body is a size, not a sentence.
    let quiet = WireLog.describe(response, body: body, for: request, level: .headers).rendered()
    #expect(quiet.contains { $0.contains("\(body.count) bytes") })
    #expect(!quiet.contains { $0.contains("invalid root schema") })
}

/// Prints cookie, token and location headers, a URL with userinfo, query and
/// fragment, and a URLError that carries that URL, and expects no private text
/// in any line while the error code stays visible.
@Test("Cookie values and signed locations stay private throughout the wire log")
func privateHeaderAndURLComponents() {
    let url = URL.constant("https://user:privatepass@example.org/p?sig=privatequery#privatefragment")

    for (header, value) in [
        ("Cookie", "session=privatecookie; preference=a"), ("X-Token", "privatetoken extra"),
        ("Location", url.absoluteString), ("Content-Location", url.absoluteString),
    ] {
        let line = WireLog.headerLine(field: header, value: value, arrow: "←").rendered(with: DigestMasker())
        #expect(!line.contains("private"))
    }
    #expect(WireLog.safe(url) == "https://example.org/p (+1 query items)")
    let error = URLError(.timedOut, userInfo: [NSURLErrorFailingURLErrorKey: url])
    let line = WireLog.describe(error, for: URLRequest(url: url)).rendered(with: DigestMasker())
    #expect(!line.contains("private"))
    #expect(line.contains(String(error.errorCode)))
}

/// Describes a redirect whose next request carries a replayed registration
/// body and expects that body absent from the lines, even at bodies level.
@Test("A redirected request keeps the original exchange body private")
func redirectLogOmitsReplayedBody() {
    var next = URLRequest(url: URL.constant("https://auth.invalid/next"))
    next.httpBody = Data("private-registration".utf8)
    next.setValue("text/plain", forHTTPHeaderField: "content-type")
    let origin = CloudEndpoints.production.newDeviceToken
    let lines = WireLog.describeRedirect(.fake(307, for: origin), to: next, origin: origin, level: .bodies)
    #expect(!lines.rendered().joined().contains("private-registration"))
}

/// Describes a 307 redirect at the off level, with and without an origin, and
/// expects no lines.
@Test("Disabled wire logging produces no redirect lines")
func disabledRedirectLog() {
    let next = URLRequest(url: URL.constant("https://auth.invalid/next"))
    let registration = CloudEndpoints.production.newDeviceToken
    let response = HTTPURLResponse.fake(307, for: registration)

    for origin in [nil, registration, next.url] {
        #expect(WireLog.describeRedirect(response, to: next, origin: origin, level: .off).isEmpty)
    }
}
