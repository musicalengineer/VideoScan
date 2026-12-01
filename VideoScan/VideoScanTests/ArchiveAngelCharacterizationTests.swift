// ArchiveAngelCharacterizationTests.swift
// S0 of the Archive Angel consolidation (docs/design/archive_angel_consolidation_plan.md):
// CHARACTERIZATION ONLY — these tests pin what the code does TODAY so the
// S1 file moves and the S2 seams can be shown to be behaviour-preserving.
// Nothing here says the current behaviour is right (S3 changes the rules on
// purpose and will update the pinned numbers in the same commit, with the
// old → new counts logged).
//
// Four pins:
//   1. golden plan.json fixtures decode, and re-encode with the SAME key set
//      (no stored property / enum raw value may be renamed — plan.json is
//      the only record of a prepared batch and is not regenerable);
//   2. the nudge's ready / near-ready counts and the Angel's grade + floor
//      histogram over 100k synthetic records, under a time budget;
//   3. the ArchiveReadiness token (written into the archive manifest);
//   4. the ledger kinds, rejection reasons, grades, plan enums and the
//      Angel's UserDefaults keys (on-disk vocabulary).
//
// Fixtures: Fixtures/ArchiveAngel/plan_*.json — anonymized copies of real
// batches (names, paths, notes, evidence lines and log lines replaced;
// structure, enum values, dates and UUIDs kept).

import Foundation
import Testing
@testable import VideoScan
import VideoScanCore

// MARK: - 1. Golden plan.json

@Suite("Archive Angel S0 — golden plan.json fixtures decode and keep their keys")
struct ArchiveAngelGoldenPlanTests {

    static let fixtureNames = [
        "plan_promoted_with_skips.json",
        "plan_promoted_with_edits.json",
        "plan_promoted_single.json",
        "plan_ready_empty.json",
    ]

    static func fixturesDir(from filePath: String = #filePath) -> URL {
        URL(fileURLWithPath: filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/ArchiveAngel", isDirectory: true)
    }

    static func data(_ name: String) throws -> Data {
        try Data(contentsOf: fixturesDir().appendingPathComponent(name))
    }

    static func decode(_ data: Data) throws -> ArchiveAngelPlan {
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return try dec.decode(ArchiveAngelPlan.self, from: data)
    }

    /// Every key path in a JSON value ("entries[].steps[].kind"), so a
    /// renamed optional property — which decodes as nil and would silently
    /// drop off on the next save — shows up as a missing path.
    static func keyPaths(_ any: Any, prefix: String = "") -> Set<String> {
        var out = Set<String>()
        if let dict = any as? [String: Any] {
            for (k, v) in dict {
                // `rejected` is a reason → count map: its keys are data, not schema.
                let path = prefix.isEmpty ? k : prefix + "." + k
                out.insert(path)
                if k == "rejected" { continue }
                out.formUnion(keyPaths(v, prefix: path))
            }
        } else if let list = any as? [Any] {
            for v in list { out.formUnion(keyPaths(v, prefix: prefix + "[]")) }
        }
        return out
    }

    @Test("each golden plan.json decodes with the current ArchiveAngelPlan", arguments: fixtureNames)
    func decodes(name: String) throws {
        let plan = try Self.decode(try Self.data(name))
        #expect(!plan.batchDir.isEmpty)
        #expect(plan.batchID.hasPrefix("batch-"))
    }

    @Test("decode → encode keeps every key the file had (no renamed stored property)", arguments: fixtureNames)
    func roundTripKeepsKeys(name: String) throws {
        let original = try Self.data(name)
        let plan = try Self.decode(original)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        let again = try enc.encode(plan)
        let before = Self.keyPaths(try JSONSerialization.jsonObject(with: original))
        let after = Self.keyPaths(try JSONSerialization.jsonObject(with: again))
        let lost = before.subtracting(after)
        #expect(lost.isEmpty, "keys lost on re-encode (a rename?): \(lost.sorted())")
        // And the decoded value survives a second trip unchanged.
        #expect(try Self.decode(again) == plan)
    }

    @Test("the pinned facts of each fixture (status, rows, row states, report, rejections)")
    func pinnedFacts() throws {
        let skips = try Self.decode(try Self.data("plan_promoted_with_skips.json"))
        #expect(skips.status == .promoted)
        #expect(skips.entries.count == 10)
        #expect(Set(skips.entries.map(\.status)) == [.failed, .promoted, .skipped])
        #expect(skips.skippedCount == skips.entries.filter { $0.status == .skipped }.count)
        #expect(skips.report?.skippedByUser != nil)
        #expect(skips.rejected["Already in the archive"] == 1148)
        #expect(skips.rejectedTotal == skips.rejected.values.reduce(0, +))

        let edits = try Self.decode(try Self.data("plan_promoted_with_edits.json"))
        #expect(edits.status == .promoted)
        #expect(edits.entries.contains { $0.userEditedName != nil })
        #expect(edits.entries.flatMap(\.steps).contains { $0.seconds != nil })
        #expect(Set(edits.entries.flatMap(\.steps).map(\.state)) == [.pending, .failed, .skipped, .done])

        let single = try Self.decode(try Self.data("plan_promoted_single.json"))
        #expect(single.entries.count == 1)
        #expect(single.entries.first?.status == .promoted)
        #expect(single.rejected.isEmpty)

        let empty = try Self.decode(try Self.data("plan_ready_empty.json"))
        #expect(empty.status == .ready)
        #expect(empty.entries.isEmpty)
        #expect(empty.readyCount == 0)
        #expect(empty.report == nil)
    }

    @Test("ArchiveAngelPlanStore.load reads a golden fixture from a batch folder and re-points batchDir")
    func storeLoadsFixture() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory
            .appendingPathComponent("angel-s0-\(UUID().uuidString)/batch-2026-09-19T12-49-52", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir.deletingLastPathComponent()) }
        try Self.data("plan_promoted_with_skips.json")
            .write(to: dir.appendingPathComponent(ArchiveAngelPlan.planFilename))
        let plan = try ArchiveAngelPlanStore.load(batchDir: dir.path)
        #expect(plan.batchDir == dir.path)
        #expect(plan.entries.count == 10)
    }
}

// MARK: - 2. Nudge counts + Angel grade histogram at 100k

/// A deterministic synthetic catalog (xorshift, fixed seed): the same 100k
/// records every run, so the counts below are exact pins, not ranges.
enum ArchiveAngelS0Catalog {

    struct RNG {
        var state: UInt64
        mutating func next() -> UInt64 {
            state ^= state << 13; state ^= state >> 7; state ^= state << 17
            return state
        }
        mutating func below(_ n: Int) -> Int { Int(next() % UInt64(n)) }
    }

    static let now = Date(timeIntervalSince1970: 1_790_000_000)   // 2026-09-21, fixed
    static let codecs = ["dvvideo", "h264", "prores", "mpeg2video", "hevc", "mpeg4", "", "mjpeg"]
    static let folders = ["Tapes", "Family Movies", "iMovie Cache", "Exports", "DCIM", "Photos Library.photoslibrary/originals"]

    static func uuid(_ i: Int) -> UUID {
        guard let id = UUID(uuidString: String(format: "00000000-0000-4000-8000-%012X", i)) else {
            preconditionFailure("synthetic UUID \(i) did not parse")
        }
        return id
    }

    /// `terminalStages` (QA on S3, 2026-09-22): the v10-era generator never
    /// emitted Relocate's terminal stages (Manually Deleted, Salvage
    /// Failed), so the `fileGone` floor went unexercised at scale. With it
    /// on, every 53rd record is Manually Deleted and every 97th Salvage
    /// Failed — an override AFTER the draws, so the RNG stream (and every
    /// other field) is unchanged. Off keeps the v10 pins reproducible.
    static func candidates(_ n: Int, terminalStages: Bool = false) -> [ArchiveAngelCandidate] {
        var rng = RNG(state: 0x9E37_79B9_7F4A_7C15)
        var out: [ArchiveAngelCandidate] = []
        out.reserveCapacity(n)
        let streams = [StreamType.videoAndAudio.rawValue, StreamType.videoOnly.rawValue,
                       StreamType.audioOnly.rawValue, StreamType.videoAndAudio.rawValue]
        let stages: [ArchiveStage] = [.none, .none, .none, .none, .readyForArchive, .masterAssigned, .archived]
        let dispositions: [MediaDisposition] = [.unreviewed, .unreviewed, .unreviewed, .important, .suspectedJunk, .confirmedJunk]
        let roles: [VolumeRole] = [.workspace, .workspace, .backup, .unassigned]
        for i in 0..<n {
            let folder = folders[rng.below(folders.count)]
            let stem = rng.below(10) == 0 ? "clip_\(i % 500)_balanced" : "clip_\(i % 700)"
            let duration = Double(rng.below(7200))
            let codec = codecs[rng.below(codecs.count)]
            let kbps = [50, 800, 3000, 25_000][rng.below(4)]
            let hasDate = rng.below(3) != 0
            var c = ArchiveAngelCandidate(
                id: uuid(i), filename: stem + ".mov", fullPath: "/Volumes/V\(i % 4)/\(folder)/\(i / 1000)/\(stem).mov",
                sizeBytes: Int64(duration * Double(kbps) * 1000 / 8), durationSeconds: duration,
                streamTypeRaw: streams[rng.below(streams.count)],
                isPlayable: rng.below(40) == 0 ? "No" : "Yes",
                starRating: [0, 0, 0, 0, 1, 2, 3][rng.below(7)],
                mediaDisposition: dispositions[rng.below(dispositions.count)],
                archiveStage: stages[rng.below(stages.count)],
                junkScore: [0, 0, 3, 10, 60][rng.below(5)],
                confirmedPeople: rng.below(6) == 0 ? ["P\(i % 9)"] : [],
                detectedPeople: rng.below(4) == 0 ? ["M\(i % 5)"] : [],
                hasUserNotes: rng.below(8) == 0, tagCount: rng.below(3),
                hasCaptions: rng.below(5) == 0, hasOCRText: rng.below(9) == 0,
                hasEmbeddedDate: rng.below(3) == 0, hasTapeOrClipName: rng.below(7) == 0,
                userDate: rng.below(12) == 0 ? "199\(i % 10)" : nil,
                inferredRecordDate: hasDate ? Date(timeIntervalSince1970: Double(rng.below(1_700_000_000))) : nil,
                inferredDateConfidence: hasDate ? [0.3, 0.6, 0.85, 0.95][rng.below(4)] : nil,
                formatAtRisk: rng.below(4) == 0, audioProblem: rng.below(20) == 0 ? "left only" : nil,
                isPairedHalf: rng.below(30) == 0, hasArchivedDuplicate: rng.below(25) == 0,
                isOnlyCopy: rng.below(3) == 0, volumeRole: roles[rng.below(roles.count)],
                volumeName: "V\(i % 4)", volumeOnline: rng.below(15) != 0,
                isOnMasterArchive: rng.below(50) == 0,
                useCount: rng.below(5) == 0 ? rng.below(40) : 0,
                lastUsed: rng.below(6) == 0 ? now.addingTimeInterval(-Double(rng.below(900)) * 86_400) : nil,
                videoCodec: codec,
                duplicateGroupID: rng.below(6) == 0 ? uuid(1_000_000 + i % 3000) : nil,
                deviceModel: rng.below(10) == 0 ? "iPhone 12" : "",
                captureDate: rng.below(2) == 0 ? now.addingTimeInterval(-Double(rng.below(8000)) * 86_400) : nil)
            if terminalStages {
                if i % 53 == 0 { c.archiveStage = .manuallyDeleted } else if i % 97 == 0 { c.archiveStage = .salvageFailed }
            }
            if rng.below(10) == 0 {
                var a = ArchiveAngelAttention.none
                a.note(.angelProposed, at: now.addingTimeInterval(-5 * 86_400))
                a.note(.angelSkipped, at: now.addingTimeInterval(-4 * 86_400))
                if rng.below(3) == 0 {
                    a.note(.angelSkipped, at: now.addingTimeInterval(-3 * 86_400))
                    a.note(.angelSkipped, at: now.addingTimeInterval(-2 * 86_400))
                }
                c.attention = a
            }
            out.append(c)
        }
        return out
    }

    @MainActor
    static func records(_ n: Int) -> [VideoRecord] {
        var rng = RNG(state: 0xD1B5_4A32_D192_ED03)
        let dispositions: [MediaDisposition] = [.unreviewed, .unreviewed, .important, .suspectedJunk, .confirmedJunk, .recoverable]
        let stages: [ArchiveStage] = [.none, .none, .none, .readyForArchive, .masterAssigned]
        let dups: [DuplicateDisposition] = [.none, .none, .none, .keep, .extraCopy, .review]
        var out: [VideoRecord] = []
        out.reserveCapacity(n)
        for i in 0..<n {
            let r = VideoRecord(id: uuid(i))
            r.filename = rng.below(5) == 0 ? "\(i % 200)0000.MTS" : "tape_\(i).mov"
            r.fullPath = "/Volumes/V\(i % 3)/\(r.filename)"
            r.durationSeconds = Double(rng.below(4000))
            r.starRating = [0, 0, 0, 1, 2, 3][rng.below(6)]
            r.mediaDisposition = dispositions[rng.below(dispositions.count)]
            r.archiveStage = stages[rng.below(stages.count)]
            r.duplicateDisposition = dups[rng.below(dups.count)]
            if rng.below(4) == 0 {
                r.duplicateGroupID = uuid(2_000_000 + i % 5000)
                r.duplicateGroupCount = 2
            }
            r.junkScore = [0, 0, 10, 49, 50, 90][rng.below(6)]
            switch rng.below(4) {
            case 0: r.embeddedCreationDate = Date(timeIntervalSince1970: Double(rng.below(1_600_000_000)))
            case 1: r.userDate = "19\(80 + i % 20)"; r.userDateConfidence = "sure"
            default: break
            }
            out.append(r)
        }
        return out
    }

    /// The sweep's per-record path (floor, then verdict), as a grade histogram
    /// plus floor reasons — exactly what `ArchiveAngelSweep.perform` stores.
    static func histogram(_ cs: [ArchiveAngelCandidate], policy: AngelRecommendationPolicy = .builtIn)
    -> (grades: [ArchiveAngelGrade: Int], rejections: [ArchiveAngelRejection: Int], scoreSum: Int) {
        var grades: [ArchiveAngelGrade: Int] = [:]
        var rejections: [ArchiveAngelRejection: Int] = [:]
        var sum = 0
        for c in cs {
            if let r = ArchiveAngelScorer.hardFloor(c, policy: policy, now: now) {
                grades[.x, default: 0] += 1; rejections[r, default: 0] += 1; continue
            }
            switch ArchiveAngelScorer.verdict(c, policy: policy, now: now) {
            case .eligible(let score, _):
                grades[ArchiveAngelGrade.from(score: score), default: 0] += 1
                sum += score
            case .rejected(let r):
                grades[.x, default: 0] += 1; rejections[r, default: 0] += 1
            }
        }
        return (grades, rejections, sum)
    }

    static func seconds(_ d: Duration) -> Double {
        Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18
    }

    /// The evidence the sweep would store for `cs` (floor, then verdict).
    static func evidence(_ cs: [ArchiveAngelCandidate], policy: AngelRecommendationPolicy = .builtIn)
    -> [UUID: ArchiveAngelEvidenceRecord] {
        var out: [UUID: ArchiveAngelEvidenceRecord] = [:]
        out.reserveCapacity(cs.count)
        for c in cs {
            switch ArchiveAngelScorer.verdict(c, policy: policy, now: now) {
            case .eligible(let score, let lines):
                out[c.id] = .init(score: score, lines: lines, rejection: nil, useCount: c.useCount,
                                  lastUsed: c.lastUsed, computedAt: now, bands: policy.grades)
            case .rejected(let r):
                out[c.id] = .init(score: 0, lines: [], rejection: r, useCount: 0, lastUsed: nil, computedAt: now)
            }
        }
        return out
    }
}

extension AngelRecommendationPolicy {
    /// Rules v10 (main 0c61841b) written AS DATA: today's floors plus the
    /// retired "archiveStage ≥ Master means already archived" test, right
    /// after the Master Archive floor — exactly where v10's hardFloor had
    /// it. S3b's pins below prove the data-driven scorer reproduces v10
    /// bit-for-bit with this one rule, and that the new default differs
    /// from v10 by exactly that rule (Rick 2026-09-22, decision 3).
    static var rulesV10: AngelRecommendationPolicy {
        var p = AngelRecommendationPolicy.builtIn
        p.coverage = .off   // rules v13: v10 had no coverage rules
        p.floors.removeAll { $0.id == "noSound" }   // rules v15: v10 had no sound floor
        let stage = AngelRule(
            id: "stageMeansArchived", kind: .match,
            when: [.init(field: .archiveStage, op: .in,
                         value: .strings(["masterAssigned", "backedUp", "readyForArchive", "archived",
                                          "manuallyDeleted", "salvageFailed"]))],
            rejection: "alreadyArchived")
        let at = (p.floors.firstIndex { $0.id == "onMasterArchive" } ?? 0) + 1
        p.floors.insert(stage, at: at)
        return p
    }
}

@Suite("Archive Angel S0 — nudge counts and grade histogram pinned at 100k records", .serialized)
@MainActor
struct ArchiveAngelScaleCharacterizationTests {

    // Pinned 2026-09-22 from main 05f4be42 (rules v10). S3b KEEPS them as
    // the v10 pins: `.rulesV10` (v10 as policy data) must still produce
    // them exactly — the data-driven scorer is a faithful interpreter.
    static let v10Grades: [ArchiveAngelGrade: Int] = [.a: 9016, .b: 3228, .c: 1404, .d: 76, .x: 86276]
    static let v10Rejections: [ArchiveAngelRejection: Int] = [
        .notVideo: 24976, .alreadyArchived: 32815, .duplicateArchived: 1653, .volumeOffline: 1049,
        .tooShort: 448, .recentPhoneClip: 7057, .junk: 3958, .suspectedJunk: 4527, .notPlayable: 991,
        .pairedHalf: 1339, .derivativeOfOriginal: 79, .appCache: 3384, .proxyStream: 3513, .resting: 485,
    ]
    static let v10ScoreSum = 1_699_691
    static let v10SelectionHead = [24591, 23613, 73414, 26643, 20311, 28174, 37705, 39336, 95208, 20465]
    static let v10SelectionOverflow = 12_919
    static let v10SelectionRejected: [ArchiveAngelRejection: Int] =
        v10Rejections.merging([.duplicateOfPick: 695, .sameFamilyAsPick: 102]) { a, _ in a }

    // Re-pinned 2026-09-22 for rules v11 (Consolidation S3b) — DELIBERATE:
    // archiveStage Ready/Master is a vote, not "already archived", so the
    // files v10 rejected for their stage alone are now graded.
    // v10 → v11 on this catalog: 31,338 files v10 rejected for their stage
    // alone are released (v11DiffIsTheStageRule). QA on S3 (2026-09-22)
    // re-pinned these over the fixture WITH Relocate's terminal stages
    // (`terminalStages: true` — every 53rd record Manually Deleted, every
    // 97th Salvage Failed), so `fileGone` is exercised at scale: 2,127
    // files. The v10 pins above stay on the original fixture.
    // Re-pinned 2026-10-06 for rules v15 — DELIBERATE: the `noSound` floor
    // (Rick: a video-only export was "Ready") refuses every S0 record with
    // no sound track: 21,465 of 100k, taken from the floors that used to
    // fire after it (tooShort, junk, appCache, proxyStream, …) and from
    // the graded. The safety floors and pairedHalf (before it) hold.
    static let pinnedGrades: [ArchiveAngelGrade: Int] = [.a: 10220, .b: 3681, .c: 1558, .d: 87, .x: 84454]
    static let pinnedRejections: [ArchiveAngelRejection: Int] = [
        .notVideo: 24976, .alreadyArchived: 1477, .duplicateArchived: 2783, .volumeOffline: 1161,
        .tooShort: 513, .recentPhoneClip: 7987, .junk: 4513, .suspectedJunk: 5116, .notPlayable: 1705,
        .pairedHalf: 2241, .derivativeOfOriginal: 119, .appCache: 3821, .proxyStream: 3888, .resting: 560,
        .fileGone: 2127, .noSound: 21465,
    ]
    static let pinnedScoreSum = 1_925_887
    static let pinnedNudgeReady = 11_787
    static let pinnedNudgeNear = 11_482
    static let pinnedNudgeHead = [2649, 31596, 76168, 40491, 15136, 42680, 66721, 35713, 40586, 75163, 93926, 13672, 92296, 13579, 82583]
    static let pinnedSelectionHead = [61588, 24591, 6218, 1885, 12279, 73414, 26643, 28174, 32916, 17105]
    static let pinnedSelectionOverflow = 14_556
    static let pinnedSelectionRejected: [ArchiveAngelRejection: Int] =
        pinnedRejections.merging([.duplicateOfPick: 835, .sameFamilyAsPick: 147]) { a, _ in a }
    /// The unified classifier over the same 100k (rules v11 default). For
    /// comparison, the legacy nudge rules over these candidates say 25,123
    /// ready + 7,586 need a date (no floors, no grades, no copy chooser
    /// beyond a shared group / name + length). Excluded is X minus the two
    /// eligible records that scored 0 (Not now — no floor named them).
    /// Rules v12 (2026-09-25): `recentDigitization` moves 184 synthetic
    /// files dated within a year, no device, in a digitizer's codec from
    /// Ready to Needs a date (14,497 → 14,313; 3,724 → 3,908); nothing in
    /// the fixture reaches 1 Gbit/s, so Worth a look and the rest hold.
    /// GH #201 rules v13 (2026-09-26, re-pinned 2026-09-27): 43 files moved
    /// needsDate → ready (was .ready 14313, .needsDate 3908). Each has a
    /// camera-less container stamp within the last year (0.85, no origin)
    /// AND a dossier date at 0.6 more than 2 years away — v13 lets a trusted
    /// inferred date set aside a camera-less stamp, so the file is no longer
    /// "dated 2026, looks like a digitization". Pinned exactly by
    /// `v13SetAsideMovesRecentDigitizationsToReady`.
    /// Rules v15 (2026-10-06): the `noSound` floor excludes the S0 records
    /// with no sound track (excluded 76,827 → 84,452); of the v13 movers,
    /// 28 keep their sound (was 43).
    static let pinnedClasses: [ArchiveAngelRecommendationClass: Int] = [
        .ready: 9796, .needsDate: 2613, .worthALook: 1516, .notNow: 850, .excluded: 84452, .anotherCopy: 773,
    ]
    static let v13MovedToReady = 28   // v15 noSound: 43 → 28 (15 movers have no sound track)

    /// The index `i` of a synthetic record from its UUID.
    static func index(_ id: UUID) -> Int {
        Int(id.uuidString.suffix(12), radix: 16) ?? -1
    }

    @Test("SCALE: grade + floor histogram over 100k candidates — exact counts, floor + verdict under 1 s")
    func gradeHistogram() {
        var cs = ArchiveAngelS0Catalog.candidates(100_000, terminalStages: true)
        let clock = ContinuousClock()
        var h: (grades: [ArchiveAngelGrade: Int], rejections: [ArchiveAngelRejection: Int], scoreSum: Int) = ([:], [:], 0)
        // The two whole-set passes the sweep's snapshot runs (not timed —
        // ArchiveAngelAttentionTests.hundredThousandBudget owns them).
        ArchiveAngelScorer.markDerivatives(&cs)
        ArchiveAngelScorer.applyFamilyAttention(&cs, now: ArchiveAngelS0Catalog.now)
        // Timed: the sweep's per-record work (floor, then verdict).
        let elapsed = clock.measure { h = ArchiveAngelS0Catalog.histogram(cs) }
        let s = ArchiveAngelS0Catalog.seconds(elapsed)
        print("[angel-s0] grades \(ArchiveAngelGrade.allCases.map { "\($0.rawValue):\(h.grades[$0] ?? 0)" }.joined(separator: " ")) · score sum \(h.scoreSum) · \(String(format: "%.3f", s)) s")
        print("[angel-s0] rejections " + ArchiveAngelRejection.allCases.map { "\($0):\(h.rejections[$0] ?? 0)" }.joined(separator: " "))
        #expect(h.grades.values.reduce(0, +) == 100_000)
        #expect(h.grades == Self.pinnedGrades)
        #expect(h.rejections == Self.pinnedRejections)
        #expect(h.scoreSum == Self.pinnedScoreSum)
        // S3b: v11 scores 23.8k eligible records here (v10: 13.7k — the stage
        // release), so this pass does ~74% more verdict work than when the
        // budget was set. Scaled like the other Debug ceilings for CI.
        let ceiling = PerformanceLane.debugCeiling(.seconds(1))
        #expect(elapsed < ceiling, "100k floor + verdict in \(s) s")
    }

    @Test("the batch pick over the same 100k — first 10 picks and rejection counts pinned")
    func selectionPinned() {
        var cs = ArchiveAngelS0Catalog.candidates(100_000, terminalStages: true)
        ArchiveAngelScorer.markDerivatives(&cs)
        ArchiveAngelScorer.applyFamilyAttention(&cs, now: ArchiveAngelS0Catalog.now)
        // Rules v13: these are the v12 pins — coverage off (the S0 catalog has thousands of same-day rows).
        let sel = ArchiveAngelScorer.select(cs, count: 10, policy: .coverageOff, now: ArchiveAngelS0Catalog.now)
        let head = sel.picks.map { Self.index($0.id) }
        print("[angel-s0] selection head \(head) overflow \(sel.overflow)")
        print("[angel-s0] selection rejected " + ArchiveAngelRejection.allCases.map { "\($0):\(sel.rejected[$0] ?? 0)" }.joined(separator: " "))
        #expect(head == Self.pinnedSelectionHead)
        #expect(sel.rejected == Self.pinnedSelectionRejected)
        #expect(sel.overflow == Self.pinnedSelectionOverflow)
    }

    /// S0 pinned these numbers on ArchiveNudge.assess; S3a proved the
    /// `.legacyNudge` rule set answers identically; S4 retired the nudge, so
    /// the rule set is now held to the SAME frozen numbers (ready / near
    /// counts and the first 15 — the old shortlist: ready first, then near).
    @Test("SCALE: the legacy nudge rule set over 100k records — ready / near-ready counts and head pinned (frozen from ArchiveNudge.assess), under 1.5 s")
    func nudgeCounts() {
        let records = ArchiveAngelS0Catalog.records(100_000)
        let clock = ContinuousClock()
        var result = ArchiveAngelRecommendations.Result.empty
        let elapsed = clock.measure {
            let candidates = records.map { ArchiveAngelCandidate(recommendationFactsOf: $0) }
            result = ArchiveAngelRecommendations.classify(candidates, rules: .legacyNudge, now: Date())
        }
        let s = ArchiveAngelS0Catalog.seconds(elapsed)
        let head = (result.ready + result.needsDate).prefix(15).map { Self.index($0.id) }
        print("[angel-s4] legacy rules ready \(result.ready.count) near \(result.needsDate.count) head \(head) · \(String(format: "%.3f", s)) s")
        #expect(result.ready.count == Self.pinnedNudgeReady)
        #expect(result.needsDate.count == Self.pinnedNudgeNear)
        #expect(head == Self.pinnedNudgeHead)
        // Projection + classify (the S3a parity test's budget; assess alone had 1 s).
        #expect(s < PerformanceLane.debugCeiling(seconds: 1.5), "legacy rules over 100k in \(s) s")
    }

    @Test("RULES v10 AS DATA: the data-driven scorer reproduces every v10 pin exactly (grades, reasons, score sum, batch)")
    func v10AsDataReproducesV10() {
        var cs = ArchiveAngelS0Catalog.candidates(100_000)
        ArchiveAngelScorer.markDerivatives(&cs, policy: .rulesV10)
        ArchiveAngelScorer.applyFamilyAttention(&cs, now: ArchiveAngelS0Catalog.now)
        let clock = ContinuousClock()
        var h: (grades: [ArchiveAngelGrade: Int], rejections: [ArchiveAngelRejection: Int], scoreSum: Int) = ([:], [:], 0)
        let elapsed = clock.measure { h = ArchiveAngelS0Catalog.histogram(cs, policy: .rulesV10) }
        print("[angel-s3b] v10-as-data floor + verdict over 100k: \(String(format: "%.3f", ArchiveAngelS0Catalog.seconds(elapsed))) s (hard-coded v10: 0.31 s)")
        #expect(h.grades == Self.v10Grades)
        #expect(h.rejections == Self.v10Rejections)
        #expect(h.scoreSum == Self.v10ScoreSum)
        let sel = ArchiveAngelScorer.select(cs, count: 10, policy: .rulesV10, now: ArchiveAngelS0Catalog.now)
        #expect(sel.picks.map { Self.index($0.id) } == Self.v10SelectionHead)
        #expect(sel.rejected == Self.v10SelectionRejected)
        #expect(sel.overflow == Self.v10SelectionOverflow)
    }

    @Test("v10 → v11 differs by EXACTLY the stage rule: only .alreadyArchived falls, and by the stage-only count")
    func v11DiffIsTheStageRule() {
        var cs = ArchiveAngelS0Catalog.candidates(100_000)
        ArchiveAngelScorer.markDerivatives(&cs)
        ArchiveAngelScorer.applyFamilyAttention(&cs, now: ArchiveAngelS0Catalog.now)
        let h = ArchiveAngelS0Catalog.histogram(cs)
        // Files v10 rejected for their stage and nothing earlier in the list.
        let stageOnly = cs.filter { c in
            ArchiveAngelScorer.hardFloor(c, policy: .rulesV10, now: ArchiveAngelS0Catalog.now) == .alreadyArchived
                && !c.isOnMasterArchive
        }.count
        print("[angel-s3b] stage-only rejections released: \(stageOnly)")
        #expect(h.rejections[.alreadyArchived] == (Self.v10Rejections[.alreadyArchived] ?? 0) - stageOnly)
        #expect(stageOnly > 0)
        var others = h.rejections
        others[.alreadyArchived] = nil
        // A released file can still hit a LATER floor — those counts can only grow.
        for (reason, n) in Self.v10Rejections where reason != .alreadyArchived {
            #expect((others[reason] ?? 0) >= n, "\(reason): \(others[reason] ?? 0) < v10 \(n)")
        }
    }

    @Test("SCALE + SENSOR: the unified classifier over the S0 100k candidates — class counts pinned, under 1 s")
    func unifiedClassesPinned() {
        var cs = ArchiveAngelS0Catalog.candidates(100_000, terminalStages: true)
        ArchiveAngelScorer.markDerivatives(&cs)
        ArchiveAngelScorer.applyFamilyAttention(&cs, now: ArchiveAngelS0Catalog.now)
        let evidence = ArchiveAngelS0Catalog.evidence(cs)
        let clock = ContinuousClock()
        var result = ArchiveAngelRecommendations.Result.empty
        let elapsed = clock.measure {
            result = ArchiveAngelRecommendations.classify(cs, evidence: evidence, rules: .standard,
                                                          now: ArchiveAngelS0Catalog.now)
        }
        let s = ArchiveAngelS0Catalog.seconds(elapsed)
        let legacy = ArchiveAngelRecommendations.classify(cs, rules: .legacyNudge, now: ArchiveAngelS0Catalog.now)
        print("[angel-s3b] classes " + ArchiveAngelRecommendationClass.allCases.map { "\($0):\(result.counts[$0] ?? 0)" }.joined(separator: " ")
              + " · legacy ready \(legacy.counts[.ready] ?? 0) near \(legacy.counts[.needsDate] ?? 0) · \(String(format: "%.3f", s)) s")
        #expect(result.counts.values.reduce(0, +) == 100_000)
        #expect(result.counts == Self.pinnedClasses)
        #expect(result.ready.count == result.counts[.ready] ?? 0)
        #expect(elapsed < PerformanceLane.debugCeiling(.seconds(1)), "unified classify over 100k in \(s) s")
    }

    @Test("GH #201 v13: exactly the camera-less recent stamps outvoted by a ≥ 0.6 dossier date move needsDate → ready; undo that one input and the old pins return")
    func v13SetAsideMovesRecentDigitizationsToReady() {
        var cs = ArchiveAngelS0Catalog.candidates(100_000, terminalStages: true)
        ArchiveAngelScorer.markDerivatives(&cs)
        ArchiveAngelScorer.applyFamilyAttention(&cs, now: ArchiveAngelS0Catalog.now)
        let evidence = ArchiveAngelS0Catalog.evidence(cs)
        let now = ArchiveAngelS0Catalog.now
        let result = ArchiveAngelRecommendations.classify(cs, evidence: evidence, rules: .standard, now: now)
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC") ?? .current
        let nowYear = cal.component(.year, from: now)
        // The v13 transition: no user date, no camera, a stamp within the
        // recentDigitization window, a trusted-but-not-#166 inferred date
        // (0.6 ≤ c < 0.85) more than 2 years from the stamp, a digitizer codec.
        func isV13Move(_ c: ArchiveAngelCandidate) -> Bool {
            guard c.userDate == nil, c.deviceModel.isEmpty, c.originMake == nil,
                  let stamp = c.captureDate, let inferred = c.inferredRecordDate,
                  let conf = c.inferredDateConfidence, conf >= 0.6, conf < 0.85,
                  AngelPolicyDefaults.recentDigitizationCodecs.contains(c.videoCodec) else { return false }
            let sy = cal.component(.year, from: stamp), iy = cal.component(.year, from: inferred)
            return nowYear - sy <= 1 && abs(iy - sy) > 2
        }
        let moved = cs.indices.filter { result.verdicts[$0].kind == .ready && isV13Move(cs[$0]) }
        for i in moved.prefix(5) {
            let c = cs[i]
            print("[angel-v13] #\(Self.index(c.id)) \(c.filename) codec \(c.videoCodec) stamp \(c.captureDate.map { cal.component(.year, from: $0) } ?? 0) (no camera) inferred \(c.inferredRecordDate.map { cal.component(.year, from: $0) } ?? 0) @\(c.inferredDateConfidence ?? 0) → \(result.verdicts[i].kind)")
        }
        #expect(moved.count == Self.v13MovedToReady, "moved \(moved.count)")
        // Undo ONLY v13's input on those files (inferred just under the 0.6
        // floor): the pre-#201 pins come back exactly.
        var before = cs
        for i in moved { before[i].inferredDateConfidence = 0.59 }
        let old = ArchiveAngelRecommendations.classify(before, evidence: ArchiveAngelS0Catalog.evidence(before),
                                                       rules: .standard, now: now)
        #expect(old.counts[.ready] == 9768 && old.counts[.needsDate] == 2641, "\(old.counts)")   // v15: was 14313 / 3908
        #expect(moved.allSatisfy { old.verdicts[$0].kind == .needsDate })
    }

    @Test("the background sweep stores the same grade histogram as the pure path (10k, no Spotlight, no disk budget)")
    func sweepMatchesPurePath() async throws {
        var cs = ArchiveAngelS0Catalog.candidates(10_000)
        ArchiveAngelScorer.markDerivatives(&cs)
        ArchiveAngelScorer.applyFamilyAttention(&cs, now: ArchiveAngelS0Catalog.now)
        let expected = ArchiveAngelS0Catalog.histogram(cs)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("angel-s0-sweep-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ArchiveAngelEvidenceStore(directory: dir)
        let sweep = ArchiveAngelSweep(store: store)
        let snapshot = cs
        var cfg = ArchiveAngelSweep.Configuration(candidates: { snapshot }, isExternallyBusy: { false })
        cfg.playHistory = { _ in [:] }
        cfg.checkpointEvery = 1_000_000
        cfg.quietSeconds = 0
        cfg.now = { ArchiveAngelS0Catalog.now }
        sweep.configure(cfg, enabled: true)
        await sweep.runAndWait(reason: "s0")
        sweep.stop()
        #expect(store.gradeCounts() == expected.grades)
        #expect(store.consideredCount == 10_000)
    }
}

// MARK: - 3/4. On-disk vocabulary

@Suite("Archive Angel S0 — on-disk vocabulary and the readiness token")
struct ArchiveAngelVocabularyTests {

    @Test("ledger kinds: raw values and order unchanged (the Media Ledger is append-only on disk)")
    func ledgerKinds() {
        #expect(MediaLedgerEvent.Kind.allCases.map(\.rawValue) == [
            "cataloged", "setAside", "putBack", "archived", "copyTrashed", "copyDeleted", "restored",
            "placeSet", "dateSet", "attestation", "approval", "angelProposed", "angelSkipped", "angelCleared",
            "footageDecided",  // Find Similar Footage 2026-09-23 — appended, append-only vocabulary
            "familyMusic",     // Family Music 2026-09-23 — appended, append-only vocabulary
            "archiveUpdated", "archiveUpdateRolledBack",  // Update… 2026-09-27 — appended
        ])
        #expect(MediaLedgerEvent.Actor.allCases.map(\.rawValue) == ["rick", "tidy", "promote", "angel", "app"])
        #expect(ArchiveAngelAttentionStore.attentionKinds == [.angelProposed, .angelSkipped, .angelCleared])
    }

    @Test("rejection reasons: raw values unchanged (plan.json `rejected` keys and evidence.json)")
    func rejectionRawValues() {
        #expect(ArchiveAngelRejection.allCases.map(\.rawValue) == [
            "Not a video",
            "Already in the archive",
            "A copy is already in the archive",
            "Volume offline",
            "Too short (under 2 min — short clips are usually pieces of a longer original)",
            "Live Photo motion (part of a photo, not a video)",
            "Phone clip under 10 years old (Rick 2026-09-21: only older phone clips are worth archiving)",
            "Marked junk",
            "Looks like junk (machine evidence, unrated)",
            "Not playable / un-probeable",
            "Half of an A/V pair — combine first",
            "Already in a prepared batch",
            "Same content as another pick (duplicate group) — one copy is enough",
            "A derivative export — its original is in the catalog",
            "An app's cache / render file (name or folder), not an original",
            "Too small for its length — a thumbnail or proxy stream, not the original",
            "Resting — you passed on it three times; it comes back 90 days after the last pass",
            "A variant of another pick (same event family) — one per batch",
            // S3b (2026-09-22): ADDED — a match floor from policy.json.
            "Excluded by a rule in your recommendation policy",
            "The file was deleted or could not be salvaged (its stage says so)",
            // QA on S3 (2026-09-22): ADDED.
            "Marked an extra copy — the Keep copy is the one to archive",
            "Not in a class the Angel prepares now (Not now, Needs a date, Another copy)",
            // Rules v12 (2026-09-25): ADDED — the Angel's own buffer companions.
            "Archive Angel's own working copy (a prepared companion in the buffer), not material",
            // QA v12 #6: ADDED — a footage group whose original is archived.
            "The original of this footage is already in the archive",
            // Rules v13 (2026-09-26): ADDED — coverage's two batch limits (held for a later batch, never excluded).
            "Another pick from the same day is already in this batch — spreading picks across events",
            "Held for a later batch — this batch already has its share of that year",
            "No usable sound — no sound track, or the sound is silent or damaged; find its audio and combine first",
            // Rules v17 (2026-11-30): ADDED — one Issues standard (a flawed file when a cleaner copy is connected).
            "A cleaner copy of this recording exists",
        ])
        // The words a policy file names a reason by (`rejection` on a match
        // floor) — the Swift case names, every one (2026-11-30: derived from
        // the case itself; pinned here so a rename is seen).
        #expect(ArchiveAngelRejection.allCases.map(\.name) == [
            "notVideo", "alreadyArchived", "duplicateArchived", "volumeOffline", "tooShort",
            "livePhotoMotion", "recentPhoneClip", "junk", "suspectedJunk", "notPlayable",
            "pairedHalf", "inAnotherBatch", "duplicateOfPick", "derivativeOfOriginal", "appCache",
            "proxyStream", "resting", "sameFamilyAsPick", "policyRule", "fileGone",
            "extraCopy", "notRecommendedNow", "angelWorkingCopy", "footageOriginalArchived", "sameEventAsPick",
            "yearCoverage", "noSound", "cleanerCopyExists",
        ])
        #expect(ArchiveAngelRejection.allCases.allSatisfy { ArchiveAngelRejection.named($0.name) == $0 })
    }

    @Test("grades, plan status / entry status / step kind / step state raw values unchanged")
    func planEnums() {
        #expect(ArchiveAngelGrade.allCases.map(\.rawValue) == ["A", "B", "C", "D", "X"])
        #expect([ArchiveAngelPlan.Status.preparing, .ready, .promoting, .promoted, .discarded].map(\.rawValue)
                == ["preparing", "ready", "promoting", "promoted", "discarded"])
        #expect([ArchiveAngelPlan.EntryStatus.pending, .preparing, .ready, .promoted, .failed, .skipped].map(\.rawValue)
                == ["pending", "preparing", "ready", "promoted", "failed", "skipped"])
        #expect(ArchiveAngelPlan.StepKind.allCases.map(\.rawValue)
                == ["verifyAudio", "balanceAudio", "accessCopy", "losslessCopy"])
        #expect([ArchiveAngelPlan.StepState.pending, .done, .skipped, .failed].map(\.rawValue)
                == ["pending", "done", "skipped", "failed"])
        #expect(ArchiveAngelPlan.planFilename == "plan.json")
        #expect(ArchiveAngelEvidenceStore.filename == "evidence.json")
        #expect(ArchiveAngelEvidenceFile.currentVersion == 1)
        #expect(ArchiveAngelScorer.rulesVersion == 17, "v17 2026-11-30: one Issues standard (cleanerCopy floor, issues signal, flawed class, fewestIssues) — a v16 sidecar rescored")
    }

    @Test("grade bands unchanged: A ≥ 100, B 60–99, C 25–59, D 1–24, else X")
    func gradeBands() {
        let pins: [(Int, ArchiveAngelGrade)] = [(-5, .x), (0, .x), (1, .d), (24, .d), (25, .c), (59, .c),
                                                (60, .b), (99, .b), (100, .a), (400, .a)]
        for (score, grade) in pins { #expect(ArchiveAngelGrade.from(score: score) == grade, "score \(score)") }
    }

    @Test("the Angel's UserDefaults keys are unchanged (a rename would silently reset Rick's settings)")
    func defaultsKeys() {
        // S2 gathered the three into ArchiveAngelSettings — the strings are
        // what S0 pinned (the sweep's key, and the start sheet's two
        // @AppStorage literals); the defaults are ON / 25 / off.
        #expect(ArchiveAngelSettings.sweepEnabledKey == "archiveAngel.sweepEnabled")
        #expect(ArchiveAngelSettings.batchCountKey == "archiveAngel.count")
        #expect(ArchiveAngelSettings.makeLosslessKey == "archiveAngel.makeLossless")
        #expect(ArchiveAngelSettings() == ArchiveAngelSettings(sweepEnabled: true, batchCount: 25, makeLossless: false))
        #expect(ArchiveAngelStartSheet.choices == [10, 25, 35, 50])
    }

    @Test("the buffer root under a test host is the per-process scratch folder, never Rick's buffer")
    func testHostBufferRoot() {
        #expect(ArchiveAngelPlanStore.defaultBufferRoot == ArchiveAngelPlanStore.testHostBufferRoot)
        #expect(!ArchiveAngelPlanStore.defaultBufferRoot.path.contains("/Movies/VideoScan Buffer"))
    }

    // MARK: Readiness token (written into the archive manifest)

    static func inputs(stream: StreamType, playable: String = "Yes", video: String = "", audio: String = "",
                       verify: String = "", note: String = "", userDate: String? = nil,
                       embedded: Date? = nil) -> ArchiveReadiness.Inputs {
        var i = ArchiveReadiness.Inputs()
        i.streamTypeRaw = stream.rawValue
        i.isPlayable = playable
        i.videoCodec = video
        i.audioCodec = audio
        i.audioVerifyStatus = verify
        i.audioVerifyNote = note
        i.userDate = userDate
        i.userDateConfidence = userDate == nil ? nil : "sure"
        i.embeddedCreationDate = embedded
        i.filename = "clip.mov"
        return i
    }

    @Test("ArchiveReadiness.token for a table of inputs is byte-identical to today's")
    func readinessTokens() {
        let camera = Date(timeIntervalSince1970: 773_000_000)   // 1994
        let table: [(ArchiveReadiness.Inputs, String)] = [
            (Self.inputs(stream: .videoAndAudio, video: "dvvideo", audio: "pcm_s16le", verify: "ok", userDate: "1994"),
             "playable;audio=verified;format=at-risk:DV;date=known"),
            (Self.inputs(stream: .videoAndAudio, video: "prores", audio: "pcm_s24le", embedded: camera),
             "playable;audio=unverified;format=safe;date=known"),
            (Self.inputs(stream: .videoOnly, video: "h264"),
             "playable;audio=none;format=safe;date=undated"),
            (Self.inputs(stream: .videoAndAudio, video: "mpeg4", audio: "aac", verify: "damaged", note: "dropouts"),
             "playable;audio=problem;format=at-risk:MPEG-4_Part_2;date=undated"),
            (Self.inputs(stream: .ffprobeFailed),
             "unprobeable;audio=none;format=unknown;date=undated"),
        ]
        for (i, expected) in table {
            let token = ArchiveReadiness.assess(i).token
            print("[angel-s0] readiness \(i.streamTypeRaw)/\(i.videoCodec) → \(token)")
            #expect(token == expected)
        }
    }
}
