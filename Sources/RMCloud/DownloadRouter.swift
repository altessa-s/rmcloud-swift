// Copyright 2026 ALTESSA SOLUTIONS INC.
// Use of this source code is governed by an MIT-style license that can be
// found in the LICENSE file.

import Foundation
import Synchronization

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// The download delegate: progress reports, ceilings and finished files, for
/// every download in the process.
///
/// A class is needed because `URLSession` reports through a delegate, and one
/// instance because the session is one — the reports are sorted out by
/// `taskIdentifier`, which is unique among a session's live tasks. All the
/// mutable state is under a `Mutex`, so `Sendable` here is honest, without
/// `@unchecked`.
///
/// Internal rather than private for the same reason as `session` above: this is
/// where the whole of the download lives — the ceiling, the progress and the
/// claim — and the only way a test reaches it is by handing it a session of its
/// own with a `URLProtocol` under it. `downloads` cannot be that session; it is
/// process-wide by design, and `URLProtocol.registerClass` does not reach a
/// session built from a configuration of its own — such a request goes to
/// DNS and comes back `-1003`.
final class DownloadRouter: NSObject, URLSessionDownloadDelegate, Sendable {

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
    /// The continuation that delivers the downloaded file and its response.
    typealias Outcome = CheckedContinuation<(URL, HTTPURLResponse), any Error>

    /// What one download in flight is waiting on.
    private struct Waiting {
        /// The size limit applied to this download.
        let ceiling: DownloadCeiling
        /// Receives progress reports.
        let onProgress: TransferProgress
        /// Resumed once with the file or the failure.
        let outcome: Outcome
    }

    /// The downloads in flight, keyed by task identifier.
    private let waiting = Mutex<[Int: Waiting]>([:])

    /// Download and wait. Cancellation of the task passes straight through:
    /// `URLSession` answers it with an error, and that is what we hand
    /// upwards.
    func run(
        _ request: URLRequest,
        ceiling: DownloadCeiling,
        onProgress: @escaping TransferProgress,
        in session: URLSession
    ) async throws -> (URL, HTTPURLResponse) {
        let task = session.downloadTask(with: request)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                // Filed before the task is started, so that no report can
                // arrive before there is anybody to hand it to.
                if register(task.taskIdentifier, ceiling: ceiling, onProgress: onProgress, outcome: continuation) {
                    task.resume()
                } else {
                    // Resumed here and not by the delegate: the
                    // `didCompleteWithError` (-999) that the cancel brings can
                    // arrive before a waiter would be filed, or find none, so
                    // the delegate cannot be relied on to deliver it.
                    task.cancel()
                    continuation.resume(throwing: URLError(.cancelled))
                }
            }
        } onCancel: {
            if waiting.withLock({ $0[task.taskIdentifier] != nil }) { task.cancel() }
        }
    }

    /// Record a download so the delegate callbacks can find it, and say
    /// whether it was recorded.
    ///
    /// The check for cancellation is made under the same lock as the filing.
    /// Cancellation can run before registration, and the cancellation handler
    /// only cancels a task it finds in the table; a task cancelled before it
    /// was filed is therefore refused here, and its caller fails it itself,
    /// rather than starting a download nobody will ever stop.
    func register(
        _ task: Int,
        ceiling: DownloadCeiling,
        onProgress: @escaping TransferProgress,
        outcome: Outcome
    ) -> Bool {
        waiting.withLock { waiters in
            guard !Task.isCancelled else { return false }

            waiters[task] = Waiting(ceiling: ceiling, onProgress: onProgress, outcome: outcome)
            return true
        }
    }

    /// Wake one waiter exactly once: success comes from
    /// `didFinishDownloadingTo`, an error from `didCompleteWithError`, and on
    /// a successful download both are called.
    private func finish(_ task: Int, _ result: Result<(URL, HTTPURLResponse), any Error>) {
        let waiter = waiting.withLock { $0.removeValue(forKey: task) }
        waiter?.outcome.resume(with: result)
    }

    /// Report progress and stop the task once it goes past the ceiling.
    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        // The continuation is deliberately left where it is: a copy of it
        // taken out here alongside the one in the table would be a second
        // chance to resume it, and resuming twice traps.
        let waiter = waiting.withLock { held -> (DownloadCeiling, TransferProgress)? in
            held[downloadTask.taskIdentifier].map { ($0.ceiling, $0.onProgress) }
        }

        guard let (ceiling, onProgress) = waiter else { return }

        if let refusal = ceiling.refusal(
            written: totalBytesWritten,
            expected: totalBytesExpectedToWrite
        ) {
            // Cancelling is what stops the bytes — a delegate cannot refuse a
            // download by returning — and it takes the part-written file with
            // it. The `didCompleteWithError` that the cancellation brings
            // along finds no waiter and does nothing.
            finish(downloadTask.taskIdentifier, .failure(refusal))
            downloadTask.cancel()
            return
        }

        onProgress(totalBytesWritten, max(totalBytesExpectedToWrite, 0))
    }

    /// Hand the finished file to `finishFile`.
    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        finishFile(downloadTask.taskIdentifier, at: location, response: downloadTask.response)
    }

    /// Finish the download for `task` with the file at `location`, or a failure if the response is not usable.
    func finishFile(_ task: Int, at location: URL, response: URLResponse?) {
        // A late delegate callback leaves the URLSession-owned file in place.
        guard let waiter = waiting.withLock({ $0.removeValue(forKey: task) }) else { return }

        do {
            guard let response = response as? HTTPURLResponse else {
                throw CloudError.malformedResponse("response is not HTTP")
            }

            let attributes = try FileManager.default.attributesOfItem(atPath: location.path)

            guard let size = attributes[.size] as? NSNumber else {
                throw CloudError.malformedResponse("download has no file size")
            }

            if let refusal = waiter.ceiling.refusal(written: size.int64Value, expected: response.expectedContentLength)
            {
                throw refusal
            }

            waiter.outcome.resume(returning: (try ScratchFile.claim(location), response))
        } catch {
            waiter.outcome.resume(throwing: error)
        }
    }

    /// Fail the download when the task ends with an error.
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: (any Error)?
    ) {
        guard let error else { return }

        // Named, not logged: a wire-log write from this delegate deadlocks on
        // Linux, and the naming is what callers branch on.
        let named = (error as? URLError).map(transportFailure) ?? error
        finish(task.taskIdentifier, .failure(named))
    }
}
