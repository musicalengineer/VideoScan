// SoundIssueAdapter.swift (VideoScanCore/Issues)
// ONE SENTENCE: the `sound` detector of Issues — Sound Grade's report for
// one file (`SoundGradeReport`) read as a `DetectorRun`: its findings as
// issues, its facts as notes, its letter as the summary.
//
// Design: docs/design/issues.md §4 (the sound row), §10 (rulings of
// 2026-11-30); docs/design/sound_grade.md §4 (what a finding is).
//
// AN ADAPTER, NOT A JUDGE (hard rule 4): it repeats what Sound Grade said.
// No threshold is read here and no measurement is weighed; a sentence, its
// evidence rows and its times are carried over unchanged
// (IssuesAdapterSensorTests holds this). The run is stamped with the
// REPORT's analyzer version and policy, so a stored run can be told from a
// current one exactly as the report can.
//
// The mapping:
//   finding minor            → issue .minor (yellow)
//   finding major            → issue .significant (orange); sound is never
//                              .broken — red is for a file that cannot be used
//   a severity a newer build wrote → .minor (Sound Grade ranks it with minor)
//   fact                     → .note
//   silent throughout        → ONE issue "sound.noSound", "No sound…", .minor —
//                              the Archive tab's words and colour (Rick 2026-11-30)
//   no sound track           → not applicable ("video only"), not an issue
//   too little sound         → not applicable, with the reason
//   decode stopped / not measured / an unknown reason → FAILED, no issue: a
//                              tool failure is never a verdict (hard rule 1)
//   audio-only file          → not applicable in the background ("structure
//                              check only"); asked by hand it is graded
//
// PURE: values in, a value out.
//
// (For Rick: a caseless `enum` of statics ≈ a C++ namespace of free
// functions; `Asked` ≈ an enum class parameter that picks the policy.)

import Foundation

public enum SoundIssueAdapter {
    public static let name = "sound"

    /// Who asked for the check. The background cycler leaves audio-only
    /// files to the structure detector; the verb, run by hand, still grades
    /// them (Rick 2026-11-30).
    public enum Asked: Sendable, Equatable {
        case byHand
        case inBackground
    }

    public static let audioOnlyReason = "audio-only: structure check only"
    public static let videoOnlyReason = "video only: no sound track"
    /// The one issue of a sound track that is silent from end to end.
    public static let noSoundKind = "sound.noSound"
    public static let noSoundSentence = "No sound: the sound track is silent throughout"
    static let unreadableReason = "the stored sound report could not be read"

    /// The verbs a finding's sentence can name as its repair. A finding
    /// "names" a verb when its sentence holds the verb's words.
    public static let fixVerbs = ["Balance Audio"]

    /// False when the sound need not be decoded at all: an audio-only file
    /// met by the background path.
    public static func decodes(isAudioOnly: Bool, asked: Asked) -> Bool {
        !(isAudioOnly && asked == .inBackground)
    }

    /// The run for an audio-only file the background path did not decode.
    public static func audioOnly(policy: String, now: Date) -> DetectorRun {
        notApplicable(audioOnlyReason, policy: policy, now: now)
    }

    /// The decode did not finish (ffmpeg's or the probe's reason, in words).
    public static func failed(_ reason: String, policy: String, now: Date) -> DetectorRun {
        DetectorRun(detector: name, version: SoundGradeReport.currentAnalyzerVersion, policy: policy,
                    outcome: .failed(reason: reason), analyzedAt: now)
    }

    /// There was nothing for this detector to listen to.
    public static func notApplicable(_ reason: String, policy: String, now: Date) -> DetectorRun {
        DetectorRun(detector: name, version: SoundGradeReport.currentAnalyzerVersion, policy: policy,
                    outcome: .notApplicable(reason: reason), analyzedAt: now)
    }

    /// A stored report's JSON. JSON that cannot be read is FAILED (this
    /// build looks again), never a crash and never "no issues".
    public static func run(reportJSON: Data, isAudioOnly: Bool = false, asked: Asked = .byHand, now: Date) -> DetectorRun {
        guard let report = try? JSONDecoder().decode(SoundGradeReport.self, from: reportJSON) else {
            return DetectorRun(detector: name, version: SoundGradeReport.currentAnalyzerVersion, policy: "",
                               outcome: .failed(reason: unreadableReason), analyzedAt: now)
        }
        return run(report, isAudioOnly: isAudioOnly, asked: asked)
    }

    /// One file's report as the `sound` detector's run.
    public static func run(_ report: SoundGradeReport, isAudioOnly: Bool = false, asked: Asked = .byHand) -> DetectorRun {
        var run = DetectorRun(detector: name, version: report.analyzerVersion, policy: report.policyIdentity,
                              outcome: .looked, analyzedAt: report.analyzedAt)
        guard decodes(isAudioOnly: isAudioOnly, asked: asked) else {
            run.outcome = .notApplicable(reason: audioOnlyReason)
            return run
        }
        let quality = report.quality
        if let grade = quality.grade {
            run.summary = grade.rawValue
            run.issues = quality.findings.map(issue) + quality.facts.map(note)
            return run
        }
        if let letter = quality.unreadGrade {
            // A letter a newer build wrote: never shown as A, B or C. Its findings carry their own words.
            let unread = MediaIssue(kind: "sound.unreadGrade", severity: .note,
                                    sentence: "Not graded here: a newer VideoScan graded this \(letter)")
            run.issues = quality.findings.map(issue) + quality.facts.map(note) + [unread]
            return run
        }
        switch quality.notGraded {
        case .silent:
            run.issues = [noSound(report)] + quality.facts.map(note)
        case .noSound:
            run.outcome = .notApplicable(reason: videoOnlyReason)
        case .tooShort:
            run.outcome = .notApplicable(reason: SoundNotGraded.tooShort.words)
        case .decodeStoppedEarly, .notMeasured, .unknown:
            run.outcome = .failed(reason: quality.notGraded?.words ?? "not analyzed")
        case nil:
            run.outcome = .failed(reason: "not analyzed")
        }
        return run
    }

    // MARK: One finding, one fact

    static func severity(_ severity: SoundFinding.Severity) -> IssueSeverity {
        if case .major = severity { return .significant }
        return .minor
    }

    static func issue(_ finding: SoundFinding) -> MediaIssue {
        MediaIssue(kind: "sound." + finding.kind.rawValue, severity: severity(finding.severity),
                   sentence: finding.sentence,
                   evidence: finding.evidence.map { IssueEvidence(label: $0.label, value: $0.value) },
                   whereSeconds: finding.whereSeconds,
                   fix: fixVerbs.first { finding.sentence.contains($0) })
    }

    static func note(_ fact: SoundFact) -> MediaIssue {
        MediaIssue(kind: "sound." + fact.kind, severity: .note, sentence: fact.sentence,
                   evidence: fact.count.map { [IssueEvidence(label: "Sound tracks", value: String($0))] } ?? [])
    }

    /// "No sound": the track is there and silent throughout. Its length is
    /// the one number shown, when the report kept its measurements.
    static func noSound(_ report: SoundGradeReport) -> MediaIssue {
        var evidence: [IssueEvidence] = []
        if let seconds = report.measurements?.durationSeconds, seconds.isFinite, seconds > 0 {
            evidence.append(IssueEvidence(label: "Sound track length", value: StructureWords.length(seconds)))
        }
        return MediaIssue(kind: noSoundKind, severity: .minor, sentence: noSoundSentence, evidence: evidence)
    }
}
