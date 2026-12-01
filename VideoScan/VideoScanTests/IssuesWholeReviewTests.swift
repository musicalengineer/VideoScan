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

// MARK: - #3 a file proven changed stops showing the old digest's answer

@Suite("Codex #417-3: a stamp that no longer vouches hides the old digest's answer for THAT record", .serialized)
@MainActor
struct IssuesProvenChangedTests {

    @Test("RED #417-3: after Check for Issues finds the stamp no longer describes the file, the record's cell is not the old digest's grey")
    func aProvenChangeHidesTheOldAnswer() async {
        let store = IssueRunStore()
        _ = store.keep([run("structure"), run("sound")], for: hex(21))         // A: clean
        let record = VideoRecord()
        record.filename = "replaced.mov"
        record.fullPath = "/Volumes/Test/replaced.mov"
        record.sizeBytes = 1_000
        record.contentFixity = ContentFixity(digest: hex(21), byteCount: 1_000,
                                             stamp: FileIdentityStamp(device: 1, inode: 1, size: 1_000, mtimeNs: 0))
        let job = IssuesCheckJob(files: [AVSyncSide(record: record)], store: store, soundGrades: SoundGradeResultStore(),
                                 checker: J.checker(), stat: J.steadyStat, vouch: { _ in false })
        job.start()
        await J.until("the job ends") { !job.state.isActive }
        // The display path (column cell, Inspector, dossier, Get Info) no longer answers with A for THIS record.
        #expect(store.fingerprintChanged(record) && store.displayDigest(of: record) == nil)
        let cell = CatalogIssuesCellModel(store: store, digest: store.displayDigest(of: record), card: nil, fileSizeBytes: 1_000,
                                          fingerprintChanged: store.fingerprintChanged(record))
        #expect(cell.dot == nil && cell.help == "The file changed since it was fingerprinted \u{2014} run Full Hashes")
        let section = IssuesSectionModel.current(store: store, digest: CatalogCommit.digest(of: record), liveRecord: record,
                                                 card: nil, fileSizeBytes: 1_000)
        #expect(section.model == IssuesSectionModel.fingerprintChanged && section.digest == nil)
        #expect(store.runs(for: hex(21)).count == 2, "the rows stay: other copies of A keep them")
        let copy = VideoRecord()
        copy.sizeBytes = 1_000
        copy.contentFixity = record.contentFixity
        #expect(store.displayDigest(of: copy) == hex(21), "another record (a copy) still shows A's answer")
        // Full Hashes gives the record a new fixity: the memo no longer applies.
        record.contentFixity = ContentFixity(digest: hex(22), byteCount: 1_000,
                                             stamp: FileIdentityStamp(device: 1, inode: 2, size: 1_000, mtimeNs: 5))
        #expect(!store.fingerprintChanged(record) && store.displayDigest(of: record) == hex(22))
    }
}

// MARK: - #4 Get Info follows the record's live digest

@Suite("Codex #417-4: an open Get Info sheet reads the record's CURRENT digest")
@MainActor
struct IssuesGetInfoLiveDigestTests {

    @Test("RED #417-4: the record is rebound to B while the sheet is open — the sheet's digest is B")
    func theSheetFollowsTheRecord() throws {
        let record = VideoRecord()
        record.sizeBytes = 1_000
        let stamp = FileIdentityStamp(device: 1, inode: 1, size: 1_000, mtimeNs: 0)
        record.contentFixity = ContentFixity(digest: hex(31), byteCount: 1_000, stamp: stamp)
        let request = MediaInfoRequest(record: record, audioDiagnosis: nil, onCheckMedia: {}, onSoundDetails: nil)
        #expect(request.contentDigest == hex(31))
        record.contentFixity = ContentFixity(digest: hex(32), byteCount: 1_000, stamp: stamp)
        #expect(request.contentDigest == hex(32))
        // The sheet's list asks the record at every redraw.
        let sheet = try SourceTree.appCode(named: "MediaOps/CheckMedia/MediaInfoSheet.swift")
        #expect(sheet.contains("IssuesSectionView(store: store, digest: request.contentDigest, liveRecord: request.record,"))
    }
}
