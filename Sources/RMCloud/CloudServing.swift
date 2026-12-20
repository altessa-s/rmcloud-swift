// Copyright 2026 ALTESSA SOLUTIONS INC.
// Use of this source code is governed by an MIT-style license that can be
// found in the LICENSE file.

import Foundation

/// The adapter cannot enforce a byte limit while receiving a file.
public struct BoundedDownloadUnavailable: Error, Sendable {
    /// Create the error.
    public init() {}
}

/// Bytes by hash, and nothing else.
///
/// Split out because whoever feeds a renderer wants exactly this: the two
/// ways of fetching a blob, with no root, no index and no way to write. A
/// drawing path that cannot name `putRoot` cannot call it by accident.
public protocol BlobFetching: Sendable {
    /// Fetch a blob by hash, optionally checking its checksum.
    func blob(hash: String, name: String, verify: Bool) async throws -> Data

    /// Download a blob to a temporary file, reporting progress.
    func blobFile(
        hash: String,
        name: String,
        onProgress: @escaping TransferProgress
    ) async throws -> URL

    /// The same, with the length the caller's index record declares, so that a
    /// response running past it is stopped rather than diagnosed afterwards.
    /// An original goes to disk, and nothing above the transport can refuse
    /// bytes that have already landed there.
    func blobFile(
        hash: String,
        name: String,
        expecting size: Int64,
        onProgress: @escaping TransferProgress
    ) async throws -> URL
}

/// The cloud as the library talks to it: the root, the indexes, the blobs.
///
/// The production client is an actor with retries and tokens behind it.
/// Tests and the composition root pass this port so the packages above do
/// not have to name that actor.
public protocol CloudServing: BlobFetching {
    /// Read the current root pointer.
    func root() async throws -> CloudRoot

    /// Read and decode the index stored under `hash`.
    func index(hash: String, name: String) async throws -> DocumentIndex

    /// Read the root pointer and the index it points to.
    func rootIndex() async throws -> (root: CloudRoot, index: DocumentIndex)

    /// Store `data` and return its hash.
    func upload(_ data: Data, name: String, contentType: String?) async throws -> String

    /// Store the file at `file` and return its hash, reporting progress.
    func upload(
        contentsOf file: URL,
        name: String,
        onProgress: @escaping TransferProgress
    ) async throws -> String

    /// The generation the server settled on. Discardable as on the client
    /// itself: a caller that has nothing else to write is done with it.
    @discardableResult
    func putRoot(hash: String, generation: Int64, broadcast: Bool) async throws -> Int64
}

/// Conveniences over the full blob calls.
extension BlobFetching {
    /// Fetch a blob and verify its checksum.
    public func blob(hash: String, name: String) async throws -> Data {
        try await blob(hash: hash, name: name, verify: true)
    }

    /// Download a blob to a temporary file without progress reports.
    public func blobFile(hash: String, name: String) async throws -> URL {
        try await blobFile(hash: hash, name: name, onProgress: { _, _ in })
    }

    /// Adapters that can enforce the declared size implement this operation.
    /// Other adapters refuse before starting the transfer.
    public func blobFile(
        hash: String,
        name: String,
        expecting size: Int64,
        onProgress: @escaping TransferProgress
    ) async throws -> URL {
        throw BoundedDownloadUnavailable()
    }
}

/// Conveniences over the full upload and root calls.
extension CloudServing {
    /// Store `data` without a content type.
    public func upload(_ data: Data, name: String) async throws -> String {
        try await upload(data, name: name, contentType: nil)
    }

    /// Store a file without progress reports.
    public func upload(contentsOf file: URL, name: String) async throws -> String {
        try await upload(contentsOf: file, name: name, onProgress: { _, _ in })
    }

    /// Move the root to `hash` and tell other devices.
    @discardableResult
    public func putRoot(hash: String, generation: Int64) async throws -> Int64 {
        try await putRoot(hash: hash, generation: generation, broadcast: true)
    }
}

/// The client is the production implementation of the protocol.
extension CloudClient: CloudServing {}
