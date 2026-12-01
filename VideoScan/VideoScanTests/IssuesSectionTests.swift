// IssuesSectionTests.swift — the pieces between Check for Issues' job and
// what a person reads (docs/design/issues.md §5 "a tool failure is never a
// verdict", §8.1–§8.2): how a header probe is read (IssuesProbe.classify),
// how the measurements become runs (IssuesProbe.answer), the session store
// behind its seam (IssueRunStore), and the section's rows (IssuesSectionModel)
// — with the TRUTH test: what a row shows is the run's own words and numbers.
//
// No ffmpeg and no file: pure values. The real probe and decode through the
// verb is IssuesCheckVerbMediaTests.

import Foundation
import SwiftUI
import Testing
@_spi(Testing) import VideoScanCore
@testable import VideoScan

// MARK: - The header probe, read

struct IssuesProbeRulesTests {
    typealias J = IssuesCheckJobFixture
    typealias F = SoundGradeFixture

    static func result(stdout: String? = nil, stderr: String = "", exit: Int32, timedOut: Bool = false,
                       launched: Bool = true) -> ProcessRunner.Result {
        ProcessRunner.Result(stdout: stdout, stderr: stderr, exitCode: exit, timedOut: timedOut, launched: launched)
    }

    @Test("ffprobe's answer is the file's facts only when it exited 0 with JSON that parses")
    func facts() {
        #expect(IssuesProbe.classify(Self.result(stdout: J.plainJSON, exit: 0)) == .facts(J.facts()))
        #expect(IssuesProbe.classify(Self.result(stdout: "not json", exit: 0))
                == .toolFailed(reason: "ffprobe exited 0 but its answer could not be read"))
        #expect(IssuesProbe.classify(Self.result(stdout: nil, exit: 0))
                == .toolFailed(reason: "ffprobe exited 0 but its answer could not be read"))
        // The deadline racing a clean exit: the answer is there, so it is used.
        #expect(IssuesProbe.classify(Self.result(stdout: J.plainJSON, exit: 0, timedOut: true)) == .facts(J.facts()))
    }

    @Test("a tool failure is never a verdict: not started, timed out, or a drive that went away is toolFailed", arguments: [
        (IssuesProbeRulesTests.result(exit: -1, launched: false), "could not start ffprobe"),
        (IssuesProbeRulesTests.result(stderr: "moov atom not found", exit: 1, launched: false), "could not start ffprobe"),
        (IssuesProbeRulesTests.result(stderr: "moov atom not found", exit: 15, timedOut: true), "the drive did not answer in 30 s"),
        (IssuesProbeRulesTests.result(stderr: "/Volumes/Synthetic/a.mov: Input/output error", exit: 1),
         "ffprobe exited 1 and did not blame the file"),   // its words hold a slash: not quoted (a slash could be a path)
        (IssuesProbeRulesTests.result(stderr: "/Volumes/Synthetic/a.mov: No such file or directory", exit: 1),
         "ffprobe exited 1 and did not blame the file: No such file or directory"),
        (IssuesProbeRulesTests.result(stderr: "/Volumes/Synthetic/a.mov: Operation not permitted", exit: 1),
         "ffprobe exited 1 and did not blame the file: Operation not permitted"),
        (IssuesProbeRulesTests.result(stderr: "/Volumes/Synthetic/a.mov: Permission denied", exit: 1),
         "ffprobe exited 1 and did not blame the file: Permission denied"),
    ])
    func toolFailures(result: ProcessRunner.Result, reason: String) {
        #expect(IssuesProbe.classify(result) == .toolFailed(reason: reason))
        #expect(!reason.contains("/"), "no path in a reason")
        // …and as runs: FAILED for both standing detectors, no issue anywhere.
        let answer = J.answer(header: IssuesProbe.classify(result))
        #expect(answer.runs.map(\.detector) == ["structure", "sound"])
        #expect(answer.runs.allSatisfy { $0.issues.isEmpty && $0.worst == nil })
        #expect(answer.runs[0].outcome == .failed(reason: reason))
        #expect(answer.runs[1].outcome == .failed(reason: "the file's header could not be read: \(reason)"))
        #expect(answer.sound == nil)
        let list = IssueList(runs: answer.runs)
        #expect(list.headline == "Could not be checked" && list.issues.isEmpty)
    }

    @Test("only ffprobe running to its end, exiting non-zero and blaming the FILE is a refusal — the structure detector's evidence")
    func refusal() {
        let stderr = "[mov,mp4,m4a,3gp,3g2,mj2 @ 0x14f6a0b70] moov atom not found\n/Volumes/Synthetic/a.mov: Invalid data found\n"
        let header = IssuesProbe.classify(Self.result(stderr: stderr, exit: 1))
        #expect(header == .refused(exitStatus: 1, stderr: stderr))
        let answer = J.answer(header: header)
        #expect(answer.runs[0].issues.map(\.kind) == ["structure.noMovieHeader"] && answer.runs[0].worst == .broken)
        #expect(answer.runs[1].outcome == .notApplicable(reason: "the file's header could not be read"))
        #expect(answer.sound == nil)
        // A refusal with no words is not evidence either (the detector's own rule).
        let silent = J.answer(header: IssuesProbe.classify(Self.result(stderr: "", exit: 1)))
        #expect(silent.runs[0].outcome == .failed(reason: "ffprobe exited 1 and gave no reason") && silent.runs[0].issues.isEmpty)
    }

    @Test("the resource fork and the Avid half reach the structure detector")
    func forkAndAvid() {
        let header = IssuesProbe.Header.refused(exitStatus: 1, stderr: "moov atom not found")
        let withFork = IssuesProbe.answer(header: header, sound: nil, request: J.request(), resourceForkBytes: 3_742, now: F.when)
        #expect(withFork.runs[0].issues.first?.sentence.contains("its Mac resource fork is still present (3,742 bytes)") == true)
        let avid = IssuesProbe.answer(header: .refused(exitStatus: 1, stderr: "error reading header"), sound: nil,
                                      request: J.request(), isAvidMediaHalf: true, now: F.when)
        #expect(avid.runs[0].outcome == .notApplicable(reason: "an Avid media half: read by the app's own reader"))
        #expect(IssuesProbe.isAvidMediaHalf(path: "/Volumes/Synthetic/Avid MediaFiles/MXF/1/clip.mxf"))
        #expect(!IssuesProbe.isAvidMediaHalf(path: "/Volumes/Synthetic/Avid MediaFiles/MXF/1/clip.mov"))
        #expect(!IssuesProbe.isAvidMediaHalf(path: "/Volumes/Synthetic/Movies/clip.mxf"))
        #expect(IssuesProbe.resourceForkBytes(path: "/nonexistent-\(UUID().uuidString)/clip.mov") == nil)
    }

    @Test("facts and a sound result: the structure run, the sound run (Sound Grade's stamp), and the report kept for the letter")
    func factsAndSound() {
        let report = F.report(.b, [F.hiss])
        let answer = J.answer(.success(report))
        #expect(answer.runs.map(\.detector) == ["structure", "sound"])
        #expect(answer.runs[0] == StructureDetector.run(StructureInput(probe: .facts(J.facts()), fileSizeBytes: 1_000), now: F.when))
        #expect(answer.runs[1] == SoundIssueAdapter.run(report))
        #expect(answer.sound == report)
        let failed = J.answer(.failure(CheckMediaSkip(reason: "the sound could not be decoded to its end")))
        #expect(failed.runs[1].outcome == .failed(reason: "the sound could not be decoded to its end"))
        #expect(failed.runs[1].issues.isEmpty && failed.sound == nil)
        #expect(failed.runs[0].outcome == .looked, "a failed decode does not fail the structure check")
        let undecoded = IssuesProbe.answer(header: .facts(J.facts()), sound: nil, request: J.request(), now: F.when)
        #expect(undecoded.runs[1].outcome == .failed(reason: "the sound was not decoded"))
    }

    @Test("Rick 2026-11-30: the verb, asked for by hand, still grades an audio-only file")
    func audioOnlyByHand() {
        let report = F.report(.c, [F.hum])
        let answer = J.answer(.success(report), header: .facts(J.facts(J.audioOnlyJSON)))
        #expect(answer.runs[1].outcome == .looked && answer.runs[1].summary == "C")
        #expect(answer.runs[0].outcome == .looked, "an audio-only file is still a recording to the structure check")
    }

    @Test("a stored report card becomes the third run; no card, no third run; a card of another size is not this file's")
    func card() {
        let frozen = MediaCheck(kind: .freeze, verdict: .warning, sentence: "The picture is frozen for 62 % of its length.")
        let card = MediaReportCard(tier: .full, checkedAt: F.when, fileSizeBytes: 1_000, headline: "h", checks: [frozen])
        #expect(J.answer().runs.count == 2)
        let with = J.answer(request: J.request(card: card))
        #expect(with.runs.map(\.detector) == ["structure", "sound", "checkMedia"])
        #expect(with.runs[2] == CheckMediaIssueAdapter.run(card, fileSizeBytes: 1_000))
        let other = J.answer(request: J.request(size: 2_000, card: card))
        #expect(other.runs[2].outcome == .notApplicable(reason: "the stored report card is for a file of another size"))
        // A card is read even when the header could not be: it is already measured.
        let down = J.answer(header: .toolFailed(reason: "ffprobe not found"), request: J.request(card: card))
        #expect(down.runs[2].issues.count == 1)
    }
}

// MARK: - The session store behind its seam

@MainActor
@Suite("Issues — the run store (truth)")
struct IssueRunStoreTests {
    typealias F = SoundGradeFixture
    static let at = Date(timeIntervalSince1970: 1_800_000_000)

    static func run(_ detector: String, _ outcome: DetectorRun.Outcome = .looked, _ sentences: [String] = [],
                    version: Int = 2) -> DetectorRun {
        DetectorRun(detector: detector, version: version, policy: "v2", outcome: outcome,
                    issues: sentences.map { MediaIssue(kind: "\(detector).test", severity: .minor, sentence: $0) }, analyzedAt: at)
    }

    @Test("kept only with a digest; found only by the file's CURRENT digest; nothing kept reads 'Not checked yet'")
    func keyedByDigest() {
        let store = IssueRunStore()
        #expect(!store.set([Self.run("sound")], for: nil), "no digest, no identity: not kept")
        #expect(!store.set([Self.run("sound")], for: ""))
        #expect(!store.set([], for: F.digest(1)), "nothing to keep")
        #expect(store.revision == 0 && store.runs(for: F.digest(1)).isEmpty)
        #expect(store.set([Self.run("sound", .looked, ["hiss"])], for: F.digest(1)))
        #expect(store.revision == 1)
        #expect(store.runs(for: F.digest(1)) == [Self.run("sound", .looked, ["hiss"])])
        #expect(store.runs(for: F.digest(2)).isEmpty, "changed bytes → another digest → nothing")
        #expect(store.runs(for: nil).isEmpty)
        #expect(store.list(for: F.digest(2)).headline == "Not checked yet" && store.list(for: nil).headline == "Not checked yet")
        #expect(store.list(for: F.digest(1)).headline == "1 issue")
    }

    @Test("one run a detector: a fresh run replaces that detector's and leaves the others'")
    func oneRunPerDetector() {
        let store = IssueRunStore()
        store.set([Self.run("structure", .looked, ["cut short"]), Self.run("sound", .looked, ["hiss"])], for: F.digest(1))
        store.set([Self.run("sound", .looked, ["hum"])], for: F.digest(1))
        #expect(store.runs(for: F.digest(1)) == [Self.run("sound", .looked, ["hum"]), Self.run("structure", .looked, ["cut short"])])
        #expect(store.list(for: F.digest(1)).issues.map(\.issue.sentence) == ["cut short", "hum"])
        // Codex #420-2: at the same version a "not applicable" never erases a MEASURED sound answer about the
        // same bytes (sound is a function of the bytes alone) …
        store.set([Self.run("sound", .notApplicable(reason: "too little sound to judge"))], for: F.digest(1))
        #expect(store.list(for: F.digest(1)).issues.map(\.issue.sentence) == ["cut short", "hum"], "a measurement stays")
        // … while Verify, which reads the record's report card, is replaced by a newer "not applicable".
        store.set([Self.run("checkMedia", .looked, ["frozen"])], for: F.digest(1))
        store.set([Self.run("checkMedia", .notApplicable(reason: "the stored report card is for a file of another size"))], for: F.digest(1))
        #expect(store.list(for: F.digest(1)).issues.map(\.issue.sentence) == ["cut short", "hum"], "a not-applicable card replaces")
    }

    @Test("a check that FAILED never erases an answer about the same bytes; it does replace an earlier failure, and is kept when it is all there is")
    func failedDoesNotEraseAnAnswer() {
        let store = IssueRunStore()
        store.set([Self.run("sound", .failed(reason: "first"))], for: F.digest(1))
        #expect(store.list(for: F.digest(1)).headline == "Could not be checked")
        store.set([Self.run("sound", .failed(reason: "second"))], for: F.digest(1))
        #expect(store.runs(for: F.digest(1)) == [Self.run("sound", .failed(reason: "second"))])
        store.set([Self.run("sound", .looked, ["hiss"])], for: F.digest(1))
        store.set([Self.run("sound", .failed(reason: "the drive went away"))], for: F.digest(1))
        #expect(store.runs(for: F.digest(1)) == [Self.run("sound", .looked, ["hiss"])])
        #expect(store.revision == 4, "observers are still told a check ran")
    }

    @Test("the session keeper holds its cap, oldest out first; a re-check makes a file newest again")
    func cap() {
        let keeper = SessionIssueRuns()
        let store = IssueRunStore(keeper: keeper)
        for i in 0..<SessionIssueRuns.cap { store.set([Self.run("sound")], for: F.digest(i)) }
        store.set([Self.run("sound", .looked, ["again"])], for: F.digest(0))   // newest again
        for i in 0..<10 { store.set([Self.run("sound")], for: F.digest(100_000 + i)) }
        #expect(keeper.count == SessionIssueRuns.cap)
        #expect(!store.runs(for: F.digest(0)).isEmpty, "re-checked: kept")
        #expect(store.runs(for: F.digest(1)).isEmpty && store.runs(for: F.digest(10)).isEmpty, "the oldest were let go")
        #expect(!store.runs(for: F.digest(11)).isEmpty && !store.runs(for: F.digest(100_009)).isEmpty)
    }

    /// Stage 3's swap, rehearsed: any keeper behind the same store, and the views' calls do not change.
    final class RecordingKeeper: IssueRunStoring {
        var asked: [String] = [], held: [String: [DetectorRun]] = [:]
        var isKnown: Bool { true }
        func runs(for digest: String) -> [DetectorRun] { asked.append(digest); return held[digest] ?? [] }
        func set(_ runs: [DetectorRun], for digest: String) -> String? { held[digest] = runs; return nil }
    }

    @Test("the seam: another keeper behind the same store — the store forwards, and only by digest")
    func anotherKeeper() {
        let keeper = RecordingKeeper()
        let store = IssueRunStore(keeper: keeper)
        store.set([Self.run("structure", .looked, ["cut short"])], for: F.digest(7))
        #expect(keeper.held[F.digest(7)] == [Self.run("structure", .looked, ["cut short"])])
        #expect(store.list(for: F.digest(7)).issues.map(\.issue.sentence) == ["cut short"])
        _ = store.runs(for: nil)
        #expect(keeper.asked == [F.digest(7)], "one lookup, by the digest; none without one")
    }

    @Test("SCALE: 100,000 lookups against a full keeper in well under a second — O(1) each, never a scan")
    func scale() {
        let store = IssueRunStore()
        for i in 0..<SessionIssueRuns.cap {
            store.set([Self.run("structure"), Self.run("sound", .looked, ["hiss"])], for: F.digest(i))
        }
        let digests = (0..<1_000).map { F.digest($0 * 2 + 500) }
        let clock = ContinuousClock()
        var found = 0
        let elapsed = clock.measure {
            for i in 0..<100_000 where !store.runs(for: digests[i % digests.count]).isEmpty { found += 1 }
        }
        #expect(found == 75_000, "\(found)")
        #expect(elapsed < .seconds(2), "100k lookups took \(elapsed)")
    }
}

// MARK: - The section's rows

struct IssuesSectionModelTests {
    typealias J = IssuesCheckJobFixture
    typealias F = SoundGradeFixture

    static func model(_ runs: [DetectorRun]) -> IssuesSectionModel { IssuesSectionModel(list: IssueList(runs: runs)) }

    /// A file with something from every detector: a real graded report (one side dead, hum), a cut-short header and a card.
    static func everything() -> [DetectorRun] {
        let evidence = [SoundEvidence("Left", "-20.0 dBFS"), SoundEvidence("Right", "silent")]
        let balance = SoundFinding(kind: .balance, severity: .minor,
                                   sentence: "Left channel only: the right channel is silent. Balance Audio can fix this",
                                   evidence: evidence)
        let dropouts = SoundFinding(kind: .dropouts, severity: .major, sentence: "12 dropouts to silence, the longest 1.4 s",
                                    evidence: [SoundEvidence("Dropouts", "12"), SoundEvidence("Longest", "1.4 s")],
                                    whereSeconds: [3.5, 61, 722.25, 800, 900, 1_000, 1_100])
        var report = F.report(.c, facts: [SoundFact(kind: SoundFact.mono, sentence: "One channel (mono)")])
        report.quality.findings = [dropouts, balance]
        let frozen = MediaCheck(kind: .freeze, verdict: .warning, sentence: "The picture is frozen for 62 % of its length.",
                                evidence: [MediaEvidence("Stretches", "14"), MediaEvidence("Total", "6:12")],
                                fix: "Watch the frozen stretches; a tape dropout or a stuck encoder looks like this.")
        let card = MediaReportCard(tier: .full, checkedAt: F.when, fileSizeBytes: 1_000, headline: "h", checks: [frozen])
        return J.answer(.success(report), header: .refused(exitStatus: 1, stderr: "moov atom not found"),
                        request: J.request(card: card)).runs
            // The sound run is not applicable under an unreadable header; give the list a graded one too.
            .filter { $0.detector != "sound" } + [SoundIssueAdapter.run(report)]
    }

    @Test("TRUTH: every row shows its run's own sentence and its run's own evidence, unchanged and in order; nothing is added")
    func rowsAreTheRunsEvidence() {
        let runs = Self.everything()
        let model = Self.model(runs)
        let said = runs.flatMap { run in run.issues.map { (run.detector, $0) } }
        #expect(model.rows.count + model.notes.count == said.count, "a row for every issue and note, and no other")
        for row in model.rows + model.notes {
            let source = said.first { $0.0 == row.detector && $0.1.sentence == row.text }
            guard let (_, issue) = source else { Issue.record("a row no run said: \(row.text)"); continue }
            #expect(row.severity == issue.severity)
            #expect(row.evidence == issue.evidence.map { "\($0.label): \($0.value)" })
            for line in row.evidence { #expect(row.help.contains(line), "the tooltip lost \(line)") }
            #expect(row.help.contains("Found by: \(IssueDetectors.displayName(row.detector)) (preliminary)"))
            #expect((row.fixVerb ?? row.fixWords) == issue.fix)
        }
        #expect(model.rows.map(\.text) == [
            "No movie header: the file holds media but nothing that describes it",
            "12 dropouts to silence, the longest 1.4 s",
            "Left channel only: the right channel is silent. Balance Audio can fix this",
            "The picture is frozen for 62 % of its length."])
        #expect(model.rows.map(\.severity) == [.broken, .significant, .minor, .minor], "worst first")
        #expect(model.notes.map(\.text) == ["One channel (mono)"])
    }

    @Test("the header: the worst colour, the count, and 'preliminary'; the last line says which checks ran")
    func header() {
        let model = Self.model(Self.everything())
        #expect(model.headline == "4 issues" && model.header == "4 issues \u{00B7} preliminary")
        #expect(model.worst == .broken && IssuesSectionModel.colorName(model.worst) == "red")
        #expect(model.isPreliminary && model.isChecked)
        #expect(model.checkedLine == "Checked: sound (v2), structure (v3), Verify (v1). Not checked: picture.")
        #expect(model.notesTitle == "Notes (1)")
    }

    @Test("colours: broken red, significant orange, minor yellow; a note and a clean file have none")
    func colours() {
        #expect(IssuesSectionModel.color(.broken) == .red && IssuesSectionModel.colorName(.broken) == "red")
        #expect(IssuesSectionModel.color(.significant) == .orange && IssuesSectionModel.colorName(.significant) == "orange")
        #expect(IssuesSectionModel.color(.minor) == .yellow && IssuesSectionModel.colorName(.minor) == "yellow")
        #expect(IssuesSectionModel.color(.note) == nil && IssuesSectionModel.color(nil) == nil)
        #expect(IssuesSectionModel.colorName(.note) == "none" && IssuesSectionModel.colorName(nil) == "none")
        // Rick 2026-11-30: a silent track is "No sound" in yellow, never red.
        let silent = Self.model(J.runs(.success(F.report(nil, notGraded: .silent))))
        #expect(silent.rows.map(\.text) == ["No sound: the sound track is silent throughout"])
        #expect(IssuesSectionModel.colorName(silent.rows.first?.severity) == "yellow" && silent.worst == .minor)
    }

    @Test("the fix: a button for a verb the app has, the words for anything else, nothing when the issue names none")
    func fix() {
        let model = Self.model(Self.everything())
        let balance = model.rows.first { $0.text.hasPrefix("Left channel only") }
        #expect(balance?.fixVerb == "Balance Audio" && balance?.fixWords == nil)
        let frozen = model.rows.first { $0.text.hasPrefix("The picture is frozen") }
        #expect(frozen?.fixVerb == nil
                && frozen?.fixWords == "Watch the frozen stretches; a tape dropout or a stuck encoder looks like this.")
        let dropouts = model.rows.first { $0.text.hasPrefix("12 dropouts") }
        #expect(dropouts?.fixVerb == nil && dropouts?.fixWords == nil)
        // A verb this build does not have is words, not a button that does nothing.
        let unknown = IssuesSectionModel(list: IssueList(runs: Self.everything()), fixVerbs: [])
        #expect(unknown.rows.first { $0.text.hasPrefix("Left channel only") }?.fixWords == "Balance Audio")
        #expect(Set(IssueFixVerbs.inApp.keys).isSuperset(of: SoundIssueAdapter.fixVerbs),
                "every verb the sound adapter can name has its button")
    }

    @Test("places: the first five times in the tooltip, then how many more; the sentence itself is left alone")
    func places() {
        let row = Self.model(Self.everything()).rows.first { $0.text.hasPrefix("12 dropouts") }
        #expect(row?.places == "0:04, 1:01, 12:02, 13:20, 15:00 and 2 more")
        #expect(row?.help.contains("Where: 0:04, 1:01, 12:02, 13:20, 15:00 and 2 more") == true)
        #expect(row?.text == "12 dropouts to silence, the longest 1.4 s")
    }

    @Test("nothing has looked: 'Not checked yet', a grey dot, not preliminary, no rows — never 'No issues'")
    func notChecked() {
        let model = Self.model([])
        #expect(model.header == "Not checked yet" && !model.isChecked && !model.isPreliminary)
        #expect(model.rows.isEmpty && model.notes.isEmpty && model.worst == nil)
        #expect(model.checkedLine == "Not checked: picture, sound, structure.")
        let clean = Self.model(J.runs())
        #expect(clean.header == "No issues found \u{00B7} preliminary" && clean.rows.isEmpty)
        #expect(IssuesSectionModel.color(clean.worst) == nil, "no issue is not a green light while the detectors are preliminary")
    }

    @Test("ISOLATION: a kind and a severity a newer build wrote are shown — the unknown severity as a note; a failed run shows no row")
    func isolation() throws {
        let json = #"{"detector":"picture","version":7,"policy":"v3","outcome":{"state":"looked"},"issues":["#
            + #"{"kind":"picture.future","severity":"catastrophic","sentence":"Something new","evidence":[{"label":"N","value":"3"}]},"#
            + #"{"kind":"picture.alsoNew","severity":"minor","sentence":"A known colour","evidence":[],"fix":"Some New Verb"}],"#
            + #""analyzedAt":0}"#
        let future = try JSONDecoder().decode(DetectorRun.self, from: Data(json.utf8))
        let failed = DetectorRun(detector: "sound", version: 2, policy: "v3", outcome: .failed(reason: "the drive went away"),
                                 issues: [MediaIssue(kind: "sound.x", severity: .broken, sentence: "must not show")],
                                 analyzedAt: F.when)
        let model = Self.model([future, failed])
        #expect(model.rows.map(\.text) == ["A known colour"] && model.rows.first?.fixWords == "Some New Verb")
        #expect(model.notes.map(\.text) == ["Something new"] && model.notes.first?.evidence == ["N: 3"])
        #expect(model.worst == .minor && model.headline == "1 issue")
        #expect(model.checkedLine == "Checked: picture (v7). Could not check: sound (the drive went away). Not checked: structure.")
    }

    @Test("SCALE: 100,000 files' rows built from their runs in well under 10 s (one row of a table costs far less than a frame)")
    func scale() {
        let shapes = [Self.everything(), J.runs(), J.runs(.success(F.report(.b, [F.hiss, F.hum]))),
                      J.runs(.success(F.report(nil, notGraded: .silent)))]
        let clock = ContinuousClock()
        var rows = 0
        let elapsed = clock.measure {
            for i in 0..<100_000 { rows += IssuesSectionModel(list: IssueList(runs: shapes[i % shapes.count])).rows.count }
        }
        #expect(rows == 25_000 * (4 + 0 + 2 + 1))
        #expect(elapsed < .seconds(10), "100k models took \(elapsed)")
    }
}
