// SoundGradeLine.swift
// "Sound quality: B — machine estimate · …" — the one line Media Info (Get
// Info) and the Inspector show, under the A/V timing line, for a file Check
// for Issues graded this session (design docs/design/sound_grade.md §8;
// docs/design/issues.md §2: the letter stays shown beside the Issues list).
// It observes the store itself, so a grade that lands while the sheet or the
// Inspector is open appears without a re-select.
//
// TRUTH (rule 1): the lookup is by the file's CURRENT whole-file digest, the
// current analyzer and the current policy (SoundGradeResultStore.entry) — no
// digest, changed bytes or an older rule show nothing, never a stale letter.
// O(1) per render. The words are SoundGradeResultStore.line / .help (pure,
// tested); this view only lays them out.
//
// Only the quality letter is shown: the report's second half is nil until a
// later stage builds its judge, and no state is invented for it here.

import SwiftUI
import VideoScanCore

struct SoundGradeLine: View {
    @ObservedObject var store: SoundGradeResultStore
    /// The selected file's whole-file digest (CatalogCommit.digest), nil = none.
    let digest: String?
    var font: Font = .callout

    var body: some View {
        if let entry = store.entry(forDigest: digest) {
            Label {
                Text("**Sound quality:** \(SoundGradeResultStore.line(for: entry.report))")
            } icon: {
                Image(systemName: Self.symbol(entry.report.quality.grade))
            }
            .font(font)
            .foregroundStyle(Self.tint(entry.report.quality.grade))
            .textSelection(.enabled)
            .help(SoundGradeResultStore.help(for: entry))
            .accessibilityIdentifier("soundGrade.line")
        }
    }

    /// nil = not graded.
    static func symbol(_ grade: SoundGrade?) -> String {
        switch grade {
        case .a: return "checkmark.circle"
        case .b: return "exclamationmark.triangle"
        case .c: return "xmark.octagon"
        case nil: return "questionmark.circle"
        }
    }

    /// A green, B yellow, C orange; not graded secondary. Red is kept for
    /// sound that is damaged or could not be read (Rick 2026-11-29).
    static func tint(_ grade: SoundGrade?) -> Color {
        switch grade {
        case .a: return .green
        case .b: return .yellow
        case .c: return .orange
        case nil: return .secondary
        }
    }
}
