// HallieCloudBrainCanarySensorTests.swift
//
// The canary for Hallie's cloud brain (DECISIONS 2026-10-10 R6; CLAUDE.md
// rule 13): a request carrying family media must NEVER reach the transport.
// The transport is a URLProtocol stub that records every request it is
// handed; a refused request leaves its ledger empty. A positive control
// proves the stub does see clean traffic, so an empty ledger means "refused",
// not "the stub was never wired".
//
// The source half pins the shape that makes the canary meaningful: one file
// talks to api.anthropic.com, and its only request body comes from
// RemoteSerializer, the one serializer.
//
// Seated in the sensor lane (suite name + this file reads source). No real
// network anywhere.

import Foundation
import Testing
@testable import VideoScan

@Suite("Hallie cloud brain canary sensor")
struct HallieCloudBrainCanarySensor {

    static func hostile(_ part: RemotePart) -> RemoteRequest {
        RemoteRequest(model: "claude-sonnet-5-5",
                      system: [.text("Phrase the plan.", .public)],
                      user: [.text("Who is in this clip?", .familyText), part],
                      outputSchema: nil, maxTokens: 64)
    }

    static let mediaParts: [(String, RemotePart)] = [
        ("image", .image(Data(repeating: 0xFF, count: 64))),
        ("audio", .audio(Data(repeating: 0x01, count: 64))),
        ("video frame", .videoFrame(Data(repeating: 0x02, count: 64))),
        ("embedding", .embedding([0.1, 0.2, 0.3])),
        ("file bytes", .fileBytes(Data(repeating: 0x03, count: 64))),
        ("text", .text("transcript: we're at the cape", .familyMedia)),
    ]

    @Test("every family-media part is refused before the transport sees a byte")
    func familyMediaNeverReachesTheTransport() async {
        for (kind, part) in Self.mediaParts {
            let (session, token) = hallieCloudStubSession()
            let brain = hallieStubbedCloudBrain(session)
            await #expect(throws: HallieBrainError.familyMediaRefused(kind)) {
                _ = try await brain.send(Self.hostile(part))
            }
            #expect(HallieCloudStubLedger.shared.seen(token).isEmpty, "\(kind) reached the transport")
        }
    }

    @Test("media smuggled inside text (data: URI, long base64) is refused too")
    func smuggledMediaTextNeverReachesTheTransport() async {
        let smuggled = [
            "see data:image/jpeg;base64,/9j/4AAQSkZJRg==",
            "frame " + String(repeating: "QUJD", count: 600),
        ]
        for text in smuggled {
            let (session, token) = hallieCloudStubSession()
            let brain = hallieStubbedCloudBrain(session)
            await #expect(throws: HallieBrainError.self) {
                _ = try await brain.send(Self.hostile(.text(text, .familyText)))
            }
            #expect(HallieCloudStubLedger.shared.seen(token).isEmpty)
        }
    }

    // MARK: #557 — line-wrapped base64 must not pass the backstop

    /// Deterministic "media": bytes from a fixed LCG, so the encoded text has
    /// the full base64 alphabet (as a JPEG or an AAC frame would) and the
    /// test never depends on a fixture file.
    static func mediaLikeBytes(_ count: Int) -> Data {
        var state: UInt64 = 0x5DEE_CE66_D557
        var bytes = [UInt8]()
        bytes.reserveCapacity(count)
        for _ in 0..<count {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            bytes.append(UInt8(truncatingIfNeeded: state >> 33))
        }
        return Data(bytes)
    }

    /// 3,072 bytes encode to exactly 4,096 base64 characters (4 KB).
    static let wrappedBase64: [(String, String)] = {
        let media = mediaLikeBytes(3072)
        let unbroken = media.base64EncodedString()
        let tabbed = stride(from: 0, to: unbroken.count, by: 72).map { offset -> String in
            let start = unbroken.index(unbroken.startIndex, offsetBy: offset)
            let end = unbroken.index(start, offsetBy: 72, limitedBy: unbroken.endIndex) ?? unbroken.endIndex
            return String(unbroken[start..<end])
        }
        return [
            ("76 columns, LF (MIME, GNU base64)",
             media.base64EncodedString(options: [.lineLength76Characters, .endLineWithLineFeed])),
            ("76 columns, CRLF (RFC 2045)",
             media.base64EncodedString(options: [.lineLength76Characters])),
            ("64 columns, LF (PEM, RFC 7468)",
             media.base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed])),
            ("64 columns, CRLF",
             media.base64EncodedString(options: [.lineLength64Characters])),
            ("72-character chunks separated by a space", tabbed.joined(separator: " ")),
            ("72-character chunks separated by a tab", tabbed.joined(separator: "\t")),
            ("72-character chunks, indented, blank line between", tabbed.joined(separator: "\n\n    ")),
        ]
    }()

    @Test("#557: 4 KB of line-wrapped base64 is refused by smell")
    func wrappedBase64IsRefused() {
        for (shape, encoded) in Self.wrappedBase64 {
            #expect(encoded.count >= 4096, "fixture \(shape) is not 4 KB")
            let longestLine = encoded.split(whereSeparator: \.isWhitespace).map(\.count).max() ?? 0
            #expect(longestLine <= 76, "fixture \(shape) is not wrapped")
            #expect(RemoteSerializer.smugglingReason("attachment:\n" + encoded) != nil,
                    "\(shape) passed the base64 backstop")
        }
    }

    @Test("#557: line-wrapped base64 in a text part never reaches the transport")
    func wrappedBase64NeverReachesTheTransport() async {
        for (shape, encoded) in Self.wrappedBase64 {
            let (session, token) = hallieCloudStubSession()
            let brain = hallieStubbedCloudBrain(session)
            await #expect(throws: HallieBrainError.self) {
                _ = try await brain.send(Self.hostile(.text("frame\n" + encoded, .familyText)))
            }
            #expect(HallieCloudStubLedger.shared.seen(token).isEmpty, "\(shape) reached the transport")
        }
    }

    @Test("#557: the unbroken-run boundary is unchanged: 2,048 refused, 2,047 passes")
    func unbrokenRunBoundaryIsUnchanged() {
        let limit = RemoteSerializer.base64RunLimit
        #expect(limit == 2048)
        let atLimit = String(Self.mediaLikeBytes(3072).base64EncodedString().prefix(limit))
        #expect(RemoteSerializer.smugglingReason(atLimit)
                == "text carries a base64 run of 2048+ characters")
        #expect(RemoteSerializer.smugglingReason("frame " + atLimit + ".") != nil)
        #expect(RemoteSerializer.smugglingReason(String(atLimit.dropLast())) == nil)
        #expect(RemoteSerializer.smugglingReason("frame " + String(atLimit.dropLast()) + ". And more prose.") == nil)
        // Two runs under the limit with a non-whitespace separator stay two runs.
        let half = String(atLimit.prefix(1500))
        #expect(RemoteSerializer.smugglingReason(half + "," + half) == nil)
    }

    @Test("#557: wrapped lines join only while every line is long; short lines and punctuation break the run")
    func joiningRuleBoundaries() {
        let minimum = RemoteSerializer.base64WrappedLineMinimum
        let unbroken = Self.mediaLikeBytes(6144).base64EncodedString()
        func lines(of width: Int, total: Int, separator: String) -> String {
            stride(from: 0, to: total, by: width).map { offset -> String in
                let start = unbroken.index(unbroken.startIndex, offsetBy: offset)
                return String(unbroken[start..<unbroken.index(start, offsetBy: min(width, total - offset))])
            }.joined(separator: separator)
        }
        // Lines exactly at the minimum join; one character shorter never does.
        #expect(RemoteSerializer.smugglingReason(lines(of: minimum, total: 4096, separator: "\n")) != nil)
        #expect(RemoteSerializer.smugglingReason(lines(of: minimum - 1, total: 4096, separator: "\n")) == nil)
        // The joined count has the same boundary as the unbroken one.
        #expect(RemoteSerializer.smugglingReason(lines(of: 64, total: 2048, separator: "\n")) != nil)
        #expect(RemoteSerializer.smugglingReason(lines(of: 64, total: 2047, separator: "\n")) == nil)
        // Anything that is neither base64 nor whitespace ends the run.
        #expect(RemoteSerializer.smugglingReason(lines(of: 64, total: 4096, separator: ",\n")) == nil)
        // 40-hex git ids, one per line, are below the line minimum.
        let gitIDs = (0..<400).map { String(format: "%040x", $0) }.joined(separator: "\n")
        #expect(RemoteSerializer.smugglingReason(gitIDs) == nil)
        // SHA-256 digests (64 hex) as the app would write them — quoted, comma-separated
        // or labelled — pass at any count. Bare digests with only whitespace between
        // them are indistinguishable from PEM-wrapped base64: 31 pass, 32 are refused
        // (documented on smugglingReason; a refusal sends nothing).
        let digests = (0..<100).map { String(format: "%064x", $0 &* 2_654_435_761) }
        #expect(RemoteSerializer.smugglingReason(digests.map { "\"\($0)\"" }.joined(separator: ",\n")) == nil)
        #expect(RemoteSerializer.smugglingReason(digests.map { "sha256: \($0)" }.joined(separator: "\n")) == nil)
        #expect(RemoteSerializer.smugglingReason(digests.prefix(31).joined(separator: "\n")) == nil)
        #expect(RemoteSerializer.smugglingReason(digests.prefix(32).joined(separator: "\n")) != nil)
    }

    @Test("#557: a 20 KB prose prompt with ordinary line breaks passes")
    func longProsePasses() {
        let paragraph = """
            Donna appears in twelve videos filmed at the cape between 1994 and 1998.
            The earliest is a Hi8 transfer; the audio is intact but the picture drops
            out twice near the end. Rick asked which of them have a second copy on
            another drive and whether any still need a date. Answer in two sentences,
            cite each clip by its bracketed id, and say plainly when nothing is known.
            Counterrevolutionaries and electroencephalographically are long words too.\tTabs  and   runs of spaces\r\nand CRLF line ends appear in pasted text.

            """
        var prose = ""
        while prose.utf8.count < 20_480 { prose += paragraph }
        #expect(prose.utf8.count >= 20_480)
        #expect(RemoteSerializer.smugglingReason(prose) == nil)
        // The same prose with no punctuation at all: letters, digits, whitespace.
        let bare = String(prose.unicodeScalars.filter {
            CharacterSet.alphanumerics.contains($0) || CharacterSet.whitespacesAndNewlines.contains($0)
        }.map(Character.init))
        #expect(bare.utf8.count >= 19_000)
        #expect(RemoteSerializer.smugglingReason(bare) == nil)
    }

    @Test("#557: the prompts and schemas the app really sends pass the gate")
    func realPromptsAndSchemasPass() throws {
        let prompts: [(String, String)] = [
            ("astSystemPrompt", OllamaQueryTranslator.astSystemPrompt),
            ("interpretationSystemPrompt", OllamaQueryTranslator.interpretationSystemPrompt),
            ("systemPrompt", OllamaQueryTranslator.systemPrompt),
            ("composer systemPrompt", HallieGroundedComposer.systemPrompt(personaName: "Hallie Mae")),
            ("astSystemPrompt + repair", OllamaQueryTranslator.astSystemPrompt
                + OllamaQueryTranslator.repairSuffix(for: "unknown field \"decade\"")),
        ]
        for (name, prompt) in prompts {
            #expect(!prompt.isEmpty)
            #expect(RemoteSerializer.smugglingReason(prompt) == nil, "\(name) refused")
        }
        let schemas: [(String, [String: Any])] = [
            ("responseSchema", OllamaQueryTranslator.responseSchema),
            ("astResponseSchema", OllamaQueryTranslator.astResponseSchema),
            ("interpretationResponseSchema", OllamaQueryTranslator.interpretationResponseSchema),
        ]
        for (name, schema) in schemas {
            for options: JSONSerialization.WritingOptions in [[.sortedKeys], [.sortedKeys, .prettyPrinted]] {
                let json = try JSONSerialization.data(withJSONObject: schema, options: options)
                let text = try #require(String(bytes: json, encoding: .utf8))
                #expect(RemoteSerializer.smugglingReason(text) == nil, "\(name) refused as text")
            }
            // The real structured request, through the real gate and body builder.
            let request = try AnthropicBrain.structuredRequest(
                model: "claude-sonnet-5-5", text: "Which videos of Donna at the cape have no second copy?",
                schema: schema, system: OllamaQueryTranslator.astSystemPrompt)
            #expect(throws: Never.self) { _ = try RemoteSerializer.anthropicMessagesBody(request) }
        }
    }

    @Test("the real composer call site: a familyMedia plan is refused, nothing sent")
    func composeWithFamilyMediaClassSendsNothing() async {
        let (session, token) = hallieCloudStubSession()
        let brain = hallieStubbedCloudBrain(session)
        await #expect(throws: HallieBrainError.familyMediaRefused("text")) {
            _ = try await brain.composePlainText(
                system: "You are Hallie.", user: "[c1] the transcript says …",
                dataClass: .familyMedia)
        }
        #expect(HallieCloudStubLedger.shared.seen(token).isEmpty)
    }

    /// codex #254 P1: the file dossier quotes "The transcript opens: …" in
    /// its prose with no transcript basis, so a citation-only class let the
    /// transcript reach Anthropic. Real executor → derive → composer → stub.
    @Test("a file dossier quoting its transcript never reaches the cloud")
    func recordDossierTranscriptNeverReachesCloud() async {
        let canary = "Private family transcript canary."
        let snapshot = ArchivistRecordDossierSnapshot(presence: ArchivistPresenceRecordSnapshot(
            fullPath: "/fixture.mov", transcript: canary, transcriptModel: "whisper"))
        let result = ArchivistRecordExecutor.execute(
            .init(reference: .currentSelection, operations: [.about]),
            snapshot: snapshot, ownerName: nil)
        #expect(result.prose.contains(canary), "fixture must exercise the quoting path")
        let plan = HallieAnswerPlan.derive(from: result)
        #expect(plan.dataClass == .familyMedia)

        let (session, token) = hallieCloudStubSession()
        HallieCloudStubLedger.shared.queue(
            token, status: 200, body: #"{"content":[{"type":"text","text":"leaked"}]}"#)
        let brain = hallieStubbedCloudBrain(session)
        let composer = HallieGroundedComposer(personaName: "Hallie Mae") { system, user in
            try await brain.composePlainText(system: system, user: user, dataClass: plan.dataClass)
        }
        let outcome = await composer.compose(plan: plan, history: [])
        #expect(outcome.composedBy == .template)
        #expect(HallieCloudStubLedger.shared.seen(token).isEmpty)
    }

    @Test("positive control: a clean familyText request does reach the stub")
    func cleanRequestReachesTheStub() async throws {
        let (session, token) = hallieCloudStubSession()
        HallieCloudStubLedger.shared.queue(
            token, status: 200,
            body: #"{"content":[{"type":"text","text":"Donna is in 12 videos."}]}"#)
        let brain = hallieStubbedCloudBrain(session)
        let text = try await brain.composePlainText(
            system: "You are Hallie.", user: "[c1] Donna appears in 12 videos.",
            dataClass: .familyText)
        #expect(text == "Donna is in 12 videos.")
        let seen = HallieCloudStubLedger.shared.seen(token)
        #expect(seen.count == 1)
        #expect(seen.first?.request.url?.host == "api.anthropic.com")
    }

    @Test("one file talks to Anthropic, and its only body comes from RemoteSerializer")
    func oneAdapterOneSerializer() throws {
        let talkers = SourceTree.appSources.filter { source in
            let text = (try? String(contentsOf: source.url, encoding: .utf8)) ?? ""
            return text.contains("api.anthropic.com") || text.contains("\"x-api-key\"")
        }.map(\.relative)
        #expect(talkers == ["Hallie/LLM/AnthropicBrain.swift"])

        let url = try #require(SourceTree.appSourceURL(named: "AnthropicBrain.swift"))
        let code = SourceTree.scan(try String(contentsOf: url, encoding: .utf8)).code
        #expect(code.contains("let body = try RemoteSerializer.anthropicMessagesBody(request)"))
        // The single POST is fed that body and nothing else.
        #expect(code.components(separatedBy: "try await post(").count - 1 == 1)
        #expect(code.contains("try await post(body)"))
        #expect(code.components(separatedBy: "httpBody =").count - 1 == 1)
    }
}
