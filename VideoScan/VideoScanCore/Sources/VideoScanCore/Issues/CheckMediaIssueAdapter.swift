// CheckMediaIssueAdapter.swift (VideoScanCore/Issues)
// ONE SENTENCE: the `checkMedia` detector of Issues — a stored Check Media
// report card (`MediaReportCard`) read as a `DetectorRun`: each Problem row
// an issue, each Warning row a lesser one, in the card's own words.
//
// Design: docs/design/issues.md §4 (the checkMedia row). Check Media stays
// the deep, on-demand look at one file; this only repeats what its last
// card said, at no cost (the card is already measured and stored).
//
// AN ADAPTER, NOT A JUDGE (hard rule 4): nothing is re-derived. A row's
// sentence, evidence and suggested fix are carried over unchanged — except
// that a path in them is removed (a card can quote ffprobe's raw line) —
// and its verdict alone decides the colour:
//   Problem → .significant — and .broken where the row's own sentence says
//             the file cannot be opened, played or read (the card Check
//             Media writes for a file ffprobe cannot open: "It can't be
//             opened: …")
//   Warning → .minor
//   OK, not run → not an issue (a quick card has some sixteen not-run rows)
// A card whose every row did not run looked at nothing: FAILED, never "no
// issues". A card for a file of another size is not this file's card.
//
// PURE: values in, a value out.

import Foundation

public enum CheckMediaIssueAdapter {
    public static let name = "checkMedia"
    /// Bump on any change to how a card is read (design §7).
    public static let version = 1

    static let unreadableReason = "the stored report card could not be read"
    static let nothingRanReason = "the report card's checks did not run"
    static let otherSizeReason = "the stored report card is for a file of another size"

    /// How a card says the file cannot be used at all, in its own words.
    /// Matched without case and with either apostrophe.
    static let cannotBeUsedPhrases = [
        "can't be opened", "cannot be opened", "can't be played", "cannot be played", "can't be read", "cannot be read",
    ]

    /// A stored card's JSON (`media_checks.card`). JSON that cannot be read
    /// here — damaged, or a newer build's with a check this build does not
    /// know — is FAILED, never a crash and never "no issues".
    public static func run(cardJSON: Data, fileSizeBytes: Int64? = nil, now: Date) -> DetectorRun {
        guard let card = try? JSONDecoder().decode(MediaReportCard.self, from: cardJSON) else {
            return DetectorRun(detector: name, version: version, policy: "", outcome: .failed(reason: unreadableReason),
                               analyzedAt: now)
        }
        return run(card, fileSizeBytes: fileSizeBytes)
    }

    /// One card as the `checkMedia` detector's run. `fileSizeBytes` is the
    /// file's size now, when the caller knows it: a card taken at another
    /// size describes other bytes (nil: the caller vouches for the card).
    public static func run(_ card: MediaReportCard, fileSizeBytes: Int64? = nil) -> DetectorRun {
        var run = DetectorRun(detector: name, version: version, policy: card.tier.rawValue, outcome: .looked,
                              analyzedAt: card.checkedAt)
        if let fileSizeBytes, !card.isCurrent(forSizeBytes: fileSizeBytes) {
            run.outcome = .notApplicable(reason: otherSizeReason)
            return run
        }
        let ran = card.checks.contains { check in
            if case .notRun = check.verdict { return false }
            return true
        }
        guard ran else {
            run.outcome = .failed(reason: nothingRanReason)
            return run
        }
        run.summary = card.verdict.word
        run.issues = MediaIssue.worstFirst(card.checks.compactMap(issue))
        return run
    }

    static func saysCannotBeUsed(_ sentence: String) -> Bool {
        let plain = sentence.lowercased().replacingOccurrences(of: "\u{2019}", with: "'")
        return cannotBeUsedPhrases.contains { plain.contains($0) }
    }

    static func issue(_ check: MediaCheck) -> MediaIssue? {
        let severity: IssueSeverity
        switch check.verdict {
        case .problem: severity = saysCannotBeUsed(check.sentence) ? .broken : .significant
        case .warning: severity = .minor
        case .ok, .notRun: return nil
        }
        // The card's own words — minus a path. A card can quote ffprobe's raw line ("/Volumes/…/clip.mkv: End
        // of file"); an issue's words are stored and may be shared, so they never hold one (hard rule 13).
        let fix = StructureWords.withoutAbsolutePath(check.fix)
        return MediaIssue(kind: "checkMedia." + check.kind.rawValue, severity: severity,
                          sentence: StructureWords.withoutAbsolutePath(check.sentence),
                          evidence: check.evidence.map {
                              IssueEvidence(label: $0.label, value: StructureWords.withoutAbsolutePath($0.value))
                          },
                          fix: fix.isEmpty ? nil : fix)
    }
}
