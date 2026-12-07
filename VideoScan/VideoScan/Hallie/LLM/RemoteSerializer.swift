// RemoteSerializer.swift
// THE one serializer for anything Hallie sends off this Mac (DECISIONS
// 2026-10-10 R6: "the data-class policy is enforced in the adapter, not the
// prompt; RemoteSerializer is the one serializer; a poisoned-transport canary
// sensor"). Rule 13: nothing of living immediate family — pixels, audio,
// frames, face embeddings — goes to a cloud model.
//
// HOW THE GATE HOLDS. A remote request is built from typed parts. Media parts
// (image, audio, frame, embedding, file bytes) are familyMedia BY TYPE, and a
// text part carries the class its caller declared. `anthropicMessagesBody`
// walks every part first and THROWS on any familyMedia before a single byte
// is encoded; the transport only ever receives what this function returns.
// A text part that smells of smuggled media (a data: URI, a long base64 run)
// is refused too — a belt under the typed braces.
//
// Memory: one request body, bounded by the prompt (a schema, a plan, a
// question — tens of KB); nothing is streamed or cached here.

import Foundation

/// One piece of what a remote request would carry.
enum RemotePart: Sendable {
    case text(String, HallieDataClass)
    /// Pixels: a photo, a thumbnail, a poster.
    case image(Data)
    case audio(Data)
    case videoFrame(Data)
    /// Face or frame embeddings.
    case embedding([Float])
    /// Raw bytes of a media file.
    case fileBytes(Data)

    var dataClass: HallieDataClass {
        switch self {
        case .text(_, let declared): return declared
        case .image, .audio, .videoFrame, .embedding, .fileBytes: return .familyMedia
        }
    }

    var kindName: String {
        switch self {
        case .text: return "text"
        case .image: return "image"
        case .audio: return "audio"
        case .videoFrame: return "video frame"
        case .embedding: return "embedding"
        case .fileBytes: return "file bytes"
        }
    }
}

struct RemoteRequest: Sendable {
    var model: String
    var system: [RemotePart]
    var user: [RemotePart]
    /// Structured outputs: the cloud brain's equivalent of Ollama's
    /// `format:` (2026-11-08; a forced tool call is a 400 on the 5.5
    /// models). The FULL Hallie schema, as JSON bytes so the request stays
    /// Sendable; the body builder sends Anthropic a sanitized copy.
    var outputSchema: Data?
    var maxTokens: Int
    /// `output_config.effort` ("low"…"max"); nil leaves the model's default.
    /// This is the only thinking control the 5.5 models accept.
    var effort: String?
}

enum RemoteSerializer {

    /// Text longer than this made only of base64 characters is treated as
    /// encoded media. Real prompts (schemas, plans, questions) never contain
    /// a 2 KB unbroken run of [A-Za-z0-9+/=], nor 2 KB of long base64 lines
    /// (see `smugglingReason`).
    static let base64RunLimit = 2048

    /// A base64 token must be at least this long to be joined to its
    /// neighbours across whitespace (#557). Below every standard wrap column
    /// (64 PEM / RFC 7468, 76 MIME / RFC 2045, 72 common), above any English
    /// word and above a 40-hex git or SHA-1 id.
    static let base64WrappedLineMinimum = 48

    /// Refuse anything familyMedia, by type or by smell. Called by the body
    /// builder before encoding; exposed so tests can pin it directly.
    static func gate(_ request: RemoteRequest) throws {
        for part in request.system + request.user {
            if part.dataClass == .familyMedia {
                throw HallieBrainError.familyMediaRefused(part.kindName)
            }
            if case .text(let text, _) = part, let why = smugglingReason(text) {
                throw HallieBrainError.familyMediaRefused(why)
            }
        }
    }

    /// Why this text looks like smuggled media, or nil when it does not.
    ///
    /// THE BASE64 RULE (#557). A *token* is a maximal unbroken sequence of
    /// base64 characters [A-Za-z0-9+/=]. The text is refused when either
    ///   1. one token is `base64RunLimit` (2,048) characters or longer — the
    ///      rule as it always was; or
    ///   2. consecutive tokens, each at least `base64WrappedLineMinimum` (48)
    ///      characters long and separated by nothing but whitespace (space,
    ///      tab, CR, LF, in any number), total 2,048 characters or more.
    ///      Whitespace is not counted.
    /// A token shorter than 48, or any character that is neither base64 nor
    /// one of those four whitespace characters, ends the joined run.
    ///
    /// Why tokens must be long to join: English prose is letters separated
    /// by spaces, so "whitespace does not reset" on its own would make every
    /// long prompt one base64 run. Words are short; wrapped base64 lines
    /// (64 or 76 columns) are not. That one length test is the discriminator.
    ///
    /// Rule 2 only ever adds refusals; rule 1 is untouched. Known and
    /// accepted: 32+ bare 64-hex digests on consecutive lines, with nothing
    /// but whitespace between them, are refused (a refusal sends nothing and
    /// the caller falls back; quoted or comma-separated digests are not
    /// affected). Not caught: base64 wrapped narrower than 48 columns.
    ///
    /// One pass (`Base64RunScan`); no copy of the text beyond `lowercased()`.
    static func smugglingReason(_ text: String) -> String? {
        let lowered = text.lowercased()
        for scheme in ["data:image/", "data:audio/", "data:video/", "data:application/octet-stream"]
        where lowered.contains(scheme) {
            return "text carries a \(scheme) URI"
        }
        var scan = Base64RunScan()
        for scalar in text.unicodeScalars where scan.reachesLimit(after: scalar) {
            return "text carries a base64 run of \(base64RunLimit)+ characters"
        }
        return nil
    }

    /// The base64 rule's state machine: fed one scalar at a time, it knows
    /// the length of the run that scalar ends. Two integers; nothing stored.
    /// (C++: a small struct with an `operator()` over a code-point stream.)
    struct Base64RunScan {
        /// Length of the base64 token being read.
        private var token = 0
        /// Total of the long tokens before it, across whitespace only.
        private var joined = 0

        static func isBase64(_ scalar: Unicode.Scalar) -> Bool {
            switch scalar {
            case "A"..."Z", "a"..."z", "0"..."9", "+", "/", "=": return true
            default: return false
            }
        }

        /// Feed the next scalar; true when the run it belongs to has reached
        /// `base64RunLimit`.
        mutating func reachesLimit(after scalar: Unicode.Scalar) -> Bool {
            if Self.isBase64(scalar) {
                token += 1
                let run = token >= base64WrappedLineMinimum ? joined + token : token
                return run >= base64RunLimit
            }
            switch scalar {
            case " ", "\t", "\r", "\n":
                // The token just ended joins the run if it was long; a short
                // one (a word) ends it. Repeated whitespace changes nothing.
                if token >= base64WrappedLineMinimum {
                    joined += token
                } else if token > 0 {
                    joined = 0
                }
            default:
                joined = 0
            }
            token = 0
            return false
        }
    }

    /// The Anthropic Messages API body. Gate first, then encode.
    static func anthropicMessagesBody(_ request: RemoteRequest) throws -> Data {
        try gate(request)
        let systemText = request.system.compactMap(textOf).joined(separator: "\n\n")
        let userBlocks: [[String: Any]] = request.user.compactMap(textOf).map {
            ["type": "text", "text": $0]
        }
        var body: [String: Any] = [
            "model": request.model,
            "max_tokens": request.maxTokens,
            // Prompt caching: the translator's system prompt is ~3k tokens
            // and identical every turn; the breakpoint covers the system.
            "system": [["type": "text", "text": systemText,
                        "cache_control": ["type": "ephemeral"]]],
            "messages": [["role": "user", "content": userBlocks]],
        ]
        // Never `tools`/`tool_choice`, `temperature`/`top_p`/`top_k`, an
        // assistant prefill or a `thinking` override: each is a 400 on the
        // 5.5 models. Thinking depth is steered by `effort` alone.
        var outputConfig: [String: Any] = [:]
        if let schemaData = request.outputSchema {
            guard let schema = try JSONSerialization.jsonObject(with: schemaData) as? [String: Any] else {
                throw CocoaError(.coderInvalidValue)
            }
            outputConfig["format"] = ["type": "json_schema",
                                      "schema": AnthropicSchemaSanitizer.sanitize(schema)]
        }
        if let effort = request.effort { outputConfig["effort"] = effort }
        if !outputConfig.isEmpty { body["output_config"] = outputConfig }
        return try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
    }

    private static func textOf(_ part: RemotePart) -> String? {
        if case .text(let text, _) = part { return text }
        return nil
    }
}
