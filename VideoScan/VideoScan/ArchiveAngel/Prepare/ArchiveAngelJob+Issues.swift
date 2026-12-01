// ArchiveAngelJob+Issues.swift
// ONE SENTENCE: before Prepare presents its picks, the ones nothing has
// checked for issues are checked with the ONE engine — the Check for Issues
// verb's own job (IssuesCheckJob → IssuesProbe.check), asked as the
// background pass asks — stored where every check is stored, and the batch
// is chosen again with what was found (DECISIONS 2026-11-30).
//
// WHAT IT NEVER DOES: write a record, touch a file (the engine reads only),
// or reject a pick because its check could not run. A pick whose check
// could not run (no store, the stored results could not be read, no
// fingerprint, the drive did not answer, a tool failed) keeps its old
// behaviour and says so: "Not checked for issues — <why>". Unknown is not
// broken.
//
// BOUNDS: at most `issueCheckRounds` checks, each of the batch's own picks
// (≤ the requested count); after each check that changed what is known the
// batch is chosen again by the WALK (the cleaner-copy question needs the
// whole set; evidence from before the check is not it). The check is a
// sub-job: Stop cancels it with the batch.
//
// (For Rick: a bounded fixed-point loop — check, re-choose, check the new
// ones — at most twice, like a two-pass linker resolving what pass one found.)

import Foundation
import VideoScanCore

extension ArchiveAngelJob {

    /// Checks (and re-choices) at most this many times per Prepare.
    static let issueCheckRounds = 2

    /// The line a pick carries when its issues are not known.
    static func notCheckedLine(_ why: String) -> String {
        "Not checked for issues — \(why)"
    }

    /// What one check of the picks came to.
    struct IssuesPass: Equatable {
        /// A pick's standing changed (it was checked).
        var changed = false
        /// Pick → why it is still not checked.
        var notChecked: [UUID: String] = [:]
        /// A Check for Issues job ran (a Stop during it ends the batch).
        var ran = false
    }

    /// What the checked picks turned out to be, counted for the one log line.
    struct IssuesTally: Equatable {
        var clean = 0, minor = 0, flawed = 0, couldNot = 0

        /// Count one pick's standing after its check; false = still not
        /// known (it was not checked).
        mutating func count(_ standing: ArchiveReadiness.IssuesStanding) -> Bool {
            switch standing {
            case .notChecked, .unknown: return false
            case .couldNotCheck: couldNot += 1     // the scorer's line says which detectors could not
            case .none, .partlyChecked: clean += 1
            case .minorOnly: minor += 1
            case .flawed: flawed += 1
            }
            return true
        }

        func words(files: Int, notChecked: Int) -> String {
            "Archive Angel: issues of \(files) pick(s) — \(clean) with none found, \(minor) minor only, "
                + "\(flawed) significant or broken, \(couldNot + notChecked) not checked"
        }
    }

    /// Stage 1a′: check, choose again, at most `issueCheckRounds` times;
    /// then every pick whose issues are still not known says why. nil =
    /// stopped.
    func withCheckedIssues(_ first: Picked, keeper: DuplicateKeeperPolicy,
                           inFlight: Set<UUID>) async -> (ArchiveAngelSelection, Int)? {
        var current = first
        var why: [UUID: String] = [:]
        for _ in 0..<Self.issueCheckRounds {
            // A Stop already pressed: start no check; the stages after this
            // one honour the Stop exactly as before this stage existed.
            if stopRequestedForIssues { break }
            let pass = await checkIssues(of: current.selection.picks)
            if pass.ran && stopRequestedForIssues { return nil }   // stopped during the check
            why.merge(pass.notChecked) { _, new in new }
            // Picks read from evidence were projected one at a time: a flawed
            // one's cleaner copy is the whole set's question — the walk's.
            let flawedFromEvidence = current.fromEvidence
                && current.selection.picks.contains { $0.candidate.issues.isFlawed }
            guard pass.changed || flawedFromEvidence else { break }
            note("Archive Angel: issues known for the picks — choosing again with what the checks found")
            guard let again = await pick(keeper: keeper, inFlight: inFlight, forceWalk: true) else { return nil }
            current = again
        }
        let storeKnown = center?.issueRuns.isKnown ?? false
        return (Self.sayingWhyNotChecked(current.selection, why: why, storeKnown: storeKnown), current.considered)
    }

    /// Every pick whose issues are still not known carries a 0-point line
    /// saying why — never a rejection (unknown is not broken). Pure.
    static func sayingWhyNotChecked(_ selection: ArchiveAngelSelection, why: [UUID: String],
                                    storeKnown: Bool) -> ArchiveAngelSelection {
        var selection = selection
        for i in selection.picks.indices
        where selection.picks[i].candidate.issues == .notChecked || selection.picks[i].candidate.issues == .unknown {
            let reason = why[selection.picks[i].id] ?? (storeKnown ? "not checked yet" : "the stored results could not be read")
            selection.picks[i].evidence.append(.init(points: 0, line: notCheckedLine(reason)))
        }
        return selection
    }

    /// The picks a check can be asked for: a record that is still there
    /// and has a whole-file fingerprint (identity is the digest — without
    /// one there is nothing to store the answer under). The rest, with why.
    func checkable(_ picks: [ArchiveAngelPick]) -> (files: [VideoRecord], notChecked: [UUID: String]) {
        var files: [VideoRecord] = [], why: [UUID: String] = [:]
        for p in picks {
            guard let r = model?.record(forID: p.id) else { why[p.id] = "its record went away"; continue }
            guard CatalogCommit.digest(of: r) != nil else {
                why[p.id] = "it has no whole-file fingerprint yet — run Full Hashes first"
                continue
            }
            files.append(r)
        }
        return (files, why)
    }

    /// One check of the picks nothing has checked. Returns whether any
    /// pick's standing changed, and why each one still unchecked is so.
    func checkIssues(of picks: [ArchiveAngelPick]) async -> IssuesPass {
        let unchecked = picks.filter { $0.candidate.issues == .notChecked || $0.candidate.issues == .unknown }
        guard !unchecked.isEmpty else { return IssuesPass() }
        guard let center, center.issueRuns.isKnown else {
            let reason = center == nil ? "the check could not run here" : "the stored results could not be read"
            // No center: the next stage says "cannot prepare" for every row; a store that
            // cannot be read is this stage's own news.
            if center != nil { note("Archive Angel: issues of \(unchecked.count) pick(s) not checked — \(reason)") }
            return IssuesPass(notChecked: Dictionary(uniqueKeysWithValues: unchecked.map { ($0.id, reason) }))
        }
        let store = center.issueRuns
        var pass = IssuesPass()
        let (files, refused) = checkable(unchecked)
        pass.notChecked = refused
        guard !files.isEmpty else { return pass }
        var cards: [UUID: MediaReportCard] = [:]
        for r in files { if let card = r.mediaReportCard { cards[r.id] = card } }
        let seams = issuesCheckSeams
        guard let job = center.startIssuesCheck(files: files.map { AVSyncSide(record: $0) }, cards: cards,
                                                asked: .inBackground, checker: seams?.checker,
                                                stat: seams?.stat, vouch: seams?.vouch) else {
            for r in files { pass.notChecked[r.id] = "a check of these files is already running" }
            return pass
        }
        note("Archive Angel: checking \(files.count) pick(s) for issues before they are presented")
        pass.ran = true
        await runIssuesSubJob(job, subtitle: "Checking \(files.count) pick\(files.count == 1 ? "" : "s") for issues…")
        var tally = IssuesTally()
        for item in job.items {
            let id = item.file.recordID
            let now = model?.record(forID: id).map { ArchiveReadiness.issuesStanding(of: $0, store: store) } ?? .notChecked
            if tally.count(now) {
                pass.changed = true
            } else {
                pass.notChecked[id] = item.outcome.map(Self.checkWords) ?? "the check did not finish"
            }
        }
        note(tally.words(files: files.count, notChecked: pass.notChecked.count))
        return pass
    }

    /// Why one file's check left it unchecked, in words (no path).
    static func checkWords(_ outcome: IssuesCheckJob.Outcome) -> String {
        switch outcome {
        case .refused(let why): return why
        case .failed(let why): return "the check failed (\(why))"
        case .cancelled: return "the check was stopped"
        case .checked: return "the check stored nothing it could read back"
        }
    }
}
