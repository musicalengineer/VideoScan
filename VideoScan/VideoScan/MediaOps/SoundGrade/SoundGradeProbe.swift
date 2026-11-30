// SoundGradeProbe.swift
// ONE SENTENCE: grades one file's sound — the ONE sound decode Check Media
// already runs (CheckMediaProbe.soundContinuity, now carrying the spectrum
// trackers), mapped to Core's SoundMeasurements and judged by
// SoundQualityGrader.
//
// Design: docs/design/sound_grade.md §2–§4. Hard rule 4: no second decode
// path — what Check Media's Full tier measures and what Sound Grade grades
// are the same samples through the same trackers.
//
// Read-only on the media. Nothing is stored here.

import Foundation
import VideoScanCore

enum SoundGradeProbe {

    /// The continuity pass's report as the grader's input. Pure.
    /// `soundTracks` is how many sound tracks the file holds: the pass reads
    /// only the first, and the grader says so when there are more.
    /// `timingJudged` false (see `timingIsJudged`): the timing jumps are
    /// carried as counted, and the grader says they were not judged.
    static func measurements(from report: SoundContinuityReport, sampleRate: Int,
                             soundTracks: Int = 1, timingJudged: Bool = true) -> SoundMeasurements {
        let rate = max(sampleRate, 1)
        var m = SoundMeasurements(
            hasSound: true,
            decodeStoppedEarly: report.graphReconfigured,
            durationSeconds: report.seconds,
            channelCount: report.levels.channelCount,
            sampleRate: rate,
            integratedLUFS: report.levels.loudness.integratedLUFS,
            truePeakDBTP: report.levels.loudness.truePeakDBFS,
            clippedSeconds: Double(report.levels.clippedFrames) / Double(rate),
            clipping: events(report.levels.clipRuns),
            relation: relation(report.levels.channels),
            correlation: report.levels.correlation,
            dropouts: events(report.dropouts, longest: report.longestDropoutSeconds),
            repeatedBlocks: events(report.repeatedBlocks),
            timingJumps: events(report.timingJumps, longest: report.largestTimingJumpSeconds),
            clicks: events(report.clicks),
            // Sound that stops (every channel, or one side while the other carries on): the
            // continuity pass's own stretches, the ones Check Media's row warns on.
            quietStretches: quiet(report.allQuiet),
            oneSidedQuiet: report.oneSidedQuiet.map(quiet),
            silentPassages: report.silentPassages,
            soundTrackCount: soundTracks,
            timingJudged: timingJudged,
            timingJumpTotalSeconds: report.totalTimingJumpSeconds)
        if let spectrum = report.spectrum { m.adopt(spectrum) }
        // The per-channel DC offset is the continuity pass's own (exact sums).
        for (i, offset) in report.levels.dcOffsets.enumerated() where i < m.channels.count {
            m.channels[i].dcOffset = offset
        }
        return m
    }

    /// Containers whose packet timestamps are inexact by design: ASF (.wmv,
    /// .wma, .asf) and RealMedia (.rm, .rmvb) stamp packets coarsely, and
    /// the decoded frames' timestamps jitter by more than the continuity
    /// pass's 2 ms slack — a sound file reads as full of "timing jumps"
    /// that are the format's, not the file's (one real .wmv: 2,934).
    static let inexactTimestampFormats: Set<Substring> = ["asf", "rm"]

    /// False when the container's timestamps are inexact by design: timing
    /// jumps are then not judged. `formatName` is ffprobe's `format_name`, a
    /// comma-separated list ("mov,mp4,m4a,3gp,3g2,mj2"); a whole name must
    /// match, never a part of one. Pure.
    static func timingIsJudged(formatName: String) -> Bool {
        !formatName.split(separator: ",").contains { inexactTimestampFormats.contains($0) }
    }

    private static func events(_ log: MediaEventLog, longest: Double = 0) -> SoundEvents {
        SoundEvents(count: log.occurrences, longestSeconds: longest, firstSeconds: log.firstSeconds)
    }

    private static func quiet(_ log: QuietLog) -> SoundQuietStretches {
        SoundQuietStretches(count: log.stretches, totalSeconds: log.totalSeconds, longestSeconds: log.longestSeconds,
                            longestStartSeconds: log.longestStartSeconds, firstStartSeconds: log.firstStartSeconds)
    }

    private static func relation(_ kind: ChannelRelation.Kind) -> SoundChannelRelation {
        switch kind {
        case .identical: return .identical
        case .inverted: return .inverted
        case .independent: return .independent
        case .notEnough: return .notEnough
        }
    }

    /// Grade one file. A file with no sound track is a report whose quality
    /// is "not graded: no sound"; a sound that could not be decoded to its
    /// end is a failure with the reason in words. Only cancellation throws.
    ///
    /// ONLY THE FIRST SOUND TRACK is decoded (`-map 0:a:0`, the continuity
    /// pass's one decode). A file with more carries the fact "Sound track 1
    /// of N graded; the others were not listened to" (design §1).
    #if compiler(>=6.2)
    @concurrent
    #endif
    static func grade(path: String, policy: SoundGradePolicy = .default, control: ProcessControl? = nil,
                      progress: (@Sendable (Double?) -> Void)? = nil,
                      now: Date = Date()) async throws -> Result<SoundGradeReport, CheckMediaSkip> {
        let facts: MediaFacts
        switch await CheckMediaProbe.facts(path: path) {
        case .success(let ok): facts = ok
        case .failure(let skip): return .failure(skip)
        }
        try Task.checkCancellation()
        return try await grade(path: path, facts: facts, policy: policy, control: control, progress: progress, now: now)
    }

    /// The same, for a caller that has already read the header (Check for
    /// Issues probes once and hands the facts to its structure detector and
    /// to this): no second ffprobe.
    #if compiler(>=6.2)
    @concurrent
    #endif
    static func grade(path: String, facts: MediaFacts, policy: SoundGradePolicy = .default,
                      control: ProcessControl? = nil, progress: (@Sendable (Double?) -> Void)? = nil,
                      now: Date = Date()) async throws -> Result<SoundGradeReport, CheckMediaSkip> {
        guard let audio = facts.audio else {
            return .success(report(SoundMeasurements(hasSound: false), policy: policy, now: now))
        }
        // A fraction when the decode has one; nil ("alive") when the file states no length or the
        // decode is past it — the job's stall watchdog needs both.
        let fraction: (@Sendable (Double) -> Void)?
        let alive: (@Sendable () -> Void)?
        if let progress {
            fraction = { f in progress(f) }
            alive = { progress(nil) }
        } else {
            fraction = nil
            alive = nil
        }
        switch try await CheckMediaProbe.soundContinuity(path: path, facts: facts, control: control,
                                                         progress: fraction, alive: alive) {
        case .failure(let skip):
            return .failure(skip)
        case .success(let continuity):
            let m = measurements(from: continuity, sampleRate: audio.sampleRate ?? 0,
                                 soundTracks: facts.audioStreams.count,
                                 timingJudged: timingIsJudged(formatName: facts.formatName))
            return .success(report(m, policy: policy, now: now))
        }
    }

    private static func report(_ m: SoundMeasurements, policy: SoundGradePolicy, now: Date) -> SoundGradeReport {
        SoundGradeReport(policyIdentity: policy.identity, quality: SoundQualityGrader.grade(m, policy: policy),
                         sync: nil, analyzedAt: now, measurements: m)
    }
}
