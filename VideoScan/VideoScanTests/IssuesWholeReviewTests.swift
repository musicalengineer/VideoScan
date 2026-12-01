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
