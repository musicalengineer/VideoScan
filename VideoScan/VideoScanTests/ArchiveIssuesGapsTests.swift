// ArchiveIssuesGapsTests.swift
// One Issues standard for EVERY path to the archive (DECISIONS 2026-11-30),
// the three paths the first increment left open:
//
//   5  the Promote JOB refuses a significant or broken file that arrives
//      without a per-file "Archive anyway (I know this file)" — whoever
//      built the plan (the Promote sheet, the Archive Angel's review sheet
//      and its Archive-tab rows); the Angel shows the issues and asks per
//      row; not checked and unknown never block;
//   6  a user policy.json that replaces `recommend.classes` or
//      `recommend.copies.prefer` keeps the flawed → Worth a look rule and
//      `fewestIssues` (added, with one notice; a user may move them);
//   7  Show Copies… (CopyFamilyAssessor) reads the same standing: a flawed
//      copy loses to a complete, cleaner witness, never to unknown.
//
//   LOGIC      the job gate, the Angel's carry and block, the policy merge,
//              the copy-family election and instance choice
//   TRUTH      the refusal's words carry the stored sentence and its fix;
//              an acknowledged file's OUTCOME line says it was archived as it is
//   ISOLATION  no store / unknown / could-not-check / minor → never refused
//   (the job itself, on a sandbox archive: PromoteJobIssuesGateTests)
//   SENSOR     ArchiveIssuesGapsSensorTests (every promote caller passes the
//              acknowledgement; the Angel UIs show and ask; Show Copies reads
//              the door)
//
// Sandbox only (`test_*` files under the test sandbox). Synthetic sentences.

import Foundation
import Testing
@testable import VideoScan
import VideoScanCore

private typealias F = IssuesStandardFixture

// MARK: - 5. The Archive Angel's promote path

@Suite("Issues gaps — the Archive Angel shows each row's issues and asks per row before it promotes")
@MainActor
struct ArchiveAngelPromoteIssuesTests {

    static func entry(_ id: UUID, selected: Bool = true, status: ArchiveAngelPlan.EntryStatus = .ready,
                      anyway: Bool? = nil) -> ArchiveAngelPlan.Entry {
        var e = ArchiveAngelPlan.Entry(id: id, sourcePath: "/Volumes/Test/\(id).mov", filename: "\(id).mov", sizeBytes: 1,
                                       durationSeconds: 60, score: 1, evidence: [], proposedName: "x.mov")
        e.selected = selected
        e.status = status
        e.archiveAnyway = anyway
        return e
    }

    static func plan(_ entries: [ArchiveAngelPlan.Entry]) -> ArchiveAngelPlan {
        var p = ArchiveAngelPlan(batchDir: "/B/batch-test-issues", requestedCount: 1, makeLossless: false)
        p.entries = entries
        return p
    }

    static func issues(_ m: [UUID: ArchiveReadiness.IssuesStanding]) -> PromoteIssues {
        PromoteIssues(byRecord: m.mapValues {
            .init(standing: $0, section: IssuesSectionModel(list: IssueList(runs: []), storedKnown: true))
        })
    }

    @Test("LOGIC: only selected, ready rows ticked 'Archive anyway' are carried to the job")
    func carry() {
        let a = UUID(), b = UUID(), c = UUID(), d = UUID()
        let p = Self.plan([Self.entry(a, anyway: true), Self.entry(b, selected: false, anyway: true),
                           Self.entry(c, status: .failed, anyway: true), Self.entry(d)])
        #expect(ArchiveAngelPromoter.acknowledgedFlawed(p) == [a])
    }

    @Test("LOGIC: Promote waits for a selected flawed row's own tick; unselected, minor, not checked and no store never wait")
    func blockTable() {
        let a = UUID(), b = UUID()
        let flawed = Self.issues([a: F.flawedSignificant, b: .notChecked])
        #expect(ArchiveAngelPromoter.issuesBlockPromote(plan: Self.plan([Self.entry(a), Self.entry(b)]), issues: flawed))
        #expect(!ArchiveAngelPromoter.issuesBlockPromote(plan: Self.plan([Self.entry(a, anyway: true), Self.entry(b)]), issues: flawed))
        #expect(!ArchiveAngelPromoter.issuesBlockPromote(plan: Self.plan([Self.entry(a, selected: false), Self.entry(b)]), issues: flawed))
        #expect(!ArchiveAngelPromoter.issuesBlockPromote(plan: Self.plan([Self.entry(a)]), issues: Self.issues([a: F.minor])))
        #expect(!ArchiveAngelPromoter.issuesBlockPromote(plan: Self.plan([Self.entry(a)]), issues: Self.issues([a: .unknown])))
        #expect(!ArchiveAngelPromoter.issuesBlockPromote(plan: Self.plan([Self.entry(a)]), issues: Self.issues([:])))
    }

    @Test("ISOLATION: a batch written before the tick existed decodes 'not acknowledged'; the tick survives a save")
    func entryDecodesOld() throws {
        let e = Self.entry(UUID(), anyway: true)
        var json = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(e)) as? [String: Any])
        #expect(json["archiveAnyway"] as? Bool == true)
        json.removeValue(forKey: "archiveAnyway")
        let old = try JSONDecoder().decode(ArchiveAngelPlan.Entry.self, from: JSONSerialization.data(withJSONObject: json))
        #expect(old.archiveAnyway == nil)
        #expect(ArchiveAngelPromoter.acknowledgedFlawed(Self.plan([old])).isEmpty)
    }
}

// MARK: - 6. A user policy.json cannot drop the Issues standard

@Suite("Issues gaps — a user policy.json that replaces classes or prefer keeps the Issues rule and fewestIssues")
struct AngelPolicyIssuesSafetyTests {

    /// The built-in rules' JSON with `edit` applied to `recommend`.
    static func userFile(_ edit: (inout [String: Any]) -> Void) throws -> Data {
        let base = try #require(try JSONSerialization.jsonObject(with: AngelRecommendationPolicy.builtIn.encodedJSON()) as? [String: Any])
        var recommend = try #require(base["recommend"] as? [String: Any])
        edit(&recommend)
        return try JSONSerialization.data(withJSONObject: ["schemaVersion": AngelRecommendationPolicy.currentSchemaVersion,
                                                           "recommend": recommend])
    }

    static func classesWithoutFlawed(_ r: [String: Any]) -> [[String: Any]] {
        ((r["classes"] as? [[String: Any]]) ?? []).filter { ($0["line"] as? String) != AngelPolicyDefaults.flawedLine }
    }

    static func load(_ data: Data) -> AngelRecommendationPolicy.Loaded {
        AngelRecommendationPolicy.load(overrideURL: URL(fileURLWithPath: "/tmp/test_policy/policy.json"), bundledURL: nil,
                                       fileExists: { _ in true }, read: { _ in data })
    }

    @Test("LOGIC: classes without the flawed rule and prefer without fewestIssues → both added (first; after userKeeper), one notice each")
    func addedWhenLeftOut() throws {
        let data = try Self.userFile { r in
            r["classes"] = Self.classesWithoutFlawed(r)
            r["copies"] = ["prefer": ["userKeeper", "best"]]
        }
        let loaded = Self.load(data)
        #expect(loaded.source == .userOverride, "\(loaded.notices)")
        #expect(loaded.policy.recommend.classes.first == AngelPolicyDefaults.flawedClass)
        #expect(loaded.policy.recommend.classes.filter { $0 == AngelPolicyDefaults.flawedClass }.count == 1)
        #expect(loaded.policy.recommend.copies.prefer == ["userKeeper", "fewestIssues", "best"])
        #expect(loaded.notices.filter { $0.contains("Worth a look, never Ready") }.count == 1, "\(loaded.notices)")
        #expect(loaded.notices.filter { $0.contains("\"fewestIssues\"") }.count == 1, "\(loaded.notices)")
    }

    @Test("LOGIC: a prefer list with no userKeeper gets fewestIssues first")
    func addedFirstWithoutKeeper() throws {
        let loaded = Self.load(try Self.userFile { r in r["copies"] = ["prefer": ["best"]] })
        #expect(loaded.policy.recommend.copies.prefer == ["fewestIssues", "best"])
    }

    @Test("LOGIC: a user may MOVE them — their order is kept, nothing added twice, no notice")
    func reorderedIsKept() throws {
        let data = try Self.userFile { r in
            var classes = Self.classesWithoutFlawed(r)
            let flawed = try? JSONSerialization.jsonObject(with: JSONEncoder().encode(AngelPolicyDefaults.flawedClass))
            if let flawed = flawed as? [String: Any] { classes.append(flawed) }
            r["classes"] = classes
            r["copies"] = ["prefer": ["best", "userKeeper", "fewestIssues"]]
        }
        let loaded = Self.load(data)
        #expect(loaded.policy.recommend.classes.last == AngelPolicyDefaults.flawedClass)
        #expect(loaded.policy.recommend.classes.filter { $0 == AngelPolicyDefaults.flawedClass }.count == 1)
        #expect(loaded.policy.recommend.copies.prefer == ["best", "userKeeper", "fewestIssues"])
        #expect(!loaded.notices.contains { $0.contains("Worth a look, never Ready") || $0.contains("\"fewestIssues\"") }, "\(loaded.notices)")
    }

    @Test("the built-in and bundled rules already hold both: unchanged, no notice")
    func builtInUnchanged() throws {
        let loaded = Self.load(try AngelRecommendationPolicy.builtIn.encodedJSON())
        #expect(loaded.policy.recommend == AngelRecommendationPolicy.builtIn.recommend)
        #expect(!loaded.notices.contains { $0.contains("Worth a look, never Ready") || $0.contains("\"fewestIssues\"") })
    }
}

// MARK: - 7. Show Copies… reads the same standing

@Suite("Issues gaps — Show Copies… (CopyFamilyAssessor) decides on issues through the one standing")
struct CopyFamilyIssuesTests {

    static func dv(_ name: String, hash: String, issues: ArchiveReadiness.IssuesStanding, volume: Int = 0,
                   derivedFrom: UUID? = nil, id: UUID = UUID()) -> CopyFamilyInput {
        var i = CopyFamilyInput(id: id, fullPath: "/Volumes/Test/\(name)", sizeBytes: 1_000, durationSeconds: 600,
                                videoCodec: "dvvideo", audioCodec: "pcm_s16le", container: "dv", resolution: "720x480",
                                frameRate: "29.97", audioChannels: "2", audioSampleRate: "48000", contentHash: hash,
                                derivedFrom: derivedFrom, audioVerifyStatus: "ok", volumeScore: volume)
        i.issues = issues
        return i
    }

    static func prores(_ name: String, from: UUID?, issues: ArchiveReadiness.IssuesStanding) -> CopyFamilyInput {
        var i = CopyFamilyInput(fullPath: "/Volumes/Test/\(name)", sizeBytes: 9_000, durationSeconds: 600,
                                videoCodec: "prores", audioCodec: "pcm_s16le", container: "mov", resolution: "720x480",
                                frameRate: "29.97", audioChannels: "2", audioSampleRate: "48000", contentHash: "v1:p",
                                derivedFrom: from, audioVerifyStatus: "ok")
        i.issues = issues
        return i
    }

    @Test("LOGIC: two instances of one encoding — the broken one on the better drive loses to the clean one, as the Angel's fewestIssues would choose")
    func instanceChoice() {
        let broken = Self.dv("a.dv", hash: "v1:a", issues: F.flawedBroken, volume: 10)
        let clean = Self.dv("b.dv", hash: "v1:b", issues: F.clean, volume: 0)
        #expect(CopyFamilyAssessor.recommendedInstance([broken, clean])?.id == clean.id)
        #expect(ArchiveAngelCopyChooser.physicalInstance(of: [broken, clean])?.id == clean.id, "one front door, the same answer")
        // Unknown is not broken: a not-checked twin does not displace the better drive's copy… unless it is cleaner by evidence.
        let unchecked = Self.dv("c.dv", hash: "v1:c", issues: .notChecked, volume: 0)
        #expect(CopyFamilyAssessor.recommendedInstance([broken, unchecked])?.id == broken.id,
                "a not-checked copy is never a cleaner witness")
    }

    @Test("LOGIC: a broken native original with a clean ProRes made from it — the ProRes is recommended; the original says why it lost")
    func flawedOriginalLosesToCleanerWitness() {
        let dvID = UUID()
        let original = Self.dv("orig.dv", hash: "v1:a", issues: F.flawedBroken, id: dvID)
        let pro = Self.prores("orig.mov", from: dvID, issues: F.clean)
        let a = CopyFamilyAssessor.assess([original, pro])
        #expect(a.recommendedInstanceID == pro.id, "\(a.summary) \(a.cautions)")
        let lost = a.representations.first { $0.instances.contains { $0.id == dvID } }
        #expect(lost?.role == .unconfirmedVariant)
        #expect(lost?.reason.contains(F.broken) == true, "\(lost?.reason ?? "")")
        #expect(lost?.reason.contains("a cleaner copy of this recording exists") == true, "\(lost?.reason ?? "")")
    }

    @Test("ISOLATION: a broken original with only a not-checked derivative stays recommended — with its issue said, never silently")
    func flawedOnlyCopyStaysWithWords() {
        let dvID = UUID()
        let original = Self.dv("orig.dv", hash: "v1:a", issues: F.flawedBroken, id: dvID)
        let pro = Self.prores("orig.mov", from: dvID, issues: .notChecked)
        let a = CopyFamilyAssessor.assess([original, pro])
        #expect(a.recommendedInstanceID == dvID)
        #expect(a.cautions.contains { $0.contains(F.broken) && $0.contains("no cleaner copy") }, "\(a.cautions)")
    }

    @Test("LOGIC: minor issues are not flawed — the native original stays, no caution about issues")
    func minorStays() {
        let dvID = UUID()
        let a = CopyFamilyAssessor.assess([Self.dv("orig.dv", hash: "v1:a", issues: F.minor, id: dvID),
                                           Self.prores("orig.mov", from: dvID, issues: F.clean)])
        #expect(a.recommendedInstanceID == dvID)
        #expect(!a.cautions.contains { $0.contains("no cleaner copy") })
    }
}
