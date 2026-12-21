// Copyright 2026 ALTESSA SOLUTIONS INC.
// Use of this source code is governed by an MIT-style license that can be
// found in the LICENSE file.

import Foundation

/// Scratch files for downloads. One place, so that the names do not spread
/// through the code and so that ownership of the file is obvious: whoever
/// received the URL is the one who cleans up.
///
/// Internal, and a copy. The application this package came out of has one of
/// these for everybody who takes bytes off a network; carrying a dependency on
/// that application's bottom layer for thirty lines, or publishing a second
/// spelling of it from here, would both be worse than the copy.
///
/// Not called `TemporaryFile`, which is what it is called over there and what it
/// was called here at first: two types of that name, one visible through
/// `@testable import`, are ambiguous in any suite that can see both, and the
/// error names the test rather than the cause. `Scratch` is also the better
/// word for it — nothing above this package ever sees one, and what a caller
/// gets is a `URL` it owns.
enum ScratchFile {
    /// Where the files go: the process temp directory, unless a task — a test
    /// that needs to see only its own — names another for its length. The
    /// same switch `SNCloud`'s copy has.
    @TaskLocal static var directory: URL?

    /// A free path in the temp directory. Does not create a file.
    static func location() -> URL {
        (directory ?? FileManager.default.temporaryDirectory).appending(path: UUID().uuidString)
    }

    /// Write `data` to a fresh temporary file and return its URL.
    static func write(_ data: Data) throws -> URL {
        let url = location()
        try data.write(to: url, options: .atomic)
        return url
    }

    /// Take somebody else's temporary file for ourselves. A move is cheaper
    /// than a copy, but is impossible across volumes — there a copy remains,
    /// cleaning up after itself.
    static func claim(_ file: URL) throws -> URL {
        let url = location()
        let manager = FileManager.default

        do {
            try manager.moveItem(at: file, to: url)
        } catch {
            try manager.copyItem(at: file, to: url)
            try? manager.removeItem(at: file)
        }

        return url
    }
}

/// The size of the file at `url` in bytes, or `nil` when it cannot be read.
///
/// `nil` rather than a stand-in number, so that each caller says at the call
/// site what an unreadable size means to it: a log line can print zero, a
/// progress report may need a value no real file has.
func fileSize(of url: URL) -> Int64? {
    (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init)
}
