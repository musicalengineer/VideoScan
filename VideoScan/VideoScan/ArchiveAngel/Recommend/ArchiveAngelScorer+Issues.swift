// ArchiveAngelScorer+Issues.swift
// ONE SENTENCE: the Archive Angel's part of "every path to the archive
// applies the same Issues standard" (DECISIONS 2026-11-30) — read the
// standing ArchiveReadiness gives each candidate, find the cleanest other
// copy of the same recording, and say what it means in words.
//
// What it does (and nothing else — the standing is ArchiveReadiness's, and
// WHICH copy is recommended is the copy chooser's, with final scores):
//   * `markCleanerCopies` (one O(n) set pass, the last of applySetPasses):
//     one standing per content (the same bytes have one set of issues);
//     `hasOtherCopies`; and, for a FLAWED file (significant or broken), the
//     cleanest other copy of the same recording that is cleaner and passes
//     the floors — for the WORDS. "The same recording" = the groupings the
//     scorer already has: the catalog DUPLICATE GROUP (byte copies) and the
//     FOOTAGE GROUP at Likely or stronger (re-encodes, exports), joined by the
//     copy chooser's union-find. Not "name and duration" (a guess) and not
//     the copy family (Show Copies…'s finer question).
//   * the `issues` signal: the words, 0 points (a fact, never a grade).
//   * `issueKey`: the copy order among copies of one recording (fewest and
//     mildest first; not checked after a checked clean copy, before a
//     flawed one) — read by the copy chooser ("fewestIssues") and the
//     batch's one-per-recording filter.
//
// "Not recommended when a cleaner copy exists" is the COPY CHOICE, not a
// floor (re-scoped after Codex #412–#414: a floor runs before play history,
// the family's skips and every policy signal are final, so it could exclude
// a flawed file in favour of a copy that then ended "Not now" — the
// recording recommended through neither). The chooser decides among the
// copies the classifier actually recommends: the cleaner one wins and the
// flawed one is "Another copy — a cleaner copy of this recording exists";
// when the cleaner copy is not recommended, nothing displaces the flawed
// one, which stays "Worth a look".
//
// UNKNOWN IS NOT BROKEN: not checked, partly checked and unknown are never
// a "cleaner copy" and never lose to one.
//
// PURE. Cost: O(n) to group; for each FLAWED file only, the hard floor on
// at most `maxCleanerProbes` of its group's cleaner members.
//
// (For Rick: a two-pass group-by over a vector — like a std::unordered_map
// from group key to member indices, then one scan per flawed member.)

import Foundation
import VideoScanCore

/// The cleanest other copy of a flawed file's recording that is cleaner
/// and passes the floors — what the file's evidence line names.
struct ArchiveAngelCleanerCopy: Sendable, Equatable {
    var filename: String
    var volumeName: String
    /// Its drive is connected.
    var online: Bool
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
    /// (`cleanestFirst`): the cleanest one that passes the floors and is
    /// connected, else the cleanest one that passes them on a drive that is
    /// not; nil when none is cleaner or every cleaner one is excluded. Never
    /// the same bytes. At most `maxCleanerProbes` members are asked. Pure.
    static func cleanerCopy(of i: Int, among cleanestFirst: [Int], in candidates: [ArchiveAngelCandidate],
                            policy p: AngelRecommendationPolicy, now: Date) -> ArchiveAngelCleanerCopy? {
        let flawed = candidates[i].issues
        let bytes = candidates[i].contentDigest
        var offline: ArchiveAngelCleanerCopy?
        // Never the same bytes (Codex #411 F3): one content has one set of issues.
        let cleaner = cleanestFirst.lazy.filter {
            $0 != i && (bytes == nil || candidates[$0].contentDigest != bytes) && candidates[$0].issues.isCleaner(than: flawed)
        }
        for j in cleaner.prefix(maxCleanerProbes) {
            let c = candidates[j]
            switch floorHit(c, policy: p, now: now)?.rejection {
            case nil: return ArchiveAngelCleanerCopy(filename: c.filename, volumeName: c.volumeName, online: true)
            case .volumeOffline?:
                offline = offline ?? ArchiveAngelCleanerCopy(filename: c.filename, volumeName: c.volumeName, online: false)
            default: continue
            }
        }
        return offline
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
    /// never a path). Whether it is the one recommended is the copy
    /// chooser's answer, with final scores — so the words promise nothing
    /// about it beyond that it exists.
    static func cleanerCopyWords(_ other: ArchiveAngelCleanerCopy) -> String {
        other.online ? "a cleaner copy exists — \(other.filename)"
            : "a cleaner copy exists on \(other.volumeName), not connected"
    }

    /// The copy order key among copies of one recording: lower = cleaner.
    static func issueKey(_ c: ArchiveAngelCandidate) -> Int { c.issues.sortKey }
}
