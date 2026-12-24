// Copyright 2026 ALTESSA SOLUTIONS INC.
// Use of this source code is governed by an MIT-style license that can be
// found in the LICENSE file.

import Foundation

/// What a document's metadata means to the library, decoded once behind the
/// wire format.
///
/// This is what crosses the package boundary in `DocumentMetadata`'s place:
/// the wire's own field names (`parent`, `type`, a timestamp as a string of
/// milliseconds) and its `Decodable` conformance stay inside `RMCloud`, and
/// only the fields a caller reasons about leave, already resolved.
public struct DocumentState: Sendable {
    /// The name shown to the user.
    public let visibleName: String
    /// The ID of the containing folder, empty for the root.
    public let parentID: String?
    /// Whether the item is a folder.
    public let isFolder: Bool
    /// Whether the item is a template.
    public let isTemplate: Bool
    /// Whether the item sits in the trash.
    public let isTrashed: Bool
    /// The deletion flag stored in the metadata, when present.
    public let deleted: Bool?
    /// Whether the item is pinned, when the metadata says so.
    public let pinned: Bool?
    /// When the item was last changed.
    public let modifiedDate: Date
    /// When the item was created, when the metadata says so.
    public let createdDate: Date?

    /// Decoding a `<uuid>.metadata` file's bytes — the one door out. There is
    /// no public initializer, so a `DocumentState` only ever comes from bytes
    /// the cloud actually sent.
    public static func decode(_ data: Data) throws -> DocumentState {
        let metadata = try JSONDecoder().decode(DocumentMetadata.self, from: data)
        return DocumentState(
            visibleName: metadata.visibleName,
            parentID: metadata.parentID,
            isFolder: metadata.isFolder,
            isTemplate: metadata.isTemplate,
            isTrashed: metadata.isTrashed,
            deleted: metadata.deleted,
            pinned: metadata.pinned,
            modifiedDate: metadata.modifiedDate,
            createdDate: metadata.createdDate
        )
    }
}
