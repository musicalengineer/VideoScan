// ArchiveAngelScorer+Issues.swift
// ONE SENTENCE: the Archive Angel's part of "every path to the archive
// applies the same Issues standard" (DECISIONS 2026-11-30) — read the
// standing ArchiveReadiness gives each candidate, find the cleanest viable
// other copy of the same recording, and say what it means in words.
//
// What it decides (and nothing else — the standing itself is ArchiveReadiness's):
//   * `markCleanerCopies` (one O(n) set pass, beside markDerivatives /
//     markArchivedFootage): for a FLAWED file (significant or broken), the
//     cleanest other copy of the same recording that is cleaner and would
//     itself be recommendable. "The same recording" = the groupings the
//     scorer already has: the catalog DUPLICATE GROUP (byte copies) and the
//     FOOTAGE GROUP at Likely or stronger (re-encodes, exports) — joined by
//     the copy chooser's union-find (ArchiveAngelCopyChooser.components).
//     Not "name and duration" (a guess, not a grouping) and not the copy
//     family (Show Copies…'s finer question, which the projection does not
//     carry).
//   * the `cleanerCopy` floor: a flawed file is not recommended when that
//     cleaner copy is CONNECTED. When it is not connected the flawed file
//     stays (Worth a look) and says where the cleaner copy is.
//   * the `issues` signal: the words, 0 points (a fact, never a grade).
//   * `issueKey`: the copy order among copies of one recording (fewest and
//     mildest first; not checked after a checked clean copy, before a
//     flawed one).
//
// UNKNOWN IS NOT BROKEN: not checked, partly checked and unknown never fire
// the floor and are never a "cleaner copy".
//
// PURE. Cost: O(n) to group; for each FLAWED file only, the hard floor on
// at most `maxCleanerProbes` of its group's cleaner members.
//
// (For Rick: a two-pass group-by over a vector — like a std::unordered_map
// from group key to member indices, then one scan per flawed member.)

import Foundation
import VideoScanCore

/// The cleanest other copy of a flawed file's recording that is cleaner
/// and passes the floors.
struct ArchiveAngelCleanerCopy: Sendable, Equatable {
    var filename: String
    var volumeName: String
    /// Its drive is connected (the floor fires only then).
    var online: Bool
    /// The one classifier would recommend it (Ready, Needs a date or Worth a
    /// look) — the recording is then still recommended, through it. A
    /// cleaner copy nobody would recommend never displaces the flawed one.
    var recommended: Bool = true
}

extension ArchiveAngelScorer {

    /// The groupings a "cleaner copy" is looked for in.
    static let cleanerCopyGroupings = ["footageGroup", "duplicateGroup"]

    /// Members of one group probed for viability per flawed file.
    static let maxCleanerProbes = 64

    /// One O(n) pass over a candidate set: `hasOtherCopies` for every
    /// candidate, `cleanerCopy` for every flawed one. Pure. Idempotent: a
    /// candidate's earlier answer is replaced.
    static func markCleanerCopies(_ candidates: inout [ArchiveAngelCandidate], policy p: AngelRecommendationPolicy,
                                  now: Date = Date()) {
        oneStandingPerContent(&candidates)
        let comps = ArchiveAngelCopyChooser.components(
            candidates.map { ArchiveAngelCopyChooser.keys($0, collapseBy: cleanerCopyGroupings) })
        var members: [String: [Int]] = [:]
        for (i, comp) in comps.enumerated() {
            candidates[i].cleanerCopy = nil
            guard let comp else { candidates[i].hasOtherCopies = false; continue }
            members[comp.key, default: []].append(i)
        }
        for (_, group) in members {
            let others = group.count > 1
            for i in group { candidates[i].hasOtherCopies = others }
            guard others, group.contains(where: { candidates[$0].issues.isFlawed }) else { continue }
            // The group's members, cleanest first (then the scorer's tie-breaks: name).
            let cleanestFirst = group.sorted {
                let a = candidates[$0], b = candidates[$1]
                return a.issues.sortKey != b.issues.sortKey ? a.issues.sortKey < b.issues.sortKey : a.filename < b.filename
            }
            for i in group where candidates[i].issues.isFlawed {
                candidates[i].cleanerCopy = cleanerCopy(of: i, among: cleanestFirst, in: candidates, policy: p, now: now)
            }
        }
    }

    /// Identity is the whole-file SHA-256 (rule 6): records with the same
    /// digest are ONE content and carry ONE standing — the worst any of them
    /// holds (Codex #411 F3: a Verify card on one path is a finding about
    /// the same bytes on every path; a clean-looking twin is not a cleaner
    /// copy and is never Ready for bytes known flawed). O(n). Pure.
    static func oneStandingPerContent(_ candidates: inout [ArchiveAngelCandidate]) {
        var worst: [String: Int] = [:]
        for (i, c) in candidates.enumerated() {
            guard let d = c.contentDigest else { continue }
            if let j = worst[d], candidates[j].issues.sortKey >= c.issues.sortKey { continue }
            worst[d] = i
        }
        for i in candidates.indices {
            guard let d = candidates[i].contentDigest, let j = worst[d], j != i else { continue }
            candidates[i].issues = candidates[j].issues
        }
    }

    /// The cleaner copy of the flawed `candidates[i]` among its group
    /// (`cleanestFirst`), in this order: the cleanest one that is connected
    /// and recommended (the floor's case), else one recommended but on a
    /// drive that is not connected, else one that passes the floors but
    /// nobody would recommend; nil when none is cleaner or every cleaner one
    /// is excluded. At most `maxCleanerProbes` members are asked. Pure.
    static func cleanerCopy(of i: Int, among cleanestFirst: [Int], in candidates: [ArchiveAngelCandidate],
                            policy p: AngelRecommendationPolicy, now: Date) -> ArchiveAngelCleanerCopy? {
        let flawed = candidates[i].issues
        let bytes = candidates[i].contentDigest
        var fallback: ArchiveAngelCleanerCopy?
        // Never the same bytes (Codex #411 F3): one content has one set of issues.
        let cleaner = cleanestFirst.lazy.filter {
            $0 != i && (bytes == nil || candidates[$0].contentDigest != bytes) && candidates[$0].issues.isCleaner(than: flawed)
        }
        for j in cleaner.prefix(maxCleanerProbes) {
            guard let found = asCleanerCopy(candidates[j], policy: p, now: now) else { continue }
            if found.online && found.recommended { return found }
            // Offline-but-recommended outranks connected-but-not-recommended.
            if fallback == nil || (found.recommended && fallback?.recommended == false) { fallback = found }
        }
        return fallback
    }

    /// `c` as a copy to archive INSTEAD, or nil when a floor other than
    /// `volumeOffline` excludes it (junk, an extra copy, archived, too
    /// short…). `recommended`: the ONE classifier (ArchiveAngelRecommendations
    /// .verdict, steps 1–4) puts it in a recommended class, judged as if its
    /// drive were connected and otherwise exactly as it is scored — the
    /// person's skips included (Codex #412 F1: a skip that makes it Not now,
    /// or Resting, means the recording would be recommended through neither
    /// copy). Pure.
    static func asCleanerCopy(_ c: ArchiveAngelCandidate, policy p: AngelRecommendationPolicy,
                              now: Date) -> ArchiveAngelCleanerCopy? {
        var probe = c
        probe.cleanerCopy = nil
        let online = probe.volumeOnline
        probe.volumeOnline = true
        guard case .eligible(let score, let lines) = verdict(probe, policy: p, now: now) else { return nil }
        let evidence = ArchiveAngelEvidenceRecord(score: score, lines: lines, rejection: nil, useCount: 0, lastUsed: nil,
                                                  computedAt: now, bands: p.grades)
        let kind = ArchiveAngelRecommendations.verdict(probe, evidence: evidence, rules: p.recommend, now: now).kind
        return ArchiveAngelCleanerCopy(filename: c.filename, volumeName: c.volumeName, online: online,
                                       recommended: kind.isRecommended)
    }

    /// The `cleanerCopy` floor: flawed, and a cleaner copy is connected and
    /// recommended — the recording is still recommended, through it. Pure.
    static func cleanerCopyFloorFires(_ c: ArchiveAngelCandidate) -> ArchiveAngelRejection? {
        guard c.issues.isFlawed, let other = c.cleanerCopy, other.online, other.recommended else { return nil }
        return .cleanerCopyExists
    }

    /// The `issues` signal's line (0 points), or nil. Pure. Every sentence
    /// is the stored issue's own; "preliminary" is said while the detectors
    /// are (design §7).
    static func issuesLine(_ c: ArchiveAngelCandidate) -> ArchiveAngelEvidence? {
        let s = c.issues
        let tail = s.isPreliminary ? " \u{00B7} preliminary" : ""
        switch s {
        case .minorOnly(let lines, let couldNot):
            let label = lines.count == 1 ? "Minor issue: " : "Minor issues: "
            let more = couldNot.isEmpty ? "" : " \u{00B7} \(couldNot.joined(separator: ", ")) could not be checked"
            return .init(points: 0, line: label + lines.map(\.sentence).joined(separator: "; ") + more + tail)
        case .flawed:
            guard let worst = s.worstLine else { return nil }
            let more = s.lines.count > 1 ? " (and \(s.lines.count - 1) more)" : ""
            let what = worst.sentence + more
            if let other = c.cleanerCopy {
                return .init(points: 0, line: "Flawed: \(what); " + cleanerCopyWords(other) + tail)
            }
            let fix = worst.fix.map { ", or \($0) first" } ?? ""
            return .init(points: 0, line: copiesWords(c) + "\(what); archive as it is\(fix)\(tail)")
        case .partlyChecked(let names):
            return .init(points: 0, line: "Partly checked for issues — \(names.joined(separator: ", ")) could not be checked")
        case .couldNotCheck(let names):
            return .init(points: 0, line: "Not checked for issues — "
                         + (names.isEmpty ? "nothing to check" : names.joined(separator: ", ") + " could not be checked"))
        case .none, .notChecked, .unknown:
            return nil
        }
    }

    /// How a flawed file with no cleaner copy begins its line — only what
    /// is known: the set pass found no other copy ("Only copy"), found
    /// others none cleaner ("No cleaner copy"); without the pass (a pick
    /// projected alone) the catalog's own groups say "Only copy" when it has
    /// none, and otherwise nothing is claimed about the other copies.
    static func copiesWords(_ c: ArchiveAngelCandidate) -> String {
        switch c.hasOtherCopies {
        case false?: return "Only copy, and flawed: "
        case true?: return "No cleaner copy, and flawed: "
        case nil: return c.isOnlyCopy && c.footageGroupID == nil ? "Only copy, and flawed: " : "Flawed: "
        }
    }

    /// Where the cleaner copy is, in words (a filename or a volume name,
    /// never a path). Connected and recommended only when the floor is
    /// switched off (else it rejected the file).
    static func cleanerCopyWords(_ other: ArchiveAngelCleanerCopy) -> String {
        if !other.online { return "a cleaner copy exists on \(other.volumeName), not connected" }
        if !other.recommended { return "a cleaner copy exists — \(other.filename) — but nothing recommends it on its own; look at both" }
        return "a cleaner copy exists — \(other.filename)"
    }

    /// The copy order key among copies of one recording: lower = cleaner.
    static func issueKey(_ c: ArchiveAngelCandidate) -> Int { c.issues.sortKey }
}
