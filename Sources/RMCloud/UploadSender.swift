// Copyright 2026 ALTESSA SOLUTIONS INC.
// Use of this source code is governed by an MIT-style license that can be
// found in the LICENSE file.

import Foundation
import Synchronization

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// A bounded response reader for data and file-upload tasks.
/// Uploads also report progress while the body goes out.
///
/// Built like `DownloadRouter` and for the same reasons — a delegate is the
/// only way `URLSession` reports progress, and every mutable field sits under a
/// `Mutex` so `Sendable` is honest here rather than asserted.
final class UploadSender: NSObject, URLSessionDataDelegate, Sendable {
    /// The continuation a caller waits on for the whole reply.
    private typealias Outcome = CheckedContinuation<(Data, HTTPURLResponse), any Error>

    /// Called with the bytes sent and the bytes expected as the body goes out.
    private let onProgress: TransferProgress
    /// What the delegate collects between the first byte and the completion.
    private struct State {
        /// The caller's continuation, set once the task is started.
        var waiting: Outcome?
        /// The reply body gathered so far.
        var data = Data()
        /// The first problem found, such as an oversized or non-HTTP reply.
        var failure: CloudError?
        /// Set when the calling task was cancelled, possibly before the request started.
        var cancelled = false
    }
    /// The collected state, guarded by a lock.
    private let state = Mutex(State())

    /// Creates a sender that reports upload progress to `onProgress`.
    init(onProgress: @escaping TransferProgress) {
        self.onProgress = onProgress
        super.init()
    }

    /// Decides whether a redirect is followed, through `followRedirect`.
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(followRedirect(response, to: request, on: task))
    }

    /// Runs the request, uploading `file` as the body when given, and returns the reply.
    /// Cancelling the caller cancels the task.
    func run(
        _ request: URLRequest,
        fromFile file: URL? = nil,
        in session: URLSession
    ) async throws -> (Data, HTTPURLResponse) {
        let task: URLSessionDataTask

        if let file {
            task = session.uploadTask(with: request, fromFile: file)
        } else {
            task = session.dataTask(with: request)
        }

        task.delegate = self
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let cancelled = state.withLock { held in
                    held.waiting = continuation
                    return held.cancelled
                }

                if cancelled { task.cancel() } else { task.resume() }
            }
        } onCancel: {
            let started = self.state.withLock { held in
                held.cancelled = true
                return held.waiting != nil
            }

            if started { task.cancel() }
        }
    }

    /// Appends a chunk of the reply, counting before appending: neither a missing nor a false
    /// Content-Length can make a reply allocate more than the response budget.
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let over = state.withLock { held in
            guard held.failure == nil else { return true }

            let count = held.data.count + data.count

            guard count <= URLSessionTransport.bodyLimit else {
                held.failure = .oversizedResponse(bytes: count, limit: URLSessionTransport.bodyLimit)
                return true
            }

            held.data.append(data)
            return false
        }

        if over { dataTask.cancel() }
    }

    /// Refuses a reply that is not HTTP or whose declared length is over the body limit before any body arrives.
    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        let failure: CloudError?

        if !(response is HTTPURLResponse) {
            failure = .malformedResponse("response is not HTTP")
        } else if response.expectedContentLength > Int64(URLSessionTransport.bodyLimit) {
            failure = .oversizedResponse(
                bytes: Int(clamping: response.expectedContentLength), limit: URLSessionTransport.bodyLimit
            )
        } else {
            failure = nil
        }

        state.withLock { $0.failure = failure }
        completionHandler(failure == nil ? .allow : .cancel)
    }

    /// Resumes the waiting caller with the reply, or with the first failure recorded, and resets the state.
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        let held = state.withLock { held in
            let result = held
            held = State()
            return result
        }

        if let failure = held.failure {
            held.waiting?.resume(throwing: failure)
        } else if let error {
            held.waiting?.resume(throwing: error)
        } else if let response = task.response as? HTTPURLResponse {
            held.waiting?.resume(returning: (held.data, response))
        } else {
            held.waiting?.resume(throwing: CloudError.malformedResponse("response is not HTTP"))
        }
    }

    /// Forwards the upload progress to the caller's closure.
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didSendBodyData bytesSent: Int64,
        totalBytesSent: Int64,
        totalBytesExpectedToSend: Int64
    ) {
        onProgress(totalBytesSent, totalBytesExpectedToSend)
    }
}
