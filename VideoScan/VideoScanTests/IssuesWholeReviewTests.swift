// IssuesWholeReviewTests.swift — the red tests for Codex #417, the review of
// the Issues module as a whole (stages 1–4 together). One suite per finding;
// each test was seen RED before its fix (the commit's red/green table).
//
// Synthetic digests, names and sentences only; no media of Rick's.

import Combine
import Foundation
import Testing
@testable import VideoScan
import VideoScanCore

private let earlier = Date(timeIntervalSince1970: 1_796_000_000)
private let later = earlier.addingTimeInterval(600)

private func hex(_ n: Int) -> String { String(format: "%064x", n) }

private func run(_ detector: String, _ severities: [IssueSeverity] = [], outcome: DetectorRun.Outcome = .looked,
                 version: Int = 3, at: Date = earlier) -> DetectorRun {
    DetectorRun(detector: detector, version: version, policy: "v\(version)", outcome: outcome,
                issues: severities.enumerated().map {
                    MediaIssue(kind: "\(detector).synthetic\($0.offset)", severity: $0.element, sentence: "Synthetic finding \($0.offset)")
                }, analyzedAt: at)
}

/// A keeper that refuses while `refusal` is set and otherwise stores, telling
/// its followers which content's rows it rewrote — as IssueStore does after a
/// commit (`.contents`). Stores by the one replacement rule, like the door.
@MainActor
private final class ScriptedKeeper: IssueRunStoring {
    var refusal: String?
    private var held: [String: [String: DetectorRun]] = [:]
    let rows = PassthroughSubject<IssueRowsChange, Never>()
    var isKnown: Bool { true }

    func runs(for digest: String) -> [DetectorRun] {
        (held[digest.lowercased()] ?? [:]).values.sorted { $0.detector < $1.detector }
    }

    func set(_ runs: [DetectorRun], for digest: String) -> String? {
        if let refusal { return refusal }
        let key = digest.lowercased()
        for run in runs { held[key, default: [:]][run.detector] = run }
        rows.send(.contents([key]))
        return nil
    }

    var stored: [String] { Array(held.keys) }
}

@MainActor
private func overlay() -> (ScriptedKeeper, IssueRunStore) {
    let keeper = ScriptedKeeper()
    let store = IssueRunStore()
    store.adopt(keeper: keeper, changes: Empty().eraseToAnyPublisher())
    store.follow(rows: keeper.rows.eraseToAnyPublisher(), stored: { keeper.stored }, sortKeys: IssueSortKeyBoard())
    return (keeper, store)
}

// MARK: - #2 the session-only overlay is reconciled per detector

@Suite("Codex #417-2: a store commit removes only the session-only runs it superseded")
@MainActor
struct IssuesSessionOverlayReconcileTests {

    @Test("RED #417-2: a background structure commit does not erase an unsaved sound finding for the same content")
    func aStructureCommitKeepsTheUnsavedSound() throws {
        let (keeper, store) = overlay()
        keeper.refusal = "the catalog is held by a job"
        guard case .sessionOnly = store.keep([run("sound", [.significant])], for: hex(1)) else {
            Issue.record("expected session-only"); return
        }
        keeper.refusal = nil
        // The background pass stores a clean structure run for the content (straight to the keeper).
        _ = keeper.set([run("structure", at: later)], for: hex(1))
        #expect(store.runs(for: hex(1)).map(\.detector) == ["sound", "structure"])
        #expect(store.cell(for: hex(1)).sortKey == IssueCell(runs: [run("sound", [.significant]), run("structure")]).sortKey)
        #expect(store.list(for: hex(1)).worst == .significant, "never 'No issues found' while the sound finding stands")
    }

    @Test("RED #417-2: the verb's own successful store of ONE detector keeps the other detector's unsaved run")
    func aKeptRunKeepsTheOtherUnsavedDetector() {
        let (keeper, store) = overlay()
        keeper.refusal = "a viewer session"
        _ = store.keep([run("sound", [.minor]), run("structure", [.broken])], for: hex(2))
        keeper.refusal = nil
        #expect(store.keep([run("structure", at: later)], for: hex(2)) == .kept)
        let shown = store.runs(for: hex(2))
        #expect(shown.map(\.detector) == ["sound", "structure"])
        #expect(shown.first { $0.detector == "sound" }?.issues.count == 1, "the unsaved sound run still shows")
        #expect(shown.first { $0.detector == "structure" }?.issues.isEmpty == true, "the newer stored structure run shows")
    }

    @Test("a stored answer that supersedes the unsaved run (same version, as new or newer) replaces it")
    func aNewerStoredAnswerSupersedes() {
        let (keeper, store) = overlay()
        keeper.refusal = "held"
        _ = store.keep([run("sound", [.minor])], for: hex(3))
        keeper.refusal = nil
        _ = keeper.set([run("sound", at: later)], for: hex(3))
        #expect(store.runs(for: hex(3)) == [run("sound", at: later)], "the newer stored clean answer shows, not the older unsaved one")
    }

    @Test("a stored FAILED run never supersedes an unsaved good answer of the same version")
    func aStoredFailureDoesNotSupersede() {
        let (keeper, store) = overlay()
        keeper.refusal = "held"
        _ = store.keep([run("sound", [.minor])], for: hex(4))
        keeper.refusal = nil
        _ = keeper.set([run("sound", outcome: .failed(reason: "the drive did not answer"), at: later)], for: hex(4))
        #expect(store.runs(for: hex(4)).first?.issues.count == 1, "the session's good answer still shows")
    }

    @Test("RED #420-2: a later 'not applicable' (the background's 'audio-only: structure check only') never supersedes a MEASURED session-only sound run")
    func aNonCheckNeverSupersedesAMeasurement() {
        let (keeper, store) = overlay()
        keeper.refusal = "held"
        _ = store.keep([run("sound", [.significant])], for: hex(6))
        keeper.refusal = nil
        _ = keeper.set([run("sound", outcome: .notApplicable(reason: "audio-only: structure check only"), at: later)], for: hex(6))
        #expect(store.runs(for: hex(6)).first?.outcome == .looked, "the measured finding still shows")
        #expect(store.list(for: hex(6)).worst == .significant)
    }

    @Test("an older detector version stored later does not supersede a newer unsaved run")
    func anOlderVersionDoesNotSupersede() {
        let (keeper, store) = overlay()
        keeper.refusal = "held"
        _ = store.keep([run("structure", [.minor], version: 3)], for: hex(5))
        keeper.refusal = nil
        _ = keeper.set([run("structure", version: 2, at: later)], for: hex(5))
        #expect(store.runs(for: hex(5)).first?.version == 3)
    }
}

private typealias J = IssuesCheckJobFixture
private typealias F = SoundGradeFixture

// MARK: - #9 every presentation of a preliminary detector says so

@Suite("Codex #417-9: the Sound Quality line and the job's result words carry 'preliminary'")
@MainActor
struct IssuesPreliminaryWordsTests {

    @Test("RED #417-9: the Sound Quality line of a graded file says preliminary while the sound detector is")
    func soundLineSaysPreliminary() {
        #expect(IssueDetectors.isPreliminary(detector: IssueDetectors.sound, version: SoundGradeReport.currentAnalyzerVersion))
        #expect(SoundGradeResultStore.line(for: F.report(.a)) == "A \u{2014} nothing found (preliminary)")
        #expect(SoundGradeResultStore.line(for: F.report(.b, [F.hiss])).hasSuffix("(preliminary)"))
        #expect(!SoundGradeResultStore.line(for: F.report(nil)).contains("preliminary"), "nothing was graded: nothing to qualify")
    }

    @Test("RED #417-9: the verb's result words for a checked file, and for several, say preliminary")
    func jobWordsSayPreliminary() {
        #expect(IssuesCheckJob.summary([.checked(J.runs())]) == "No issues found \u{00B7} sound A \u{00B7} preliminary")
        #expect(IssuesCheckJob.summary([.checked(J.runs()), .checked(J.runs())]).hasSuffix("\u{00B7} preliminary"))
        #expect(!IssuesCheckJob.summary([.refused("x"), .failed("y")]).contains("preliminary"), "nothing looked: nothing to qualify")
    }
}

// MARK: - #10 an unreadable row promises nothing

@Suite("Codex #417-10: an unreadable stored row says it is eligible, never that it will be analyzed")
@MainActor
struct IssuesUnreadableWordsTests {

    private func store(refusal: String?) -> IssueStore {
        let store = IssueStore()
        store.attach(IssueRunCatalogBacking(repository: GRDBCatalogRepository(host: "issues-417-words"),
                                            writeRefusal: { refusal }, commit: { _, _ in nil }))
        let poisoned = run("structure", outcome: .failed(reason: "x"))
        let row = IssueStore.Loaded(digest: hex(7), decoded: CatalogRow.IssueRunDecoded(run: poisoned, attempts: 0, readable: false))
        _ = store.apply([row], takenAt: store.commitEpoch)
        return store
    }

    @Test("RED #417-10: a session that can store: 'eligible to be checked again' and the two ways to do it — no promise")
    func writableSessionSaysEligible() {
        let reason = store(refusal: nil).runs(for: hex(7)).first?.outcome
        #expect(reason == .failed(reason: "the stored result could not be read; eligible to be checked again "
                                  + "(Analyze \u{25B8} Issues \u{25B8} Run now, or Check for Issues)"))
    }

    @Test("RED #417-10: a viewer session says a new check cannot be stored here")
    func viewerSessionSaysItCannotStore() {
        guard case .failed(let reason) = store(refusal: "a viewer session").runs(for: hex(7)).first?.outcome else {
            Issue.record("expected the failed stand-in"); return
        }
        #expect(!reason.contains("will be analyzed") && !reason.contains("eligible"))
        #expect(reason == "the stored result could not be read; a new check cannot be stored in this session (a viewer session)")
    }
}

// MARK: - #1 a row with no stamp to vouch with stores nothing

@Suite("Codex #417-1: a digest with no stamp to vouch for the file stores no result", .serialized)
@MainActor
struct IssuesNoStampTests {

    @Test("RED #417-1: an archive-fixity-only row (no stamp): the verb refuses like 'no whole-file fingerprint yet' and stores nothing")
    func noStampStoresNothing() async {
        let store = IssueRunStore()
        let file = J.file("archived.mov", digest: hex(11), fixity: nil)      // the digest came from an archive fixity
        let job = IssuesCheckJob(files: [file], store: store, soundGrades: SoundGradeResultStore(),
                                 checker: J.checker(), stat: J.steadyStat)  // the PRODUCTION vouch
        job.start()
        await J.until("the job ends") { !job.state.isActive }
        #expect(store.runs(for: hex(11)).isEmpty, "nothing is stored under a digest no stamp vouches for")
        guard case .refused(let why)? = job.items.first?.outcome else {
            Issue.record("expected refused: \(String(describing: job.items.first?.outcome))"); return
        }
        #expect(why.contains("Full Hashes"), "\(why)")
    }
}

// MARK: - #420-8 a silent sound report is a measurement: preliminary too

@Suite("Codex #420-8: a measured 'not graded — silent' line says preliminary")
@MainActor
struct IssuesSilentPreliminaryTests {
    @Test("RED #420-8: 'not graded — silent throughout' is the detector's measured answer: it carries (preliminary)")
    func silentIsPreliminary() {
        #expect(SoundGradeResultStore.line(for: F.report(nil, notGraded: .silent)) == "not graded \u{2014} silent throughout (preliminary)")
        #expect(SoundGradeResultStore.line(for: F.report(nil, notGraded: .noSound)) == "not graded \u{2014} no sound track",
                "nothing measured (no sound track): nothing to qualify")
    }
}

// MARK: - Codex #423 (round 2's closing pass)

@Suite("Codex #423: structure answers depend on the path too; the kept-earlier words say why")
@MainActor
struct IssuesRound2ClosingTests {

    @Test("RED #423-1: an Avid media half's 'not applicable' REPLACES an earlier 'could not be read' (broken) structure verdict for the same digest")
    func structureCorrectionReplaces() {
        let (keeper, store) = overlay()
        let unreadable = StructureDetector.run(StructureInput(probe: .unreadable(exitStatus: 1, stderr: "error reading header\n"),
                                                              fileSizeBytes: 1_000), now: earlier)
        let avidHalf = StructureDetector.run(StructureInput(probe: .unreadable(exitStatus: 1, stderr: "error reading header\n"),
                                                            fileSizeBytes: 1_000, isAvidMediaHalf: true), now: later)
        #expect(unreadable.outcome == .looked && unreadable.worst == .broken && avidHalf.outcome != .looked)
        _ = store.keep([unreadable], for: hex(41))
        _ = store.keep([avidHalf], for: hex(41))
        #expect(store.runs(for: hex(41)) == [avidHalf], "the path-dependent correction replaces the broken verdict")
        keeper.refusal = "held"
        _ = store.keep([unreadable], for: hex(42))
        keeper.refusal = nil
        _ = keeper.set([avidHalf], for: hex(42))
        #expect(store.runs(for: hex(42)) == [avidHalf], "and supersedes a session-only broken verdict")
    }

    @Test("RED #423-2: the kept-earlier words say why — a failure could not finish; a skip or not-applicable says less than a measurement")
    func keptEarlierWords() {
        let failed = IssueStore.Item(digest: hex(43), run: run("sound", outcome: .failed(reason: "x")))
        let skipped = IssueStore.Item(digest: hex(43), run: run("sound", outcome: .notApplicable(reason: "audio-only: structure check only")))
        #expect(IssueStore.words(.keptEarlier, failed)
                == "the earlier answer of sound version 3 stays: a check that could not finish does not replace it")
        #expect(IssueStore.words(.keptEarlier, skipped)
                == "the earlier answer of sound version 3 stays: it was measured, and this run (not applicable) says less about the same bytes")
    }
}
