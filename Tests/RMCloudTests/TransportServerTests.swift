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

// The production transport with a server under it.
//
// Everything else in the suite reaches `CloudClient` through a double standing
// in for `HTTPTransporting`, which is the right seam for the protocol and the
// wrong one for this file: a double answers from a fixture and so steps over
// every line that exists because the answer came off a socket. The ceiling that
// stops a body mid-flight, the progress that has to be reported more than once
// to be worth reporting, the temporary file that lives only until a delegate
// method returns, the reply that is not HTTP at all — none of them are things a
// double has.
//
// So these run `URLSessionTransport` and `DownloadRouter` themselves, over a
// loopback HTTP server that answers from a script. Each test owns its listener.

// MARK: - What a small request does with what it is handed

/// Serves a body one byte over `bodyLimit` through a live session and expects
/// `oversizedResponse`. Thirty-two megabytes is far past anything the protocol
/// sends, and only a double had crossed it before, which proved the client's
/// reaction and not the transport's rule.
@Test("A body past the ceiling is refused rather than carried upwards")
func aBodyPastTheCeilingIsRefused() async throws {
    let server = try ScriptedServer()

    defer { server.stop() }

    let over = URLSessionTransport.bodyLimit + 1
    let url = server.expect(.init(chunks: [Data(count: over)]))
    let session = server.session()

    defer { session.finishTasksAndInvalidate() }

    await #expect(throws: CloudError.oversizedResponse(bytes: over, limit: URLSessionTransport.bodyLimit)) {
        _ = try await URLSessionTransport(session: session).send(URLRequest(url: url))
    }
}

/// Checks an oversized 503 body through `checkedResponse` and expects
/// `oversizedResponse`, with the logging callback first told the status and the
/// body size.
@Test("An oversized buffered response reaches the wire log before it is refused")
func oversizedResponseIsLogged() {
    let request = URLRequest(url: URL.constant("https://sync.invalid/blob"))
    let response = HTTPURLResponse.fake(503, for: request)
    let over = URLSessionTransport.bodyLimit + 1
    var recordedStatus: Int?
    var recordedSize: Int?

    #expect(throws: CloudError.oversizedResponse(bytes: over, limit: URLSessionTransport.bodyLimit)) {
        _ = try URLSessionTransport.checkedResponse(Data(count: over), response, for: request) { http, body, _ in
            recordedStatus = http.statusCode
            recordedSize = body?.count
        }
    }
    #expect(recordedStatus == 503)
    #expect(recordedSize == over)
}

/// Serves a body of exactly `bodyLimit` bytes and expects the whole body with
/// status 200, since a ceiling that refuses everything is not a ceiling.
@Test("A body at the ceiling is still answered")
func aBodyAtTheCeilingIsAnswered() async throws {
    let server = try ScriptedServer()

    defer { server.stop() }

    let url = server.expect(.init(chunks: [Data(count: URLSessionTransport.bodyLimit)]))
    let session = server.session()

    defer { session.finishTasksAndInvalidate() }

    let (data, response) = try await URLSessionTransport(session: session).send(URLRequest(url: url))
    #expect(data.count == URLSessionTransport.bodyLimit)
    #expect(response.statusCode == 200)
}

/// A reply with an invalid HTTP/1.1 status line. Invalid HTTP bytes fail in
/// URLSession before a response object exists, and plain text could be accepted
/// as an HTTP/0.9 body, so only a bad status line forces a parsing failure on
/// every backend. The Apple-only synthetic response tests cover the cast.
private let invalidHTTPReply = Data("HTTP/1.1 not-a-status\r\n\r\na reply".utf8)

/// Sends a request to a server that does not answer in HTTP and expects a
/// transport error from the request transport.
@Test("A reply that never becomes HTTP is refused by the request transport")
func invalidHTTPBytesAreRefused() async throws {
    let server = try ScriptedServer()

    defer { server.stop() }

    let url = server.expect(.init(isHTTP: false, chunks: []))
    let session = server.session()

    defer { session.finishTasksAndInvalidate() }

    let error = await #expect(throws: CloudError.self) {
        _ = try await URLSessionTransport(session: session).send(URLRequest(url: url))
    }

    guard case .transport = error else {
        Issue.record("a reply with no HTTP answer came back as \(String(describing: error))")
        return
    }
}

// MARK: - What a download does while it is still arriving

/// Serialised because they share the one thing this file cannot make copies of:
/// the process's own scheduling. Each has a live `URLSession` reporting from its
/// own threads, and several of them at once turn "the second report arrived" —
/// which is what half of these assert — into a question about machine load.
@Suite("A download, over the delegate that carries it", .serialized)
struct DownloadDelegateTests {
    /// Eight chunks, so that "reported more than once" is a thing the handler
    /// can actually offer.
    static let chunk = 64 << 10
    /// The pieces of the body the server sends.
    static let chunks = Array(repeating: Data(count: chunk), count: 8)
    /// The total length of the body, in bytes.
    static let bodyLength = Int64(chunk * 8)

    /// Starts a download against a parked server, cancels the task and expects
    /// the server to see the connection stop and the caller to get a cancelled
    /// `URLError`. This is the one operation whose cancellation handler lives in a
    /// different type, and a broken one is invisible because the caller returns
    /// either way while the bytes keep arriving.
    @Test("A download the caller gave up on is taken off the wire")
    func aCancelledDownloadIsTakenOffTheWire() async throws {
        let server = try ScriptedServer()

        defer { server.stop() }

        let url = server.expect(.init(parks: true))
        let router = DownloadRouter()
        let session = server.session(delegate: router)

        defer { session.finishTasksAndInvalidate() }

        let asking = Task {
            try await router.run(
                URLRequest(url: url),
                ceiling: DownloadCeiling(limitBytes: .max),
                onProgress: { _, _ in },
                in: session
            )
        }
        await until("the request to reach the wire") { server.reached(url) }
        asking.cancel()

        #expect(await server.stops(url), "the download was abandoned rather than cancelled")
        let error = await settled(asking)
        #expect((error as? URLError)?.code == .cancelled)
    }

    /// Serves an undeclared body of eight chunks against a ceiling just over one
    /// chunk, with the server stalling after the second. Expects `oversizedResponse`
    /// naming the limit, the server to see the stop and not all chunks delivered.
    /// The ceiling is checked while bytes arrive, since a check on a finished file
    /// comes after the container is already filled.
    @Test("A body running past the ceiling is refused and the bytes stopped")
    func aBodyRunningPastTheCeilingIsStopped() async throws {
        let server = try ScriptedServer()

        defer { server.stop() }

        // Undeclared, so the refusal can only come from what actually arrived.
        // The ceiling is crossed by the second piece; after it the server
        // holds the rest until the refusal lands, so the assertion below is
        // about the refusal reaching the wire, not about winning a race
        // against a metronome.
        let url = server.expect(
            .init(declaresLength: false, chunks: Self.chunks, stallsUntilStopped: 2)
        )
        let router = DownloadRouter()
        let session = server.session(delegate: router)

        defer { session.finishTasksAndInvalidate() }

        let limit = Int64(Self.chunk) + 1
        let error = await #expect(throws: CloudError.self) {
            _ = try await router.run(
                URLRequest(url: url),
                ceiling: DownloadCeiling(limitBytes: limit),
                onProgress: { _, _ in },
                in: session
            )
        }

        guard case .oversizedResponse(let bytes, let refusedAt) = error else {
            Issue.record("an overrunning body came back as \(String(describing: error))")
            return
        }
        #expect(refusedAt == Int(limit))
        #expect(Int64(bytes) > limit, "the refusal named a size that was within the ceiling")

        #expect(await server.stops(url), "the refusal did not reach the wire")
        #expect(
            server.delivered(url) < Self.chunks.count,
            "the body ran to the end after the caller had been told no"
        )
    }

    /// Serves eight chunks with a declared length over a ceiling of two chunks and
    /// expects `oversizedResponse` naming the declared length, with no progress
    /// reported. Only the declaration can account for the refusal, so it makes the
    /// refusal free.
    @Test("A declared length past the ceiling is refused before any of it arrives")
    func aDeclaredLengthIsRefusedBeforeTheBody() async throws {
        let server = try ScriptedServer()

        defer { server.stop() }

        let url = server.expect(.init(chunks: Self.chunks))
        let router = DownloadRouter()
        let session = server.session(delegate: router)

        defer { session.finishTasksAndInvalidate() }

        let reports = Mutex<[(Int64, Int64)]>([])
        // Above a chunk, so nothing that has actually arrived can account for
        // the refusal: only the declaration can.
        let limit = Int64(Self.chunk) * 2
        let error = await #expect(throws: CloudError.self) {
            _ = try await router.run(
                URLRequest(url: url),
                ceiling: DownloadCeiling(limitBytes: limit),
                onProgress: { written, expected in reports.withLock { $0.append((written, expected)) } },
                in: session
            )
        }
        #expect(
            error == .oversizedResponse(bytes: Int(Self.bodyLength), limit: Int(limit)),
            "the refusal was made on the bytes that had arrived, not on the length declared"
        )
        #expect(reports.withLock { $0 }.isEmpty, "a refused download still drove a progress bar")
    }

    /// Downloads eight chunks and expects more than one progress report, counts
    /// that never go backwards, a final count of the whole body and the declared
    /// length in every report.
    @Test("A download reports its progress while it arrives, not once at the end")
    func aDownloadReportsWhileItArrives() async throws {
        let server = try ScriptedServer()

        defer { server.stop() }

        let url = server.expect(.init(chunks: Self.chunks))
        let router = DownloadRouter()
        let session = server.session(delegate: router)

        defer { session.finishTasksAndInvalidate() }

        let reports = Mutex<[(Int64, Int64)]>([])
        let (file, _) = try await router.run(
            URLRequest(url: url),
            ceiling: DownloadCeiling(limitBytes: .max),
            onProgress: { written, expected in reports.withLock { $0.append((written, expected)) } },
            in: session
        )

        defer { try? FileManager.default.removeItem(at: file) }

        let seen = reports.withLock { $0 }
        #expect(seen.count > 1, "the whole download was reported in one go: \(seen)")
        #expect(seen.map(\.0) == seen.map(\.0).sorted(), "the count of arrived bytes went backwards")
        #expect(seen.last?.0 == Self.bodyLength)
        #expect(seen.allSatisfy { $0.1 == Self.bodyLength }, "the declared length was not passed on")
    }

    /// Downloads a body with no declared length and expects every progress report
    /// to carry a total of 0 instead of -1, and the final count to be the whole
    /// body.
    @Test("An undeclared length is reported as no total rather than as a negative one")
    func anUndeclaredLengthIsReportedAsNoTotal() async throws {
        let server = try ScriptedServer()

        defer { server.stop() }

        let url = server.expect(.init(declaresLength: false, chunks: Self.chunks))
        let router = DownloadRouter()
        let session = server.session(delegate: router)

        defer { session.finishTasksAndInvalidate() }

        let reports = Mutex<[(Int64, Int64)]>([])
        let (file, _) = try await router.run(
            URLRequest(url: url),
            ceiling: DownloadCeiling(limitBytes: .max),
            onProgress: { written, expected in reports.withLock { $0.append((written, expected)) } },
            in: session
        )

        defer { try? FileManager.default.removeItem(at: file) }

        let seen = reports.withLock { $0 }
        #expect(!seen.isEmpty)
        #expect(seen.allSatisfy { $0.1 == 0 }, "an undeclared length was passed on as it arrived: \(seen)")
        #expect(seen.last?.0 == Self.bodyLength)
    }

    /// Downloads a small body, waits 200 ms and expects status 200 and a file
    /// that still exists and holds the body. URLSession deletes its staged file
    /// when `didFinishDownloadingTo` returns, so a download that did not claim the
    /// file would hand back a path to nothing, only sometimes.
    @Test("A finished download hands over a file that outlives the delegate")
    func aFinishedDownloadHandsOverAFileThatLives() async throws {
        let server = try ScriptedServer()

        defer { server.stop() }

        let body = Data("the contents of an original".utf8)
        let url = server.expect(.init(chunks: [body]))
        let router = DownloadRouter()
        let session = server.session(delegate: router)

        defer { session.finishTasksAndInvalidate() }

        let (file, response) = try await router.run(
            URLRequest(url: url),
            ceiling: DownloadCeiling(limitBytes: .max),
            onProgress: { _, _ in },
            in: session
        )

        defer { try? FileManager.default.removeItem(at: file) }

        // Slept rather than polled: what is waited for is the staged file being
        // taken away, and an unclaimed one is taken away at a moment nothing out
        // here can observe. A condition that is true now and false in a
        // millisecond cannot be spun on — it has to be outlived.
        try await Task.sleep(for: .milliseconds(200))

        #expect(response.statusCode == 200)
        #expect(FileManager.default.fileExists(atPath: file.path()), "the file went with the delegate")
        #expect(try Data(contentsOf: file) == body)
    }

    /// Serves a 100-byte Content-Length with a 10-byte body and expects a
    /// transport error from the download router. A socket cannot make a non-HTTP
    /// `URLResponse`, and closing before the declared body arrives makes the
    /// reply unusable on every backend.
    @Test("A reply that breaks off in the body is refused by the download transport")
    func aDownloadBodyThatBreaksOffIsRefused() async throws {
        let server = try ScriptedServer()

        defer { server.stop() }

        let url = server.expect(
            .init(
                status: 200,
                isHTTP: true,
                chunks: [Data("short body".utf8)],
                headers: ["Content-Length": "100"]
            ))
        let router = DownloadRouter()
        let session = server.session(delegate: router)

        defer { session.finishTasksAndInvalidate() }

        let error = await #expect(throws: CloudError.self) {
            _ = try await router.run(
                URLRequest(url: url),
                ceiling: DownloadCeiling(limitBytes: .max),
                onProgress: { _, _ in },
                in: session
            )
        }

        guard case .transport = error else {
            Issue.record("a download with an incomplete body came back as \(String(describing: error))")
            return
        }
    }
}

// MARK: - Waiting

/// What a task came back with, or `nil` if it came back with nothing.
///
/// `await task.value` would do were these tests about anything else. They are
/// about a cancellation reaching a live `URLSession` task, and a cancellation
/// handler that has stopped working leaves the continuation unresumed for good:
/// awaited directly, the broken case hangs the whole run instead of failing it.
private func settled<T: Sendable>(_ task: Task<T, any Error>) async -> (any Error)? {
    let held = Mutex<(done: Bool, error: (any Error)?)>((false, nil))
    let watching = Task {
        do {
            _ = try await task.value
            held.withLock { $0 = (true, nil) }
        } catch {
            held.withLock { $0 = (true, error) }
        }
    }
    await until("the request to come back") { held.withLock { $0.done } }
    watching.cancel()
    return held.withLock { $0.error }
}

/// Uploads a file to a server that answers with a body one byte over
/// `bodyLimit` and expects `oversizedResponse`.
@Test("File uploads apply the in-memory limit to their reply")
func uploadReplySizeLimit() async throws {
    let server = try ScriptedServer()

    defer { server.stop() }

    let over = URLSessionTransport.bodyLimit + 1
    let url = server.expect(.init(chunks: [Data(count: over)]))
    let file = try ScratchFile.write(Data([1]))

    defer { try? FileManager.default.removeItem(at: file) }

    var request = URLRequest(url: url)
    request.httpMethod = "PUT"
    await #expect(throws: CloudError.oversizedResponse(bytes: over, limit: URLSessionTransport.bodyLimit)) {
        _ = try await URLSessionTransport().upload(request, fromFile: file, onProgress: { _, _ in })
    }
}
