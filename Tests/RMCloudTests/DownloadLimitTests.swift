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

// What a blob download was allowed to cost. The path into memory has been
// bounded since it was written — `URLSessionTransport.bodyLimit`, checked on
// every `send` — and the path onto disk, which is the one originals take, was
// bounded by nothing at all: `blobFile` verified the hash of a file that had
// already been written whole, and deleted it afterwards. That is integrity,
// and it is not a limit: a response that keeps arriving fills the extension's
// container first and is refused second.

// MARK: - The rule

/// Checks a 100-byte ceiling against written counts of 100, 101 and 200 with
/// declared sizes of 100 and -1. Expects a refusal only when the bytes written
/// exceed 100, whatever was declared.
@Test("A ceiling refuses the bytes that arrived, whatever was declared")
func aCeilingRefusesTheBytesThatArrived() {
    let ceiling = DownloadCeiling(limitBytes: 100)

    #expect(ceiling.refusal(written: 100, expected: 100) == nil)
    #expect(
        ceiling.refusal(written: 101, expected: 100)
            == .oversizedResponse(bytes: 101, limit: 100)
    )
    // A length nobody declared arrives negative, and says nothing either way:
    // what is counted then is only what turned up.
    #expect(ceiling.refusal(written: 99, expected: -1) == nil)
    #expect(
        ceiling.refusal(written: 200, expected: -1)
            == .oversizedResponse(bytes: 200, limit: 100)
    )
}

/// Reports one byte written against a declared length of 4096 under a 100-byte
/// ceiling and expects an immediate refusal, so nothing near a ceiling's worth
/// of bytes reaches disk first.
@Test("A declared length past the ceiling is refused before the bytes arrive")
func aCeilingRefusesADeclaredLengthAtOnce() {
    #expect(
        DownloadCeiling(limitBytes: 100).refusal(written: 1, expected: 4096)
            == .oversizedResponse(bytes: 4096, limit: 100)
    )
}

/// Expects declared sizes of 0 and -1 to fall back to `blobSizeLimit` and a
/// positive declared size to be used as the ceiling itself.
@Test("A blob nobody declared a size for still has a ceiling")
func anUndeclaredSizeFallsBackToTheGeneralCeiling() {
    #expect(CloudClient.ceiling(forDeclared: 0) == CloudClient.blobSizeLimit)
    #expect(CloudClient.ceiling(forDeclared: -1) == CloudClient.blobSizeLimit)
    #expect(CloudClient.ceiling(forDeclared: 4096) == 4096)
}

// MARK: - That the rule is reached

/// A transport that keeps the ceiling it was handed, the way the production one
/// does, and remembers what it was.
///
/// The point of it is the wiring rather than the rule: the rule is tested
/// above, and what cannot be seen from there is whether the size an index
/// record declared ever reaches the transport at all.
private final class MeteredTransport: HTTPTransporting {
    /// The body written into every downloaded file.
    private let body: Data
    /// The size ceilings the transport was handed, in order.
    private let ceilings = Mutex<[Int64]>([])

    /// Creates a transport that downloads `body`.
    init(body: Data) {
        self.body = body
    }

    /// Every ceiling a download was asked to keep, in order.
    var kept: [Int64] { ceilings.withLock { $0 } }

    /// Only the token exchange comes this way — a blob goes to `download`.
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        (Data("user-token".utf8), Self.ok(request))
    }

    /// Records the ceiling and writes the body to a file, or refuses it when the body exceeds the ceiling.
    func download(
        _ request: URLRequest,
        limitBytes: Int64,
        onProgress: @escaping TransferProgress
    ) async throws -> (URL, HTTPURLResponse) {
        ceilings.withLock { $0.append(limitBytes) }

        guard Int64(body.count) <= limitBytes else {
            throw CloudError.oversizedResponse(bytes: body.count, limit: Int(clamping: limitBytes))
        }

        let file = try ScratchFile.write(body)
        onProgress(Int64(body.count), Int64(body.count))
        return (file, Self.ok(request))
    }

    /// Fails the call, because a download must always name a ceiling.
    func download(
        _ request: URLRequest,
        onProgress: @escaping TransferProgress
    ) async throws -> (URL, HTTPURLResponse) {
        // Never reached through `blobFile`, which always names a ceiling. Here
        // so that a day when it stops doing so is a failure rather than a
        // download with no limit on it.
        throw CloudError.malformedResponse("a download was asked for without a ceiling")
    }

    /// A fake successful response for the request.
    private static func ok(_ request: URLRequest) -> HTTPURLResponse {
        HTTPURLResponse.fake(for: request)
    }
}

/// A client over the metered transport with a stored device token.
private func meteredClient(_ transport: MeteredTransport) throws -> CloudClient {
    let secrets = InMemorySecrets()
    try secrets.save("device-token", as: .deviceToken)
    return CloudClient(
        transport: transport,
        tokens: TokenProvider(transport: transport, secrets: secrets)
    )
}

/// Downloads a blob with a declared size through the metered transport and
/// expects the transport to be handed exactly that size as its ceiling and
/// the file to hold the payload.
@Test("The size a record declared is the ceiling the download is held to")
func aDeclaredSizeBecomesTheDownloadCeiling() async throws {
    let payload = Data("the contents of an original".utf8)
    let transport = MeteredTransport(body: payload)
    let client = try meteredClient(transport)

    let file = try await client.blobFile(
        hash: ContentHash.blob(payload),
        name: "doc.pdf",
        expecting: Int64(payload.count),
        onProgress: { _, _ in }
    )

    defer { try? FileManager.default.removeItem(at: file) }

    #expect(try Data(contentsOf: file) == payload)
    #expect(transport.kept == [Int64(payload.count)])
}

/// Declares 10 bytes for a 4096-byte body and expects `oversizedResponse`
/// instead of a file.
@Test("A response running past the declared size is refused rather than written out")
func aResponsePastTheDeclaredSizeIsRefused() async throws {
    let payload = Data(repeating: 7, count: 4096)
    let transport = MeteredTransport(body: payload)
    let client = try meteredClient(transport)

    await #expect(throws: CloudError.oversizedResponse(bytes: 4096, limit: 10)) {
        _ = try await client.blobFile(
            hash: ContentHash.blob(payload),
            name: "doc.pdf",
            expecting: 10,
            onProgress: { _, _ in }
        )
    }
}

/// Downloads a blob without a declared size and expects the transport to be
/// handed `blobSizeLimit` as the ceiling.
@Test("A caller with no size to quote still downloads under a ceiling")
func aBlobWithoutADeclaredSizeIsStillBounded() async throws {
    let payload = Data("a blob fetched by hash alone".utf8)
    let transport = MeteredTransport(body: payload)
    let client = try meteredClient(transport)

    let file = try await client.blobFile(hash: ContentHash.blob(payload), name: "doc.pdf")

    defer { try? FileManager.default.removeItem(at: file) }

    #expect(transport.kept == [CloudClient.blobSizeLimit])
}

/// An older adapter implements only the unbounded operations.
private final class UnboundedAdapter: BlobFetching, HTTPTransporting {
    /// How many unbounded downloads were started.
    let transfers = Mutex(0)

    /// Counts the unbounded download and writes a one-byte file.
    func download(
        _ request: URLRequest, onProgress: @escaping TransferProgress
    ) async throws -> (URL, HTTPURLResponse) {
        transfers.withLock { $0 += 1 }
        let file = try ScratchFile.write(Data([1]))
        onProgress(1, 1)
        return (file, HTTPURLResponse.fake(for: request))
    }

    /// Records an issue: a bounded request must not reach this call.
    func blob(hash: String, name: String, verify: Bool) async throws -> Data {
        Issue.record("A bounded request reached blob()")
        return Data()
    }

    /// Records an issue: a bounded request must not start an unbounded transfer.
    func blobFile(hash: String, name: String, onProgress: @escaping TransferProgress) async throws -> URL {
        Issue.record("A bounded request started an unbounded transfer")
        throw CancellationError()
    }

    /// Records an issue: a bounded request must not reach the wire.
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        Issue.record("A bounded request reached the wire")
        throw CancellationError()
    }
}

/// Calls the bounded `blobFile` and `download` on an adapter that implements
/// only the unbounded operations and expects `BoundedDownloadUnavailable`
/// from each, with no unbounded call made.
@Test("Adapters without a byte ceiling refuse before starting a download")
func aBoundedCallCannotFallBackToUnboundedIO() async throws {
    let adapter = UnboundedAdapter()
    let source: any BlobFetching = adapter
    await #expect(throws: BoundedDownloadUnavailable.self) {
        _ = try await source.blobFile(hash: "file", name: "doc.pdf", expecting: 10) { _, _ in }
    }
    let transport: any HTTPTransporting = adapter
    let url = try #require(URL(string: "https://example.invalid/test"))
    await #expect(throws: BoundedDownloadUnavailable.self) {
        _ = try await transport.download(URLRequest(url: url), limitBytes: 10) { _, _ in }
    }
}

/// Runs `CloudClient.blobFile` with and without a declared size over an
/// unbounded-only adapter and expects `BoundedDownloadUnavailable` for each.
/// The only transfer the adapter records is the one made directly on it.
@Test("Both CloudClient file operations require a bounded transport")
func bothFileOperationsRequireABoundedTransport() async throws {
    let adapter = UnboundedAdapter()
    let transport: any HTTPTransporting = adapter
    let url = try #require(URL(string: "https://example.invalid/test"))
    let (file, _) = try await transport.download(URLRequest(url: url)) { _, _ in }

    defer { try? FileManager.default.removeItem(at: file) }
    #expect(try Data(contentsOf: file) == Data([1]))
    #expect(adapter.transfers.withLock { $0 } == 1)

    let secrets = InMemorySecrets()
    try secrets.save("device", as: .deviceToken)
    try secrets.save(syntheticToken(claims: #"{"exp":4102444800}"#), as: .userToken)
    let client = CloudClient(transport: adapter, tokens: TokenProvider(transport: adapter, secrets: secrets))
    let progress: TransferProgress = { _, _ in Issue.record("An unsupported transfer reported progress") }
    await #expect(throws: BoundedDownloadUnavailable.self) {
        _ = try await client.blobFile(hash: "file", name: "doc.pdf", onProgress: progress)
    }
    await #expect(throws: BoundedDownloadUnavailable.self) {
        _ = try await client.blobFile(hash: "file", name: "doc.pdf", expecting: 10, onProgress: progress)
    }
    #expect(adapter.transfers.withLock { $0 } == 1)
}

/// Finishes a download of 11 bytes against a 10-byte ceiling, with and
/// without an earlier progress report. Expects `oversizedResponse`, a second
/// completion ignored, and the downloaded file left in place.
@Test("The final size is checked before file ownership passes to the caller", arguments: [false, true])
func finalSizeIsCheckedAndLateCompletionIgnored(refuseOnProgress: Bool) async throws {
    let router = DownloadRouter()
    let session = URLSession(configuration: .ephemeral)

    defer { session.invalidateAndCancel() }

    let url = try #require(URL(string: "https://example.invalid/test"))
    let task = session.downloadTask(with: url)
    let location = try ScratchFile.write(Data(count: 11))

    defer { try? FileManager.default.removeItem(at: location) }

    let response = HTTPURLResponse.fake(for: URLRequest(url: url))

    await #expect(throws: CloudError.oversizedResponse(bytes: 11, limit: 10)) {
        let _: (URL, HTTPURLResponse) = try await withCheckedThrowingContinuation { continuation in
            let registered = router.register(
                task.taskIdentifier, ceiling: .init(limitBytes: 10), onProgress: { _, _ in }, outcome: continuation)
            #expect(registered)

            if refuseOnProgress {
                router.urlSession(
                    session, downloadTask: task, didWriteData: 11, totalBytesWritten: 11, totalBytesExpectedToWrite: -1)
            }

            router.finishFile(task.taskIdentifier, at: location, response: response)
            router.finishFile(task.taskIdentifier, at: location, response: response)
        }
    }
    #expect(FileManager.default.fileExists(atPath: location.path))
}

/// Runs a download from a task that is already cancelled, on a session whose
/// delegate queue is suspended so that no callback can be delivered. Expects
/// the run to finish on its own, as `URLError.cancelled`: a task cancelled
/// before it was registered is refused at registration and failed in place,
/// because the `didCompleteWithError` its cancel brings can come before a
/// waiter is filed, or with none, and so cannot be what wakes the caller.
@Test("A download cancelled before registration needs no delegate callback")
func aDownloadCancelledBeforeRegistrationFinishesAlone() async throws {
    let router = DownloadRouter()
    let queue = OperationQueue()
    queue.isSuspended = true
    let session = URLSession(configuration: .ephemeral, delegate: router, delegateQueue: queue)

    defer {
        queue.isSuspended = false
        session.invalidateAndCancel()
    }

    let completed = Mutex(false)
    let run = Task {
        withUnsafeCurrentTask { $0?.cancel() }

        defer { completed.withLock { $0 = true } }

        return try await router.run(
            URLRequest(url: URL.constant("https://example.invalid/file")),
            ceiling: DownloadCeiling(limitBytes: 8),
            onProgress: { _, _ in },
            in: session
        )
    }
    await until("pre-cancellation to finish without a delegate", within: 2) { completed.withLock { $0 } }
    queue.isSuspended = false
    await #expect {
        _ = try await run.value
    } throws: { error in
        (error as? URLError)?.code == .cancelled
    }
}
