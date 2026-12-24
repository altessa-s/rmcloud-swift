// Copyright 2026 ALTESSA SOLUTIONS INC.
// Use of this source code is governed by an MIT-style license that can be
// found in the LICENSE file.

import Foundation

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// A pen trajectory in reMarkable scene units.
public struct HandwritingStroke: Sendable {
    /// X coordinates of the stroke points.
    public let x: [Double]
    /// Y coordinates of the stroke points, one per x value.
    public let y: [Double]

    /// Create a stroke from parallel coordinate arrays.
    public init(x: [Double], y: [Double]) {
        self.x = x
        self.y = y
    }
}

/// Word bounds are expressed in the millimetres returned by MyScript JIIX.
public struct HandwritingBox: Decodable, Sendable {
    /// Origin and size of the box.
    public let x, y, width, height: Double
}

/// One recognised word with its position on the page.
public struct HandwritingWord: Decodable, Sendable {
    /// The recognised text of the word.
    public let label: String
    /// Where the word sits, when the service reports it.
    public let bounds: HandwritingBox?

    /// JSON keys of a word in a JIIX reply.
    enum CodingKeys: String, CodingKey {
        /// The word text.
        case label
        /// The word's bounding box.
        case bounds = "bounding-box"
    }
}

/// The outcome of one recognition request.
public struct HandwritingResult: Sendable {
    /// The recognised text, one line per label.
    public let text: String
    /// Every word found, in reading order.
    public let words: [HandwritingWord]
}

/// One node of the JIIX tree, decoded recursively.
private struct Element: Decodable {
    /// The node kind, such as "Text" or "Raw Content".
    let type: String
    /// The text of the node, when it carries any.
    let label: String?
    /// The words of the node, when it carries any.
    let words: [HandwritingWord]?
    /// Child nodes.
    let elements: [Element]?
}

/// Size limits applied to a request before it is sent.
struct HandwritingLimits: Sendable {
    /// The most strokes accepted.
    let strokes: Int
    /// The most points accepted across all strokes.
    let points: Int
    /// The longest language tag accepted, in UTF-8 bytes.
    let languageBytes: Int

    /// The limits used by the public API.
    static let standard = Self(strokes: 10_000, points: 100_000, languageBytes: 64)
}

/// Builds recognition request bodies and reads the replies.
enum HandwritingCodec {
    /// Encode strokes and a language tag into a request body, enforcing `limits`.
    static func body(
        _ strokes: [HandwritingStroke], language: String, limits: HandwritingLimits = .standard
    ) throws -> Data {
        guard strokes.count <= limits.strokes, language.utf8.count <= limits.languageBytes else {
            throw HandwritingError.requestTooLarge
        }

        var remainingPoints = limits.points

        for stroke in strokes {
            guard stroke.x.count == stroke.y.count else { throw HandwritingError.invalidStroke }
            guard stroke.x.count <= remainingPoints else { throw HandwritingError.requestTooLarge }

            remainingPoints -= stroke.x.count
        }

        var ink = [[String: [Double]]]()

        for stroke in strokes {
            guard !stroke.x.isEmpty else { continue }

            let x = stroke.x.map { $0 * 10 }
            let y = stroke.y.map { $0 * 10 }

            guard x.allSatisfy(\.isFinite), y.allSatisfy(\.isFinite) else { throw HandwritingError.invalidStroke }

            ink.append(["x": x, "y": y])
        }

        guard !ink.isEmpty else { return Data() }

        let tag = language.replacingOccurrences(of: "-", with: "_")
        let config: [String: Any] = [
            "lang": tag.isEmpty ? "en_US" : tag,
            "export": ["jiix": ["strokes": false, "text": ["chars": false, "words": true]]],
            "raw-content": ["recognition": ["text": true, "shape": false]],
        ]
        return try JSONSerialization.data(withJSONObject: [
            "xDPI": 2280, "yDPI": 2280, "width": 14040, "height": 18720,
            "contentType": "Raw Content", "configuration": config, "strokeGroups": [["strokes": ink]],
        ])
    }

    /// Decode a JIIX reply into the recognised text and words.
    static func result(_ data: Data) throws -> HandwritingResult {
        let root = try JSONDecoder().decode(Element.self, from: data)

        guard root.type == "Text" || (root.type == "Raw Content" && root.elements != nil) else {
            throw HandwritingError.invalidResponse
        }

        var labels: [String] = []
        var words: [HandwritingWord] = []
        func visit(_ item: Element) throws {
            if item.type == "Text" {
                guard let label = item.label else { throw HandwritingError.invalidResponse }

                labels.append(label)
                words += item.words ?? []
            } else {
                for child in item.elements ?? [] { try visit(child) }
            }
        }
        try visit(root)
        return HandwritingResult(text: labels.joined(separator: "\n"), words: words)
    }
}

/// Why a handwriting request failed.
/// The stroke data was unusable, the reply could not be read, or the request exceeded the limits.
@frozen public enum HandwritingError: Error {
    case invalidStroke, invalidResponse, requestTooLarge
}

/// Handwriting recognition on the account session.
extension CloudClient {
    /// Convert one page or selection using the account session. No document ID is sent.
    public func recognizeHandwriting(_ strokes: [HandwritingStroke], language: String = "en_US") async throws
        -> HandwritingResult
    {
        try await recognizeHandwriting(strokes, language: language, limits: .standard)
    }

    /// Recognise `strokes` under explicit `limits`, so tests can use small ones.
    func recognizeHandwriting(
        _ strokes: [HandwritingStroke], language: String, limits: HandwritingLimits
    ) async throws -> HandwritingResult {
        let data = try HandwritingCodec.body(strokes, language: language, limits: limits)

        guard !data.isEmpty else { return HandwritingResult(text: "", words: []) }

        let answer: Data = try await withReauth { token in
            let url = await hosts().syncHost.appending(path: "convert/v1/handwriting")
            var request = authorizedRequest(for: url, name: nil, token: token)
            request.httpMethod = "POST"
            request.httpBody = data
            request.timeoutInterval = 70
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("application/vnd.myscript.jiix", forHTTPHeaderField: "Accept")
            let transport = transport
            return try await attempt(url) { [request] in
                let (answer, response) = try await transport.send(request)
                try transport.validate(response, body: answer)
                return answer
            }
        }
        return try HandwritingCodec.result(answer)
    }
}
