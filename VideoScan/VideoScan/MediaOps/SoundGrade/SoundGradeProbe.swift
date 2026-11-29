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
// Read-only on the media. Nothing is stored here (stage 3).

import Foundation
import VideoScanCore

enum SoundGradeProbe {

    /// The continuity pass's report as the grader's input. Pure.
    /// `soundTracks` is how many sound tracks the file holds: the pass reads
    /// only the first, and the grader says so when there are more.
    static func measurements(from report: SoundContinuityReport, sampleRate: Int,
                             soundTracks: Int = 1) -> SoundMeasurements {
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
            soundTrackCount: soundTracks)
        if let spectrum = report.spectrum { m.adopt(spectrum) }
        // The per-channel DC offset is the continuity pass's own (exact sums).
        for (i, offset) in report.levels.dcOffsets.enumerated() where i < m.channels.count {
            m.channels[i].dcOffset = offset
        }
        return m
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
                                 soundTracks: facts.audioStreams.count)
            return .success(report(m, policy: policy, now: now))
        }
    }

    private static func report(_ m: SoundMeasurements, policy: SoundGradePolicy, now: Date) -> SoundGradeReport {
        SoundGradeReport(policyIdentity: policy.identity, quality: SoundQualityGrader.grade(m, policy: policy),
                         sync: nil, analyzedAt: now, measurements: m)
    }
}
