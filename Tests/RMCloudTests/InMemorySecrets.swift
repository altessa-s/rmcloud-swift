// Copyright 2026 ALTESSA SOLUTIONS INC.
// Use of this source code is governed by an MIT-style license that can be
// found in the LICENSE file.

import Foundation
import Synchronization

@testable import RMCloud

/// The three secrets, doubled.
///
/// A real store writes into the Keychain of whoever is running the tests, and what
/// it would write there are tokens.
///
/// `Mutex` provides `Sendable` without `@unchecked`.
///
/// `refusesDeletion` is the one failure worth acting out: forgetting a device
/// takes its token with it, and the order of those two — token first, state only
/// if the token went — is what stops a credential outliving every name we have
/// for it.
///
/// A copy of the double the application this package came out of keeps, narrowed
/// to this port: there is no `SecretKey` here, because the vocabulary of every
/// other secret an application might hold is exactly what the protocol stopped
/// needing to know.
final class InMemorySecrets: CloudSecretStoring {
    /// The error thrown when a read or a deletion is refused.
    struct Refused: Error {}

    /// The stored secrets.
    private let storage = Mutex<[CloudSecret: String]>([:])
    /// The secret whose read is refused, if any.
    let refusedRead = Mutex<CloudSecret?>(nil)
    /// The secret whose deletion is refused, if any.
    let refusedDeletion = Mutex<CloudSecret?>(nil)
    /// Backing flag for `refusesDeletion`.
    private let refusing = Mutex(false)

    /// Creates a store holding `initial`.
    init(_ initial: [CloudSecret: String] = [:]) {
        storage.withLock { $0 = initial }
    }

    /// When true, every `forget` throws `Refused`, whichever secret it names.
    var refusesDeletion: Bool {
        get { refusing.withLock { $0 } }
        set { refusing.withLock { $0 = newValue } }
    }

    /// Returns the stored secret, or throws when the read of that secret is refused.
    func secret(_ which: CloudSecret) throws -> String? {
        if refusedRead.withLock({ $0 == which }) { throw Refused() }

        return storage.withLock { $0[which] }
    }

    /// Stores a secret.
    func save(_ value: String, as which: CloudSecret) throws {
        storage.withLock { $0[which] = value }
    }

    /// Removes a secret, or throws when deletions are refused.
    func forget(_ which: CloudSecret) throws {
        if refusing.withLock({ $0 }) || refusedDeletion.withLock({ $0 == which }) { throw Refused() }

        storage.withLock { $0[which] = nil }
    }
}
