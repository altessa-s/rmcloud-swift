// Copyright 2026 ALTESSA SOLUTIONS INC.
// Use of this source code is governed by an MIT-style license that can be
// found in the LICENSE file.

/// The account as everything above the protocol sees it: registered or not,
/// a code to hand over, a plan to read.
///
/// Deliberately four methods against the provider's seven. The device and
/// user tokens themselves never appear here — they are the one thing that
/// must not travel past `RMCloud`, and a port that offered `userToken()`
/// would be an invitation to carry one into a view model.
public protocol AccountServing: Sendable {
    /// Whether this device is registered with the account.
    var isRegistered: Bool { get async throws }
    /// Register this device with a one-time code from the account.
    func registerDevice(oneTimeCode code: String) async throws
    /// Take the device off the account at the server. Leaves the Keychain
    /// alone; `forgetDevice` is the other half, and each is reported on its
    /// own.
    func revokeDevice() async throws
    /// Delete the stored device credentials without telling the server.
    func forgetDevice() async throws
    /// The account's plan, or `nil` when it cannot be read.
    func plan() async throws -> CloudPlan?
}

/// The token provider is the production implementation of the protocol.
extension TokenProvider: AccountServing {}
