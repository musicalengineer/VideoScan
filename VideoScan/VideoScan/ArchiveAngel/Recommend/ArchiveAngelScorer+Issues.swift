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

/// The cleanest viable other copy of a flawed file's recording.
struct ArchiveAngelCleanerCopy: Sendable, Equatable {
    var filename: String
    var volumeName: String
    /// Its drive is connected (the floor fires only then).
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
    static func markCleanerCopies(_ candidates: inout [ArchiveAngelCandidate], policy p: AngelRecommendationPolicy) {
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
                candidates[i].cleanerCopy = cleanerCopy(of: i, among: cleanestFirst, in: candidates, policy: p)
            }
        }
    }

    /// The cleaner copy of the flawed `candidates[i]` among its group
    /// (`cleanestFirst`): the cleanest viable one that is connected, else the
    /// cleanest viable one on a drive that is not; nil when none is cleaner
    /// and recommendable. At most `maxCleanerProbes` members are asked. Pure.
    static func cleanerCopy(of i: Int, among cleanestFirst: [Int], in candidates: [ArchiveAngelCandidate],
                            policy p: AngelRecommendationPolicy) -> ArchiveAngelCleanerCopy? {
        let flawed = candidates[i].issues
        var offline: ArchiveAngelCleanerCopy?
        for j in cleanestFirst.lazy.filter({ $0 != i && candidates[$0].issues.isCleaner(than: flawed) }).prefix(maxCleanerProbes) {
            switch viability(candidates[j], policy: p) {
            case true?: return copy(candidates[j], online: true)
            case false?: offline = offline ?? copy(candidates[j], online: false)
            case nil: continue
            }
        }
        return offline
    }

    private static func copy(_ c: ArchiveAngelCandidate, online: Bool) -> ArchiveAngelCleanerCopy {
        ArchiveAngelCleanerCopy(filename: c.filename, volumeName: c.volumeName, online: online)
    }

    /// Would `c` itself be recommendable — i.e. is it a copy to archive
    /// INSTEAD? true = yes, connected; false = yes but its drive is not
    /// connected (the first floor it meets is `volumeOffline`); nil = no
    /// (another floor excludes it: junk, an extra copy, archived, too
    /// short…). Its own issues floor and attention memory are left out: a
    /// file the person passed on is still the cleaner copy. Pure.
    static func viability(_ c: ArchiveAngelCandidate, policy p: AngelRecommendationPolicy) -> Bool? {
        var probe = c
        probe.attention = .none
        probe.cleanerCopy = nil
        guard let hit = floorHit(probe, policy: p) else { return true }
        return hit.rejection == .volumeOffline ? false : nil
    }

    /// The `cleanerCopy` floor: flawed, and a cleaner copy is connected. Pure.
    static func cleanerCopyFloorFires(_ c: ArchiveAngelCandidate) -> ArchiveAngelRejection? {
        c.issues.isFlawed && c.cleanerCopy?.online == true ? .cleanerCopyExists : nil
    }

    /// The `issues` signal's line (0 points), or nil. Pure. Every sentence
    /// is the stored issue's own; "preliminary" is said while the detectors
    /// are (design §7).
    static func issuesLine(_ c: ArchiveAngelCandidate) -> ArchiveAngelEvidence? {
        let s = c.issues
        let tail = s.isPreliminary ? " \u{00B7} preliminary" : ""
        switch s {
        case .minorOnly(let lines):
            let label = lines.count == 1 ? "Minor issue: " : "Minor issues: "
            return .init(points: 0, line: label + lines.map(\.sentence).joined(separator: "; ") + tail)
        case .flawed:
            guard let worst = s.worstLine else { return nil }
            let more = s.lines.count > 1 ? " (and \(s.lines.count - 1) more)" : ""
            let what = worst.sentence + more
            if let other = c.cleanerCopy {
                // Online only when the floor is switched off (else it rejected the file).
                return .init(points: 0, line: other.online
                    ? "Flawed: \(what); a cleaner copy exists — \(other.filename)\(tail)"
                    : "Flawed: \(what); a cleaner copy exists on \(other.volumeName), not connected\(tail)")
            }
            let fix = worst.fix.map { ", or \($0) first" } ?? ""
            let alone = !(c.hasOtherCopies ?? (!c.isOnlyCopy || c.footageGroupID != nil))
            return .init(points: 0, line: (alone ? "Only copy, and flawed: " : "No cleaner copy, and flawed: ")
                         + "\(what); archive as it is\(fix)\(tail)")
        case .partlyChecked(let names):
            return .init(points: 0, line: "Partly checked for issues — \(names.joined(separator: ", ")) could not be checked")
        case .couldNotCheck(let names):
            return .init(points: 0, line: "Not checked for issues — "
                         + (names.isEmpty ? "nothing to check" : names.joined(separator: ", ") + " could not be checked"))
        case .none, .notChecked, .unknown:
            return nil
        }
    }

    /// The copy order key among copies of one recording: lower = cleaner.
    static func issueKey(_ c: ArchiveAngelCandidate) -> Int { c.issues.sortKey }
}
