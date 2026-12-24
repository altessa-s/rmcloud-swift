// Copyright 2026 ALTESSA SOLUTIONS INC.
// Use of this source code is governed by an MIT-style license that can be
// found in the LICENSE file.

import Foundation
import Testing

@testable import RMCloud

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// A transport whose uploads fail a set number of times before they succeed.
private actor UploadRetryTransport: HTTPTransporting {
    /// How many uploads reached the transport.
    var writes = 0
    /// The status code of the failed uploads.
    let status: Int
    /// How many uploads fail before one succeeds.
    let failures: Int

    /// Creates a transport whose first `failures` uploads answer with `status`.
    init(status: Int, failures: Int = 1) {
        self.status = status
        self.failures = failures
    }

    /// Answers token requests with a token, and uploads with a failure or a success.
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        guard request.httpMethod == "PUT" else {
            return (Data("test-user-token".utf8), .fake(for: request))
        }

        writes += 1

        if writes <= failures {
            return (Data("temporarily unavailable".utf8), .fake(status, for: request))
        }

        return (Data(#"{"generation":2}"#.utf8), .fake(for: request))
    }
}

/// A client over the transport with a stored device token and the given sleeper.
private func retryClient(_ transport: UploadRetryTransport, sleeper: RecordingSleeper) -> CloudClient {
    let tokens = TokenProvider(transport: transport, secrets: InMemorySecrets([.deviceToken: "device"]))
    return CloudClient(transport: transport, tokens: tokens, sleeper: sleeper)
}

/// Fails the first upload with a 500, 503 or 599 and uploads from memory and
/// from a file. Expects the blob hash returned after two writes and one sleep.
@Test("Blob uploads retry server failures in both upload paths", arguments: [500, 503, 599], [false, true])
func uploadsRetryServerFailures(status: Int, fromFile: Bool) async throws {
    let transport = UploadRetryTransport(status: status)
    let sleeper = RecordingSleeper()
    let client = retryClient(transport, sleeper: sleeper)
    let payload = Data("payload".utf8)
    let hash: String

    if fromFile {
        let file = FileManager.default.temporaryDirectory.appending(path: "upload-retry-\(UUID())")

        defer { try? FileManager.default.removeItem(at: file) }

        try payload.write(to: file)
        hash = try await client.upload(contentsOf: file, name: "test.pdf")
    } else {
        hash = try await client.upload(payload, name: "test.pdf")
    }
    #expect(hash == ContentHash.blob(payload))
    #expect(await transport.writes == 2)
    #expect(sleeper.delays.count == 1)
}

/// Refuses an upload with a 400 or 422 and expects `writeRejected` with the
/// server's text after a single write and no sleep.
@Test("Permanent upload refusals are not retried", arguments: [400, 422])
func uploadRefusalsAreNotRetried(status: Int) async {
    let transport = UploadRetryTransport(status: status)
    let sleeper = RecordingSleeper()
    let client = retryClient(transport, sleeper: sleeper)
    await #expect(throws: CloudError.writeRejected(status: status, detail: "test.pdf — temporarily unavailable")) {
        _ = try await client.upload(Data(), name: "test.pdf")
    }
    #expect(await transport.writes == 1)
    #expect(sleeper.delays.isEmpty)
}

/// Fails every upload with a 503 and expects `writeRejected` carrying the
/// server's text after three writes and two sleeps.
@Test("Exhausted upload retries retain the server's explanation")
func exhaustedUploadRetries() async {
    let transport = UploadRetryTransport(status: 503, failures: 10)
    let sleeper = RecordingSleeper()
    let client = retryClient(transport, sleeper: sleeper)
    await #expect(throws: CloudError.writeRejected(status: 503, detail: "test.pdf — temporarily unavailable")) {
        _ = try await client.upload(Data(), name: "test.pdf")
    }
    #expect(await transport.writes == 3)
    #expect(sleeper.delays.count == 2)
}

/// Fails a root write with a 503 and expects `writeRejected` after a single
/// write and no sleep, because a repeated root write could apply twice.
@Test("Root writes still do not retry an ambiguous server failure")
func rootServerFailureIsNotRetried() async {
    let transport = UploadRetryTransport(status: 503)
    let sleeper = RecordingSleeper()
    let client = retryClient(transport, sleeper: sleeper)
    await #expect(throws: CloudError.writeRejected(status: 503, detail: "roothash — temporarily unavailable")) {
        _ = try await client.putRoot(hash: "hash", generation: 1)
    }
    #expect(await transport.writes == 1)
    #expect(sleeper.delays.isEmpty)
}
