// Copyright 2026 ALTESSA SOLUTIONS INC.
// Use of this source code is governed by an MIT-style license that can be
// found in the LICENSE file.

import Foundation
import Synchronization

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// The upload sender: progress reports while the body goes out.
///
/// Built like `DownloadRouter` and for the same reasons — a delegate is the
/// only way `URLSession` reports progress, and every mutable field sits under
/// a `Mutex` so `Sendable` is honest here rather than asserted.
final class UploadSender: NSObject, URLSessionTaskDelegate, Sendable {

    /// Pass each redirect through `followRedirect`, which decides whether the request may follow it.
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(followRedirect(response, to: request, on: task))
    }
    /// The continuation that delivers the response of the upload.
    private typealias Outcome = CheckedContinuation<(Data, HTTPURLResponse), any Error>

    /// Receives upload progress.
    private let onProgress: TransferProgress
    /// The continuation of the upload in flight, taken when it finishes.
    private let waiting = Mutex<Outcome?>(nil)

    /// Create a sender that reports progress to `onProgress`.
    init(onProgress: @escaping TransferProgress) {
        self.onProgress = onProgress
        super.init()
    }

    /// Upload `file` as the body of `request` on `session` and return the reply.
    func run(
        _ request: URLRequest,
        fromFile file: URL,
        in session: URLSession
    ) async throws -> (Data, HTTPURLResponse) {
        // The completion handler carries the response; the delegate carries
        // the progress. Both are needed, and they do not conflict.
        let task = session.uploadTask(with: request, fromFile: file) { [self] data, response, error in

            if let error {
                finish(.failure(error))
            } else if let http = response as? HTTPURLResponse {
                finish(.success((data ?? Data(), http)))
            } else {
                finish(.failure(CloudError.malformedResponse("response is not HTTP")))
            }
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                waiting.withLock { $0 = continuation }
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }

    /// Wake the waiter exactly once.
    private func finish(_ result: Result<(Data, HTTPURLResponse), any Error>) {
        let continuation = waiting.withLock { held -> Outcome? in

            defer { held = nil }

            return held
        }
        continuation?.resume(with: result)
    }

    /// Report how many bytes have been sent.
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
