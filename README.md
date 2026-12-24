# RMCloud

The reMarkable cloud's sync protocol: the client, the token exchange, the index format, the notification socket, the retry policy.
Unofficial and reverse-engineered.

A standalone package. It asks for the three secrets it holds through a port, reports progress as a closure, and answers with types of its own.

Requires Swift 6.3 or later. Targets macOS 15+, iOS 18+, Linux, and Windows.
On Windows the HTTP side works and the notification socket does not: the system has no WebSocket client and
`swift-nio-ssl` does not build there, so `NotificationStream` reports `unsupportedOnThisPlatform` and stops rather
than reconnecting to something that will never answer.

The protocol is not published. The schema versions, the hash addressing, the generation handling on a root write, the `sourceDeviceDesc` a
notification carries and the claims in a user token payload were measured against a live account.

## Dependencies

[`RedactLog`](https://github.com/altessa-s/redactlog-swift), for the lines it writes, pinned to a release tag (`exact: "0.10.3"`). Hashing uses
CryptoKit on Apple platforms and swift-crypto elsewhere. Linux and Windows use swift-nio and swift-nio-ssl for WebSockets, behind the same transport
protocols. Apple builds keep the URLSession WebSocket client and do not link NIO into RMCloud.

## Host interface

- The three secrets arrive through a port. `CloudSecretStoring` asks for `deviceToken`, `deviceID` and `userToken` by name, and whatever a host
  already keeps secrets in can conform to it. The raw values match what is already stored on users' machines: renaming one finds no device token and
  looks like a disconnected account.
- Progress is a closure. `TransferProgress` is `(completed, total) -> Void`, a typealias for a function type, so a host's own name for the same shape
  is this one and nothing converts at the seam.
- Answers are the package's own types: `CloudRoot`, `DocumentIndex`, `IndexEntry`, `CloudError`, `CloudPlan`. A host with its own domain converts at
  the boundary.
- Diagnostics go to whatever the host installed: `Log.cloud` on `RedactLog`. The category is declared here.

## Handwriting recognition

Call `try await client.recognizeHandwriting(strokes, language: "en-US")` with the pen trajectories of a page or selection in scene coordinates.
The client uses the existing account session and its configured retry policy. A request accepts up to 10,000 strokes, 100,000 points in total and
64 UTF-8 bytes of language tag; larger input throws `HandwritingError.requestTooLarge` before any request is made. The result holds the plain text
and the recognized words with optional bounding boxes in JIIX millimetres. Empty input completes locally. A response that contains only drawings
yields empty text.

## Design

**Wire log.** `RMCLOUD_WIRE_LOG=headers` writes every request and response with its headers; `bodies` adds the ones that are text, JSON or XML.
Credentials are masked and query strings are dropped, since a storage URL's signature is a credential too.

**Host override.** `RMCLOUD_HOST`, `RMCLOUD_AUTH_HOST` and `RMCLOUD_SYNC_HOST` point the client at a fake server through
`CloudEndpoints.fromEnvironment()`: HTTPS anywhere, plain HTTP on the loopback only. They are for debugging. A shipped build must not
read them, because whoever names the host receives the tokens.

**Tokens.** The sequence is an 8-character code, then a device token, then a short-lived user token read for its own expiry. The port a host gets
has no `userToken()`: `AccountServing` answers whether the device is registered, takes a code, revokes, forgets, and reports the plan.
Disconnecting revokes at the service first and forgets locally second, so a refusal never leaves the token on the machine.

**Indexes.** `DocumentIndex` and `IndexEntry` follow the wire's shapes, down to the schema version in the first line and the `:`-separated columns
after it. A hash that is not SHA-256 is reported, and contents that do not match the hash they were fetched by are refused before the caller sees
them.

**Reading and writing are separate protocols.** `BlobFetching` offers two ways to get bytes and none to write, so code handed only that protocol
cannot call `putRoot`.

**Download ceiling.** The size a record declares is the ceiling for its transfer, and an undeclared size falls back to a general ceiling. A response
running past its declared length is refused rather than written out. Custom HTTP transports must implement `download(_:limitBytes:onProgress:)` to
support either `CloudClient.blobFile` overload. An adapter that implements only unbounded transfers can still serve direct unbounded requests;
bounded requests to it throw `BoundedDownloadUnavailable` before the file is transferred.

**Frozen enums.** Every public enum is `@frozen`. The framework ships in lockstep with whatever links it, so there is no ABI to protect, and a
consumer's exhaustive `switch` over `CloudError` must break its build when a case is added instead of falling into an `@unknown default`.

## Using this package

**As a source dependency:**

```swift
dependencies: [
    .package(path: "../rmcloud-swift"),
    // or .package(url: "…/rmcloud-swift.git", from: "0.15.0")
],
targets: [
    .target(
        name: "YourTarget",
        // The package is identified by its directory, `rmcloud-swift`,
        // not by the library product it vends, which is `RMCloud`.
        dependencies: [.product(name: "RMCloud", package: "rmcloud-swift")]
    ),
]
```

SwiftPM resolves `RedactLog` from its own repository at the pinned tag, so a consumer names nothing else. A consumer that also depends on
`RedactLog` must use the same version, because the pin is exact.

**As a binary.** A release attaches `RMCloud.xcframework.zip`, a dynamic framework for macOS, iOS and the iOS Simulator, and the consumer names it as a binary target:

```swift
targets: [
    .binaryTarget(name: "RMCloud", path: "RMCloud.xcframework"),
]
```

It links `RedactLog` and does not embed it: with two copies of `LogSink` in one process, the sink the host installed never receives the lines this
framework writes. A host carries one copy of each framework, taking `RedactLog.xcframework` from the release that `Scripts/RedactLog.pin` names.

A binary module has no testability, so a consumer's tests see the public API only.

Reading a library, once the device is registered:

```swift
let secrets: any CloudSecretStoring = …                   // the host's own store, conforming
let tokens = TokenProvider(secrets: secrets)
let client = CloudClient(resolver: EndpointResolver(tokens: tokens), tokens: tokens)

let (root, index) = try await client.rootIndex()
for entry in index.entries where entry.isDocument {
    let document = try await client.index(hash: entry.hash, name: entry.indexName)
    if let metadata = document.entry(withExtension: "metadata") {
        let state = try DocumentState.decode(
            try await client.blob(hash: metadata.hash, name: metadata.documentID)
        )
        print(state.visibleName)
    }
}
```

## Building the framework

```sh
Scripts/build-xcframework.sh                                # -> build/RMCloud.xcframework
Scripts/build-xcframework.sh ../some-app/ThirdParty/RMCloud # and install it there
Scripts/fetch-redactlog.sh                                  # the RedactLog it links, into build/deps/
```

`Package.swift` is the source project. `project.yml` declares the same sources as a framework target, because SwiftPM cannot produce a
`.framework`: archiving its library product leaves a bare `.o`. The script generates that project with XcodeGen, archives it for macOS (arm64 and
x86_64), iOS (arm64) and the iOS Simulator (arm64 and x86_64), checks that each is a dynamic framework with every slice it should have, and wraps
them. The generated project is not committed.

## Releasing

Push a tag. `1.2.0` and `v1.2.0` both work, and a hyphen makes it a pre-release (`1.2.0-beta.2`).

```sh
git tag 1.2.0 && git push origin 1.2.0
```

The workflow runs the suites, builds the framework, zips it with `ditto` (an `.xcframework` is a bundle of symlinks, and a plain `zip` unpacks
into something Xcode rejects), and publishes it with the lines a consumer pastes:

```swift
.binaryTarget(
    name: "RMCloud",
    url: "…/releases/download/1.2.0/RMCloud.xcframework.zip",
    checksum: "…"
)
```

The checksum is computed in the same step from the bytes that are uploaded. A remote binary target resolves by `url` and `checksum`, so the
checksum must be of the uploaded file.

The tag is also the version the framework declares. `project.yml` carries 0.0.0, meaning "not a release", and the release overrides it. To
reproduce a release build locally:

```sh
RMCLOUD_VERSION=1.2.0 Scripts/build-xcframework.sh
```

## Tests

`swift test` covers what the client does when the wire answers well and when it answers badly, what it writes byte for byte, and a real local
server driven end to end. The doubles, a scripted transport and a queue of socket frames, are in the test target.
