// Copyright 2026 ALTESSA SOLUTIONS INC.
// Use of this source code is governed by an MIT-style license that can be
// found in the LICENSE file.

import Foundation
import Testing

@testable import RMCloud

// What the user token says about itself, read straight out of its claims.
//
// This one arrived late, from a suite about library notifications in the
// application: the device a change came from is compared against the device this
// connection belongs to, and the second is a claim in the token. Reading a claim
// is the protocol's business wherever the comparison happens.

/// Reads the `device-id` claim from a user token and expects its value, nil for
/// an empty claim, a missing claim and a string that is not a token. The claim
/// is read off the token rather than the store because it is the name the
/// service itself puts on what we write.
@Test("The device is read from the token that bought the connection")
func theDeviceComesFromTheToken() {
    #expect(
        TokenProvider.device(fromUserToken: syntheticToken(claims: #"{"device-id": "RM02"}"#)) == "RM02"
    )
    #expect(TokenProvider.device(fromUserToken: syntheticToken(claims: #"{"device-id": ""}"#)) == nil)
    #expect(TokenProvider.device(fromUserToken: syntheticToken(claims: #"{"exp": 1}"#)) == nil)
    #expect(TokenProvider.device(fromUserToken: "not-a-token") == nil)
}

/// Prepends a dot, appends a dot and doubles the dots of a valid token and
/// expects no payload for each, so a stray separator cannot move the claims
/// into the payload position.
@Test("Extra separators do not shift JWT claims into the payload position")
func jwtComponentBoundaries() {
    let token = syntheticToken(claims: #"{"level":"test"}"#)
    #expect(JWT.payload(of: "." + token) == nil)
    #expect(JWT.payload(of: token + ".") == nil)
    #expect(JWT.payload(of: token.replacingOccurrences(of: ".", with: "..")) == nil)
}
