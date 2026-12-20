// Copyright 2026 ALTESSA SOLUTIONS INC.
// Use of this source code is governed by an MIT-style license that can be
// found in the LICENSE file.

import Foundation
import RedactLog

#if canImport(CryptoKit)
    import CryptoKit
#else
    import Crypto
#endif

/// The schema version of an index file. We read both, we write only v4.
///
/// Frozen, for the reason given on `CloudError`: this framework ships in lockstep
/// with whatever links it, and an exhaustive `switch` in a consumer is the point.
@frozen
public enum SchemaVersion: String, Sendable, CaseIterable {
    /// The older index format.
    case v3 = "3"
    /// The newer index format.
    case v4 = "4"
}

/// Equality spelled out rather than synthesised.
///
/// `@frozen` lets a consumer compare two values directly, through the witness
/// the compiler derives — and that witness is internal, so it is absent from
/// this module's symbol table when RMCloud is linked as a binary framework.
/// The reference resolves in a release build, where the comparison is inlined,
/// and fails to link in a debug one. Declaring `==` here puts the comparison
/// behind an exported symbol, which costs nothing and keeps `@frozen`: a new
/// case must still break a consumer's build rather than fall into an
/// `@unknown default`.
extension SchemaVersion {
    /// Compare two versions by raw value.
    public static func == (lhs: SchemaVersion, rhs: SchemaVersion) -> Bool {
        lhs.rawValue == rhs.rawValue
    }
}

/// A line of the index: `hash:type:documentID:subfiles:size`.
public struct IndexEntry: Sendable, Hashable {
    /// The type of an ordinary file inside a document.
    public static let fileType = "0"
    /// A type value seen on document records on some accounts. Not a
    /// discriminator — `type` is an account property; see `isDocument`.
    public static let documentType = "80000000"

    /// The hash of the blob the entry refers to.
    public let hash: String
    /// The entry type.
    public let type: String
    /// The ID of the document the entry belongs to.
    public let documentID: String
    /// The number of subfiles.
    public let subfiles: Int
    /// The size in bytes.
    public let size: Int64

    /// Create an entry from its five fields.
    public init(hash: String, type: String, documentID: String, subfiles: Int, size: Int64) {
        self.hash = hash
        self.type = type
        self.documentID = documentID
        self.subfiles = subfiles
        self.size = size
    }

    /// The identifier's last component: `<page>.rm` out of
    /// `<document>/<page>.rm`.
    ///
    /// Page records inside a document index carry the document in front of
    /// them, so this is not always the identifier itself.
    public var fileName: String {
        documentID.split(separator: "/").last.map(String.init) ?? documentID
    }

    /// The extension of that name, empty when it has none.
    ///
    /// Spelled out here rather than borrowed from `NSString.pathExtension`,
    /// because this is the rule `isDocument` rests on and the two have to
    /// answer together. Taken from the last component on purpose: a dot in
    /// the part before the slash is part of a document's name, not an
    /// extension of the page's.
    ///
    /// Empty does not mean "a document" inside a document index — an
    /// attachment can sit there under a bare UUID beside the `<uuid>.rm` of
    /// the same name. Only the root index makes that promise.
    public var fileExtension: String {
        let name = fileName

        guard let dot = name.lastIndex(of: ".") else { return "" }

        return String(name[name.index(after: dot)...])
    }

    /// The last component without its extension — a page's own UUID, which is
    /// what `.content` names its pages by.
    public var fileBaseName: String {
        let name = fileName

        guard let dot = name.lastIndex(of: ".") else { return name }

        return String(name[..<dot])
    }

    /// A document in the root index, rather than a file inside one.
    ///
    /// By the shape of the identifier, not by `type`. That field is a
    /// property of the account and not of the record — both `0` and
    /// `80000000` have been seen on live accounts for the same kind of
    /// record — so a check on it answers differently for two users of the
    /// same build, which is the kind of bug that ships. A document is a
    /// bare UUID; a file inside one always carries an extension.
    public var isDocument: Bool { fileExtension.isEmpty }

    /// The name of a document's index file for the `rm-filename` header.
    /// Without the `.docSchema` extension the server answers 400.
    public var indexName: String { Self.indexName(forDocument: documentID) }

    /// The same name built from a bare document identifier — for callers
    /// that hold an `Item` rather than an index entry. One definition on
    /// purpose: the rule is enforced by the server (400 on any other name),
    /// and a second spelling of it would rot apart unnoticed.
    public static func indexName(forDocument documentID: String) -> String {
        "\(documentID).docSchema"
    }

    /// The entry as it appears in an index file.
    public var line: String {
        "\(hash):\(type):\(documentID):\(subfiles):\(size)"
    }
}

/// A parsed index file (`.docSchema`).
public struct DocumentIndex: Sendable, Hashable {
    /// The format of the index.
    public let schema: SchemaVersion
    /// The entries in file order.
    public let entries: [IndexEntry]

    /// Create an index from a format and its entries.
    public init(schema: SchemaVersion, entries: [IndexEntry]) {
        self.schema = schema
        self.entries = entries
    }

    /// A document file by extension: `<uuid>.metadata`, `<uuid>.pdf` and so on.
    public func entry(withExtension ext: String) -> IndexEntry? {
        entries.first { $0.fileExtension == ext }
    }
}

/// Parser for index files.
public enum IndexParser {
    /// Parsing an index file.
    ///
    /// The format: the first line is the schema version; for v4 the second
    /// line is `0:.:<number of records>:<total size>`; then one line per
    /// record.
    public static func parse(_ text: String) throws -> DocumentIndex {
        // Split at any line break, not at `\n` alone, and trimmed of newlines
        // as well as spaces: an index written with `\r\n` has to read the same
        // as one written with `\n`. Neither half of that is idle. A `String`
        // holds `\r\n` as one character, so a split on `\n` does not split it
        // at all and the whole file was one header; and `.whitespaces` leaves
        // a `\r` on, so the header then read as an unknown schema `4\r`.
        var lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            .lazy.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .makeIterator()

        guard let header = lines.next(), !header.isEmpty else {
            throw CloudError.malformedIndex(line: "", reason: "empty index")
        }

        guard let schema = SchemaVersion(rawValue: header) else {
            throw CloudError.unsupportedSchema(header)
        }

        var declared: Int?
        if schema == .v4 {
            // The count line, `0:<owner>:<count>:<size>`. Its shape is
            // checked, not merely its presence: `removeFirst` on whatever
            // stands second would eat the first real record the day the line
            // went missing, and the library would lose a document without a
            // word. In `.editing` that is worse than a display fault — the
            // writer re-serialises the very list it parsed and puts it back,
            // so a record eaten here would disappear from the cloud.
            let line = lines.next() ?? ""

            guard let count = countedRecords(in: line) else {
                throw CloudError.malformedIndex(
                    line: line,
                    reason: "expected a v4 count line of the form 0:<owner>:<count>:<size>"
                )
            }

            declared = count
        }

        var entries: [IndexEntry] = []

        while let line = lines.next() {
            if !line.isEmpty { entries.append(try parseEntry(line)) }
        }

        // A counter that disagrees with the real number of records is not
        // fatal: losing the whole library over it is worse than showing it as
        // it is. Silent it should not be either — nothing looked at this
        // number before, and it is the only witness there is to a record
        // having gone astray on the way here.
        if let declared, declared != entries.count {
            Log.cloud.error(
                "index declares \(declared, .public) records but carries \(entries.count, .public)"
            )
        }

        return DocumentIndex(schema: schema, entries: entries)
    }

    /// How many records a v4 count line claims, or `nil` when the line is not
    /// a count line at all.
    ///
    /// The owner field is not checked against anything: it is `.` for the root
    /// and the document's own identifier inside one, and this parser is handed
    /// both without being told which.
    private static func countedRecords(in line: String) -> Int? {
        let fields = line.split(separator: ":", omittingEmptySubsequences: false)

        guard fields.count == 4,
            fields[0] == IndexEntry.fileType,
            let count = Int(fields[2]), count >= 0,
            Int64(fields[3]).map({ $0 >= 0 }) == true
        else { return nil }
        return count
    }

    /// One record of an index.
    ///
    /// Only the shape is enforced — five fields, two of them numbers. The
    /// values are deliberately taken as they come, and that is not an
    /// oversight: a record lives inside an index, and refusing the record
    /// fails the index. For the root that means the whole library, so a single
    /// odd number would cost every document rather than the one it belongs to.
    ///
    /// What the odd values actually do is dealt with where the blast radius is
    /// one document: an empty hash is refused by `blob` before the request, a
    /// hash that is not SHA-256 is the host's to report while it still shows
    /// the document, and totals are added up with `totalBytes`, which
    /// saturates instead of trapping.
    public static func parseEntry(_ line: String) throws -> IndexEntry {
        let fields = line.split(separator: ":", omittingEmptySubsequences: false)

        guard fields.count == 5 else {
            throw CloudError.malformedIndex(line: line, reason: "expected 5 fields, got \(fields.count)")
        }

        guard let subfiles = Int(fields[3]) else {
            throw CloudError.malformedIndex(line: line, reason: "subfiles field is not a number")
        }

        guard let size = Int64(fields[4]) else {
            throw CloudError.malformedIndex(line: line, reason: "size field is not a number")
        }

        return IndexEntry(
            hash: String(fields[0]),
            type: String(fields[1]),
            documentID: String(fields[2]),
            subfiles: subfiles,
            size: size
        )
    }

    /// The root index: a version line, the count line, then the documents.
    ///
    /// Always v4 — by a comment in the rmapi sources the servers reject a new
    /// root index in the v3 format.
    public static func serializeRoot(_ entries: [IndexEntry]) -> String {
        serialize(entries, owner: rootOwner)
    }

    /// A document's index: the same shape as the root's, but the count line
    /// names the document instead of the root.
    ///
    /// A live record (`rmctl hashes <id>`) shows the shape:
    ///
    ///     4
    ///     0:0085b944-…-05f517591b16:6:11353
    ///     <hash>:0:0085b944-….content:0:4425
    ///
    /// The second line is not the root's alone, as a first reading of rmapi
    /// suggested — leaving it out is answered `400 {"message":"invalid doc
    /// schema"}`. Only the second field differs: `.` for the root, the
    /// document's own identifier here.
    public static func serializeDocument(_ entries: [IndexEntry], id: String) -> String {
        serialize(entries, owner: id)
    }

    /// What the count line names for the root: a bare dot, the way a
    /// filesystem spells "here".
    private static let rootOwner = "."

    /// Records go out in `documentID` order, and that is the server's rule
    /// rather than our tidiness.
    ///
    /// Tried against the live root, one change at a time
    /// (`rmctl rootprobe`): the root re-serialised unchanged is accepted and
    /// reproduces its own hash byte for byte; those very same records with
    /// one of them moved to the end are refused with `400 {"message":"invalid
    /// root schema"}`; a new record appended at the end is refused; the same
    /// new record inserted in order is accepted. Nothing but the order
    /// differs between the last two.
    ///
    /// Here rather than at the call sites because there is no caller for whom
    /// it is optional — and because the writer appended to the end for two
    /// days with nothing saying so until the server did.
    private static func serialize(_ entries: [IndexEntry], owner: String) -> String {
        let ordered = entries.sorted { $0.documentID < $1.documentID }
        // Preserve odd record sizes on the wire. Only byte counts contribute to the v4 total.
        let totalSize = ordered.totalBytes { max(0, $0.size) }
        var text = "\(SchemaVersion.v4.rawValue)\n0:\(owner):\(ordered.count):\(totalSize)\n"

        for entry in ordered {
            text += entry.line
            text += "\n"
        }

        return text
    }
}

/// The protocol's three different hashes, easy to mix up.
public enum ContentHash {
    /// A blob's hash — the SHA-256 of its contents.
    public static func blob(_ data: Data) -> String {
        SHA256.hash(data: data).hexString
    }

    /// The same blob hash, but over a file and in chunks: originals run to
    /// hundreds of megabytes, and there is no reason to read them into memory
    /// whole — that is precisely what downloading into a file avoids. The
    /// loop, with its cancellation check at every chunk, is `FileChunks`'s.
    public static func blob(contentsOf file: URL) throws -> String {
        try blob(contentsOf: file, observing: { _ in })
    }

    /// Hash the file in chunks, passing each chunk to `consume`, and return the hex digest.
    static func blob(contentsOf file: URL, observing consume: (Data) -> Void) throws -> String {
        var hasher = SHA256()
        try FileChunks.forEach(in: file, ofSize: chunkSize) { chunk in
            hasher.update(data: chunk)
            consume(chunk)
        }
        return hasher.finalize().hexString
    }

    /// The read chunk used when hashing a file.
    private static let chunkSize = 4 * 1024 * 1024

    /// A tree node's hash — the SHA-256 over the children's hashes, sorted by
    /// `documentID` and decoded from hex into bytes.
    public static func node(of entries: [IndexEntry]) throws -> String {
        var hasher = SHA256()

        for entry in entries.sorted(by: { $0.documentID < $1.documentID }) {
            guard let bytes = Data(hexEncoded: entry.hash) else {
                throw CloudError.malformedIndex(line: entry.line, reason: "hash is not hex")
            }

            hasher.update(data: bytes)
        }

        return hasher.finalize().hexString
    }
}

/// Hexadecimal decoding.
extension Data {
    /// Decode a hex string, returning `nil` when it has an odd length or a non-hex character.
    public init?(hexEncoded string: String) {
        let digits = string.utf8

        guard digits.count.isMultiple(of: 2) else { return nil }

        self.init(capacity: digits.count / 2)

        var pairs = digits.makeIterator()

        while let high = pairs.next(), let low = pairs.next() {
            guard let upper = Self.hexDigit(high), let lower = Self.hexDigit(low) else { return nil }

            append(upper << 4 | lower)
        }
    }

    /// The value of one hex digit, `nil` for any other byte.
    private static func hexDigit(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 48...57: byte - 48  // 0...9
        case 65...70: byte - 65 + 10  // A...F
        case 97...102: byte - 97 + 10  // a...f
        default: nil
        }
    }
}

/// The bytes as lowercase hex, two characters each — the spelling of a hash in
/// the index this file reads and writes, and the one the service compares
/// against.
///
/// File-private, and a copy, for the reason given beside `URL.constant` in
/// `CloudEndpoints.swift`.
extension Sequence where Element == UInt8 {
    /// The lower-case hex form of the bytes.
    fileprivate var hexString: String {
        // A table and two shifts per byte, not `String(format:)`: the formatter
        // is fine for a digest of thirty-two bytes and is minutes for a
        // megabyte, and the same spelling serves both.
        let digits: [Character] = Array("0123456789abcdef")
        var out = ""

        for byte in self {
            out.append(digits[Int(byte >> 4)])
            out.append(digits[Int(byte & 0x0F)])
        }

        return out
    }
}

/// Adding up byte counts without the possibility of a trap.
///
/// `+` on `Int64` traps on overflow, and every size added up here arrives from
/// the service rather than from us: an index states how large each of its files
/// is, and nothing checks the number. A library of real documents comes nowhere
/// near the ceiling — two records claiming `Int64.max` are what it would take —
/// but a host may be running this inside a process where a trap is a volume
/// falling out of the file system rather than a tool exiting with a message.
/// Saturating is the honest answer: past `Int64.max` bytes an exact total has
/// stopped meaning anything anyway.
///
/// File-private, and a copy, for the reason given beside `URL.constant` in
/// `CloudEndpoints.swift`.
extension Sequence {
    /// The sum of `size` over the elements, saturating at `Int64.max` on overflow.
    fileprivate func totalBytes(of size: (Element) throws -> Int64) rethrows -> Int64 {
        try reduce(Int64(0)) { total, element in
            let (sum, overflowed) = total.addingReportingOverflow(try size(element))
            return overflowed ? .max : sum
        }
    }
}
