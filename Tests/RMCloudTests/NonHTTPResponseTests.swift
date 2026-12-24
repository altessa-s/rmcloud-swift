// Copyright 2026 ALTESSA SOLUTIONS INC.
// Use of this source code is governed by an MIT-style license that can be
// found in the LICENSE file.

import Foundation
import Testing

@testable import RMCloud

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

#if canImport(Darwin)
    /// Sends a request through a `URLProtocol` that answers with a plain
    /// `URLResponse` and expects `malformedResponse`. Only Apple's URLProtocol
    /// can deliver a non-HTTP response to an HTTP request; the socket server
    /// separately checks that invalid HTTP bytes are refused on every platform.
    @Test("A reply that is not HTTP is refused rather than cast away")
    func aReplyThatIsNotHTTPIsRefused() async throws {
        let url = URL.constant("https://non-http.invalid/reply")
        let session = NonHTTPResponseProtocol.session()

        defer { session.finishTasksAndInvalidate() }

        let error = await #expect(throws: CloudError.self) {
            _ = try await URLSessionTransport(session: session).send(URLRequest(url: url))
        }

        guard case .malformedResponse = error else {
            Issue.record("a reply with no status came back as \(String(describing: error))")
            return
        }
    }

    /// Runs a download through the same non-HTTP `URLProtocol` and expects
    /// `malformedResponse` from the router.
    @Test("A download whose reply is not HTTP is refused")
    func aDownloadWhoseReplyIsNotHTTPIsRefused() async {
        let url = URL.constant("https://non-http.invalid/reply")
        let router = DownloadRouter()
        let session = NonHTTPResponseProtocol.session(delegate: router)

        defer { session.finishTasksAndInvalidate() }

        let error = await #expect(throws: CloudError.self) {
            _ = try await router.run(
                URLRequest(url: url),
                ceiling: DownloadCeiling(limitBytes: .max),
                onProgress: { _, _ in },
                in: session
            )
        }

        guard case .malformedResponse = error else {
            Issue.record("a download with no status came back as \(String(describing: error))")
            return
        }
    }

    /// A `URLProtocol` that answers every request with a response that is not HTTP.
    private final class NonHTTPResponseProtocol: URLProtocol {
        /// A session whose only protocol is this one.
        static func session(delegate: (any URLSessionDelegate)? = nil) -> URLSession {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [NonHTTPResponseProtocol.self]
            return URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        }
        /// Accepts every request.
        override static func canInit(with request: URLRequest) -> Bool { true }
        /// Returns the request unchanged.
        override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        /// Answers with a plain `URLResponse` and finishes at once.
        override func startLoading() {
            guard let url = request.url else { return }

            let response = URLResponse(url: url, mimeType: nil, expectedContentLength: 0, textEncodingName: nil)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
        }
        /// Does nothing: there is nothing to cancel.
        override func stopLoading() {}
    }
#endif
