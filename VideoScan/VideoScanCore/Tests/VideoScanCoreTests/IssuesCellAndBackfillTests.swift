// IssuesCellAndBackfillTests.swift — Issues stage 4, the pure half
// (docs/design/issues.md §8.3, §9 stage 4): the Catalog column's cell and
// sort key (IssueCell), and the background pass's rules (IssueBackfillRules:
// what is due, the order, what is stored, the batch, the volume that does
// not answer).
//
// Suites: IssuesCellTests · IssuesBackfillRulesTests · IssuesCellScaleTests
// Synthetic names, digests and sentences only.

import Foundation
import Testing
@testable import VideoScanCore

private let at = Date(timeIntervalSince1970: 1_796_000_000)

private func run(_ detector: String, _ severities: [IssueSeverity] = [], outcome: DetectorRun.Outcome = .looked,
                 version: Int = 2) -> DetectorRun {
    DetectorRun(detector: detector, version: version, policy: "v\(version)", outcome: outcome,
                issues: severities.enumerated().map {
                    MediaIssue(kind: "\(detector).synthetic\($0.offset)", severity: $0.element, sentence: "Synthetic finding \($0.offset)")
                }, analyzedAt: at)
}

struct IssuesCellTests {

    @Test("LOGIC: the cell is the list's own worst, count and preliminary — notes are not counted")
    func cellFromRuns() {
        let runs = [run("structure", [.broken, .note]), run("sound", [.minor, .significant])]
        let cell = IssueCell(runs: runs)
        let list = IssueList(runs: runs)
        #expect(cell.worst == .broken && cell.worst == list.worst)
        #expect(cell.count == 3 && cell.count == list.count)
        #expect(cell.checked && cell.looked)
        #expect(cell.preliminary == list.isPreliminary && cell.preliminary)
        #expect(cell.dot == .red && cell.text == "3")
    }

    @Test("LOGIC: the dot — minor yellow, significant orange, broken red, grey when a detector looked and found none")
    func dots() {
        #expect(IssueCell(runs: [run("sound", [.minor])]).dot == .yellow)
        #expect(IssueCell(runs: [run("sound", [.significant, .minor])]).dot == .orange)
        #expect(IssueCell(runs: [run("structure", [.broken])]).dot == .red)
        let none = IssueCell(runs: [run("structure"), run("sound", [.note])])
        #expect(none.dot == .grey && none.text.isEmpty && none.count < 1, "a note is not an issue")
    }

    @Test("TRUTH: not checked draws nothing; a content every detector failed on (or did not apply to) is not the grey of 'none found'")
    func notCheckedAndNothingLooked() {
        #expect(IssueCell(runs: []) == .notChecked)
        #expect(IssueCell.notChecked.dot == nil && IssueCell.notChecked.text.isEmpty && !IssueCell.notChecked.checked)
        let failed = IssueCell(runs: [run("structure", [.broken], outcome: .failed(reason: "timed out"))])
        #expect(failed.checked && !failed.looked)
        #expect(failed.dot == nil && failed.text == "\u{2014}", "a failed run's issues never show")
        #expect(failed.count < 1 && failed.worst == nil)
        let notApplicable = IssueCell(runs: [run("structure", outcome: .notApplicable(reason: "no picture or sound"))])
        #expect(notApplicable.dot == nil && notApplicable.text == "\u{2014}")
    }

    @Test("LOGIC: the sort key — worst first, then more issues first, then none found, nothing looked, not checked last")
    func sortOrder() {
        let cells: [(String, IssueCell)] = [
            ("not checked", .notChecked),
            ("nothing looked", IssueCell(runs: [run("structure", outcome: .failed(reason: "x"))])),
            ("none", IssueCell(runs: [run("structure")])),
            ("partly", IssueCell(runs: [run("structure"), run("sound", outcome: .failed(reason: "x"))])),
            ("1 minor", IssueCell(runs: [run("sound", [.minor])])),
            ("3 minor", IssueCell(runs: [run("sound", [.minor, .minor, .minor])])),
            ("1 significant", IssueCell(runs: [run("sound", [.significant])])),
            ("2 significant", IssueCell(runs: [run("sound", [.significant, .minor])])),
            ("1 broken", IssueCell(runs: [run("structure", [.broken])])),
            ("4 broken", IssueCell(runs: [run("structure", [.broken, .minor, .minor, .minor])])),
        ]
        let sorted = cells.shuffled().sorted { $0.1.sortKey < $1.1.sortKey }.map(\.0)
        #expect(sorted == ["4 broken", "1 broken", "2 significant", "1 significant", "3 minor", "1 minor",
                           "none", "partly", "nothing looked", "not checked"])
        // Rick 2026-11-30: partly checked is a HOLLOW grey dot; a detector that does not apply is not a failure.
        #expect(IssueCell(runs: [run("structure"), run("sound", outcome: .failed(reason: "x"))]).dot == .greyHollow)
        #expect(IssueCell(runs: [run("structure"), run("sound", outcome: .notApplicable(reason: "video only"))]).dot == .grey)
        #expect(IssueCell(runs: [run("structure", [.minor]), run("sound", outcome: .failed(reason: "x"))]).dot == .yellow,
                "an issue keeps its colour")
        #expect(IssueCell.notChecked.sortKey == IssueCell.notCheckedSortKey)
        // A count past the stride never spills into the next rank.
        let huge = IssueCell(worst: .minor, count: 5_000_000, checked: true, looked: true)
        #expect(huge.sortKey >= 2 * IssueCell.rankStride && huge.sortKey < IssueCell(runs: [run("sound", [.minor])]).sortKey)
        #expect(IssueCell(worst: .minor, count: -4, checked: true, looked: true).sortKey < 3 * IssueCell.rankStride)
    }
}

struct IssuesBackfillRulesTests {
    typealias Rules = IssueBackfillRules

    @Test("LOGIC: what a content is due follows the store's need per detector; a report card counts only when there is one")
    func due() {
        let all = Rules.due(hasCard: true) { _ in true }
        #expect(all.header && all.sound && all.detectors == ["structure", "sound", "checkMedia"])
        let none = Rules.due(hasCard: true) { _ in false }
        #expect(!none.any && none.detectors.isEmpty)
        let soundOnly = Rules.due(hasCard: false) { $0 == "sound" || $0 == "checkMedia" }
        #expect(!soundOnly.header && soundOnly.sound && soundOnly.detectors == ["sound"], "no card: checkMedia is not due")
        let cardOnly = Rules.due(hasCard: true) { $0 == "checkMedia" }
        #expect(cardOnly.header && !cardOnly.sound && cardOnly.detectors == ["checkMedia"])
    }

    @Test("LOGIC: a run is stored only for a detector that is due — no fourth attempt for one that gave up, no current answer replaced")
    func stores() {
        let failedSound = run("sound", outcome: .failed(reason: "the file's header could not be read: timed out"))
        #expect(Rules.stores(failedSound, due: ["sound"]))
        #expect(!Rules.stores(failedSound, due: ["structure"]), "given up at this version: no further attempt")
        #expect(Rules.stores(run("structure", [.broken]), due: ["structure"]))
        // The background's answer for an audio-only file never replaces a grade asked for by hand.
        let audioOnly = run("sound", outcome: .notApplicable(reason: "audio-only: structure check only"))
        #expect(!Rules.stores(audioOnly, due: ["structure"]))
        #expect(Rules.stores(audioOnly, due: ["sound", "structure"]))
        #expect(!Rules.stores(run("structure"), due: []))
    }

    @Test("LOGIC: header probes go in path order; sound decodes smallest file first")
    func order() {
        let items = [Rules.Ordered(index: 0, path: "/Volumes/Synthetic/b/clip.mov", sizeBytes: 900),
                     Rules.Ordered(index: 1, path: "/Volumes/Synthetic/a/clip.mov", sizeBytes: 5_000),
                     Rules.Ordered(index: 2, path: "/Volumes/Synthetic/c/clip.mov", sizeBytes: 10),
                     Rules.Ordered(index: 3, path: "/Volumes/Synthetic/a/a.mov", sizeBytes: 10)]
        #expect(Rules.headerOrder(items) == [3, 1, 0, 2])
        #expect(Rules.soundOrder(items) == [3, 2, 0, 1])
    }

    @Test("LOGIC: batch boundaries — 25 files' runs, or 30 s with anything waiting; nothing waiting is never a write")
    func batch() {
        let rule = Rules.BatchRule()
        #expect(!rule.isDue(pendingFiles: 0, secondsSinceLastWrite: 9_999))
        #expect(!rule.isDue(pendingFiles: 24, secondsSinceLastWrite: 29.9))
        #expect(rule.isDue(pendingFiles: 25, secondsSinceLastWrite: 0))
        #expect(rule.isDue(pendingFiles: 1, secondsSinceLastWrite: 30))
        #expect(Rules.BatchRule(files: 0, seconds: 5).files == 1, "a batch of nothing is not a rule")
    }

    @Test("the consent guard: three unanswered probes from the start leave the volume and nothing is stored for them")
    func silentVolume() {
        var guardian = Rules.VolumeSilenceGuard()
        #expect(guardian.note(driveDidNotAnswer: true) == .hold)
        #expect(guardian.note(driveDidNotAnswer: true) == .hold)
        #expect(guardian.note(driveDidNotAnswer: true) == .stopVolume)
        #expect(guardian.stopped)
        #expect(guardian.note(driveDidNotAnswer: false) == .stopVolume, "left for this pass: nothing more is asked of it")
    }

    @Test("the consent guard: one answer first and the volume is alive — held files are released as real failures, later silences are ordinary")
    func aliveVolume() {
        var early = Rules.VolumeSilenceGuard()
        #expect(early.note(driveDidNotAnswer: true) == .hold)
        #expect(early.note(driveDidNotAnswer: true) == .hold)
        #expect(early.note(driveDidNotAnswer: false) == .store(releaseHeld: true))
        #expect(early.answered && !early.stopped)
        for _ in 0..<5 { #expect(early.note(driveDidNotAnswer: true) == .store(releaseHeld: false)) }

        var healthy = Rules.VolumeSilenceGuard()
        #expect(healthy.note(driveDidNotAnswer: false) == .store(releaseHeld: false))
        #expect(healthy.note(driveDidNotAnswer: true) == .store(releaseHeld: false))
        #expect(Rules.volumeSilentWords == "the volume did not answer (macOS may be waiting for permission to read it)")
        #expect(Rules.VolumeSilenceGuard(limit: 0).limit == 1)
    }
}

@Suite("Issues cell and backfill order — scale", .tags(.scale))
struct IssuesCellScaleTests {

    @Test("SCALE: 100,000 contents — building every cell under 2 s, sorting their keys under 0.5 s, ordering a pass under 1 s",
          .tags(.quietMachine), .timeLimit(.minutes(1)))
    func hundredThousand() {
        let n = 100_000
        let runsByContent: [[DetectorRun]] = (0..<n).map { i in
            switch i % 5 {
            case 0: []
            case 1: [run("structure"), run("sound", [.note])]
            case 2: [run("structure"), run("sound", Array(repeating: .minor, count: 1 + i % 7))]
            case 3: [run("structure", [.broken]), run("sound", [.significant, .minor])]
            default: [run("structure", outcome: .failed(reason: "timed out"))]
            }
        }
        let clock = ContinuousClock()
        var cells: [IssueCell] = []
        let build = clock.measure { cells = runsByContent.map { IssueCell(runs: $0) } }
        #expect(build < .seconds(2), "building 100k cells took \(build)")
        var keys = cells.map(\.sortKey)
        let sort = clock.measure { keys.sort() }
        #expect(sort < .milliseconds(500), "sorting 100k keys took \(sort)")
        #expect(keys.first.map { $0 < IssueCell.rankStride } == true && keys.last == IssueCell.notCheckedSortKey)

        let items = (0..<n).map { IssueBackfillRules.Ordered(index: $0, path: "/Volumes/Synthetic/dir\($0 % 317)/clip\(n - $0).mov",
                                                             sizeBytes: Int64(($0 * 7_919) % 1_000_003)) }
        var header: [Int] = [], sound: [Int] = []
        let order = clock.measure {
            header = IssueBackfillRules.headerOrder(items)
            sound = IssueBackfillRules.soundOrder(items)
        }
        #expect(order < .seconds(1), "ordering 100k reads twice took \(order)")
        #expect(header.count == n && sound.count == n)
        #expect(items[sound[0]].sizeBytes <= items[sound[n - 1]].sizeBytes)
    }
}


// MARK: - REVIEW 2026-11-30 (the reviewer's test: red on 2a6778e97, green since)

struct IssuesCellReviewTests {

    @Test("RED IssueCell.swift:79 — one detector looked, another could NOT check: the cell is the same bare grey dot as a file every detector cleared (the list's own headline refuses to say 'No issues found' alone)")
    func aPartlyFailedCheckIsNotTheGreyOfNoneFound() {
        let clean = IssueCell(runs: [run("structure"), run("sound")])
        let partly = IssueCell(runs: [run("structure"), run("sound", outcome: .failed(reason: "ffmpeg could not decode the sound (exit 1)"))])
        #expect(IssueList(runs: [run("structure"), run("sound", outcome: .failed(reason: "x"))]).headline != "No issues found")
        #expect((partly.dot, partly.text) != (clean.dot, clean.text), "what is drawn cannot be told from 'none found'")
        #expect(partly.sortKey != clean.sortKey, "and it sorts among the files with none found")
    }
}
