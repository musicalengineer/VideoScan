// ProductionShapeAngelIssuesTests.swift
// The Issues standard at PRODUCTION SHAPE (DECISIONS 2026-11-30): Rick's real
// catalog (a sqlite `.backup` copy in a temp folder, ProductionShapeScene),
// its real `issue_runs`, the Angel's real projection and passes — once WITHOUT
// the issues standing (every candidate `.unknown`: exactly the rules before
// v17, since an unknown standing changes nothing) and once WITH it. Read-only:
// no media file is opened, nothing is checked, nothing is written to the copy.
//
// The invariants, true of ANY real catalog:
//   (a) unknown is not broken: no candidate whose issues are not known as
//       significant or broken is rejected for issues or loses Ready for them;
//   (b) every "A cleaner copy of this recording exists" names a flawed file
//       with a connected, cleaner copy the classifier recommends, in its
//       byte-duplicate or footage group;
//   (c) every class that changed belongs to a recording whose issues are
//       known (the file's own, or a copy's in its group);
//   (d) the projection with issues stays O(1) per row and the passes O(n).
// It prints, with counts only (PRIVACY: no names, no paths), how many batch
// picks and classes changed, and why.
//
// ISOLATION / real global state: reads the live catalog, so it is NOT a
// sensor-lane test; anywhere without the live catalog + latch it is SKIPPED.

import Foundation
import Testing
@testable import VideoScan
import VideoScanCore

@Suite("Production-shape Archive Angel picks with and without the Issues standard — ISOLATION: reads the real catalog",
       .serialized, .enabled(if: LiveCatalogCopy.present, LiveCatalogCopy.skipWords))
@MainActor
struct ProductionShapeAngelIssuesTests {

    typealias S = ArchiveAngelScorer

    struct Pass {
        var candidates: [ArchiveAngelCandidate]
        var picks: [UUID]
        var classes: [UUID: ArchiveAngelRecommendationClass]
        var rejections: [UUID: ArchiveAngelRejection]
    }

    /// The sweep's passes over the copy, as `archiveAngelSweepCandidates` runs them.
    private func pass(_ model: VideoScanModel, store: IssueRunStore?, now: Date) -> Pass {
        let keeper = model.duplicateKeeperPolicy()
        let active = pfActiveRecords(model.records)
        let rules = AngelRecommendationPolicy.builtIn
        let prefix = ArchiveAngelCandidate.bufferPrefix(model.archiveAngel.environment.bufferRoot)
        var cs = active.map { ArchiveAngelCandidate.project($0, model: model, policy: keeper, bufferPrefix: .some(prefix), issues: store) }
        S.markDerivatives(&cs, policy: rules)
        S.markArchivedFootage(&cs, archivedGroups: model.archivedFootageGroupIDs(active))
        S.markCleanerCopies(&cs, policy: rules)
        S.applyFamilyAttention(&cs, weights: rules.weights, now: now)
        if rules.coverage.isActive { _ = ArchiveAngelEvent.applyCoverage(&cs, policy: rules, birthdays: []) }
        var evidence: [UUID: ArchiveAngelEvidenceRecord] = [:]
        var rejections: [UUID: ArchiveAngelRejection] = [:]
        for c in cs {
            switch S.verdict(c, policy: rules, now: now) {
            case .eligible(let score, let lines):
                evidence[c.id] = .init(score: score, lines: lines, rejection: nil, useCount: 0, lastUsed: nil,
                                       computedAt: now, bands: rules.grades)
            case .rejected(let r):
                rejections[c.id] = r
                evidence[c.id] = .init(score: 0, lines: [], rejection: r, useCount: 0, lastUsed: nil, computedAt: now)
            }
        }
        let result = ArchiveAngelRecommendations.classify(cs, evidence: evidence, rules: rules.recommend, now: now)
        var classes: [UUID: ArchiveAngelRecommendationClass] = [:]
        for (c, v) in zip(cs, result.verdicts) { classes[c.id] = v.kind }
        let picks = S.select(cs, count: 50, policy: rules, now: now, byClass: true).picks.map(\.id)
        return Pass(candidates: cs, picks: picks, classes: classes, rejections: rejections)
    }

    @Test("the Angel's picks on the live catalog change only where issues say so; unknown is never broken")
    func picksChangeOnlyWhereIssuesSaySo() async throws {
        let shape = try await ProductionShapeScene.make("angel_issues"); defer { shape.cleanup() }
        let model = shape.model
        model.archiveAngel.sweep.stop()
        _ = await model.issueStore.load()
        try #require(model.issueStore.isKnown, "the copy's issue_runs were read")
        let store = IssueRunStore()
        store.adopt(keeper: model.issueStore, changes: model.issueStore.changes)
        let now = Date()

        let clock = ContinuousClock()
        let before = pass(model, store: nil, now: now)
        var after = before
        let elapsed = clock.measure { after = pass(model, store: store, now: now) }
        await shape.close()
        try #require(!after.candidates.isEmpty, "lost its teeth: the copy has no live rows")

        // Standings, counted.
        var histogram: [String: Int] = [:]
        for c in after.candidates { histogram[c.issues.conditionName, default: 0] += 1 }
        let byID = Dictionary(uniqueKeysWithValues: after.candidates.map { ($0.id, $0) })
        // The recordings whose issues are known: a component (byte dup / footage Likely+) with a known member.
        let comps = ArchiveAngelCopyChooser.components(after.candidates.map {
            ArchiveAngelCopyChooser.keys($0, collapseBy: ["footageGroup", "duplicateGroup", "nameAndDuration"]) })
        var knownComp = Set<String>()
        for (c, comp) in zip(after.candidates, comps) where Self.isKnown(c.issues) { if let k = comp?.key { knownComp.insert(k) } }
        func touched(_ i: Int) -> Bool {
            Self.isKnown(after.candidates[i].issues) || comps[i].map { knownComp.contains($0.key) } == true
        }

        // (a) and (b)
        var cleanerRejected = 0, badRejection = 0
        for (id, r) in after.rejections where r == .cleanerCopyExists {
            cleanerRejected += 1
            let c = byID[id]
            if c?.issues.isFlawed != true || c?.cleanerCopy?.online != true || c?.cleanerCopy?.recommended != true {
                badRejection += 1
            }
        }
        // (c) class transitions, and whether each is explained by known issues.
        var transitions: [String: Int] = [:]
        var unexplained = 0, lostReadyUnknown = 0
        for (i, c) in after.candidates.enumerated() {
            let was = before.classes[c.id], now = after.classes[c.id]
            guard was != now else { continue }
            transitions["\(was?.rawValue ?? "-") → \(now?.rawValue ?? "-")", default: 0] += 1
            if !touched(i) { unexplained += 1 }
            if was == .ready, !Self.isKnown(c.issues), !touched(i) { lostReadyUnknown += 1 }
        }
        // Picks.
        let gone = Set(before.picks).subtracting(after.picks), came = Set(after.picks).subtracting(before.picks)
        var why: [String: Int] = [:]
        for id in gone {
            let c = byID[id]
            if after.rejections[id] == .cleanerCopyExists { why["left: a cleaner copy exists", default: 0] += 1 }
            else if c?.issues.isFlawed == true { why["left: flawed — Worth a look, behind the Ready files", default: 0] += 1 }
            else if after.classes[id] == .anotherCopy { why["left: a cleaner copy of the same recording was chosen", default: 0] += 1 }
            else { why["left: displaced by the batch order", default: 0] += 1 }
        }
        for id in came {
            let c = byID[id]
            if before.classes[id] == .anotherCopy { why["came: the cleaner copy of its recording", default: 0] += 1 }
            else if c.map({ Self.isKnown($0.issues) }) == true { why["came: its issues are known and clean or minor", default: 0] += 1 }
            else { why["came: moved up when another left", default: 0] += 1 }
        }

        print("angel issues, production shape: \(after.candidates.count) candidates; standings "
              + histogram.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: ", "))
        print("angel issues, production shape: batch of 50 — \(gone.count) pick(s) changed; "
              + why.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: "; "))
        print("angel issues, production shape: \(cleanerRejected) rejected 'A cleaner copy of this recording exists'; class changes "
              + (transitions.isEmpty ? "none" : transitions.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: ", "))
              + "; passes with issues \(elapsed)")
        #expect(badRejection == 0, "\(badRejection) 'cleaner copy' rejection(s) without a flawed file and a connected cleaner copy")
        #expect(lostReadyUnknown == 0, "\(lostReadyUnknown) Ready file(s) lost Ready with no known issue in their recording")
        #expect(unexplained == 0, "\(unexplained) class change(s) in recordings whose issues are not known")
        #expect(elapsed < .seconds(30), "the passes with issues took \(elapsed) over \(after.candidates.count) rows")
    }

    /// Known for this rule: a checked answer (clean, minor or flawed).
    static func isKnown(_ s: ArchiveReadiness.IssuesStanding) -> Bool {
        switch s {
        case .none, .minorOnly, .flawed: return true
        case .partlyChecked, .couldNotCheck, .notChecked, .unknown: return false
        }
    }
}
