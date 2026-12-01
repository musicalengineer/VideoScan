// StructureDetector.swift (VideoScanCore/Issues)
// ONE SENTENCE: the `structure` detector — a pure function from one header
// probe (plus the file's size and its resource fork's size) to a
// `DetectorRun`: what is wrong with the way the file is put together.
//
// Design: docs/design/issues.md §4 (the structure row) and §5 (the rules
// table: this file is that table, one small function per row, in its
// order). The rules are what survived a hand check of the 6,029-file header
// survey; "not issues, learned the hard way" (§5) are the guards: no rule
// reads the stated frame-rate text alone (raw DV and MPEG-TS report junk
// there), a low frame rate is not an unfinished header, and a clock
// difference of a tenth of a second is not "ending apart".
//
// PURE: no ffprobe, no file, no clock (the caller passes `now`). The
// measuring stays where it is: the caller runs the probe and the stat.
// Unknowns stay unknown: a number ffprobe did not state (or stated as nan,
// zero or negative) is never judged.
//
// Every threshold is a `StructurePolicy` field; every number in a sentence
// is also in its evidence (IssuesStructureSensorTests holds both).
//
// v2 (2026-11-30, after the first run on all 6,029 files): a file with no
// picture and no sound stream is not applicable; a bit rate needs a stated
// length of a second; the variable-frame-rate note is gone (1,401 of 5,050
// files: noise); `.unreadable` carries ffprobe's exit status and is refused
// (outcome `failed`) when that is zero or ffprobe said nothing.
//
// NOT HERE: "Protected (DRM)" — ffprobe's header facts as MediaFacts
// reads them carry no codec tag (`drms`), so it cannot be known; and
// "trimmed by an edit list" — the probe does not ask for the edit list.
//
// (For Rick: `enum StructureDetector` with only statics ≈ a C++ namespace
// of free functions; `Context` ≈ a const struct passed by reference to each
// rule; a rule returns std::optional<MediaIssue>.)

import Foundation

/// What the detector is given: one file's header probe and two stat sizes.
public struct StructureInput: Sendable, Equatable {
    public enum Probe: Sendable, Equatable {
        /// ffprobe read the header.
        case facts(MediaFacts)
        /// ffprobe RAN, exited with a non-zero status and said why. Only that:
        /// a probe that could not be started, timed out or was killed is a
        /// failure of the tool and says nothing about the file (hard rule
        /// 1) — its caller reports the outcome `failed` and builds no input.
        /// The status is asked for so that this cannot be built by accident,
        /// and the detector refuses a zero status or an answer with no words.
        /// Both callers build it only from `IssuesHeaderReading`'s `refused`
        /// (words that blame the file's contents) — one rule, 2026-11-30.
        case unreadable(exitStatus: Int32, stderr: String)
    }

    public var probe: Probe
    public var fileSizeBytes: Int64
    /// Size of the file's Mac resource fork; nil or 0 when it has none.
    public var resourceForkBytes: Int64?
    /// An Avid OP-Atom MXF half: the app reads these with its own reader,
    /// so one ffprobe cannot read is not this detector's business.
    public var isAvidMediaHalf: Bool
    /// How much sound a full decode produced, when one has run (not used by
    /// v1's rules: the sound detector's adapter fills it in a later stage).
    public var soundDecodedSeconds: Double?

    public init(probe: Probe, fileSizeBytes: Int64, resourceForkBytes: Int64? = nil,
                isAvidMediaHalf: Bool = false, soundDecodedSeconds: Double? = nil) {
        self.probe = probe
        self.fileSizeBytes = fileSizeBytes
        self.resourceForkBytes = resourceForkBytes
        self.isAvidMediaHalf = isAvidMediaHalf
        self.soundDecodedSeconds = soundDecodedSeconds
    }
}

public enum StructureDetector {
    public static let name = "structure"
    /// Bump on any change to what is measured or how it is judged (design §7).
    /// v3 (2026-11-30, Codex #417-5): "end apart" compares END times on one
    /// timeline, not lengths. Every stored v2 row is due again: one header
    /// probe per content (~0.1 s) on the next background pass.
    public static let version = 3

    static let avidReason = "an Avid media half: read by the app's own reader"
    static let noMediaReason = "no picture or sound"

    public static func run(_ input: StructureInput, policy: StructurePolicy = .default, now: Date) -> DetectorRun {
        var run = DetectorRun(detector: name, version: version, policy: policy.identity, outcome: .looked,
                              analyzedAt: now)
        switch input.probe {
        case .unreadable where input.isAvidMediaHalf:
            run.outcome = .notApplicable(reason: avidReason)
        case .unreadable(let status, let stderr):
            if let refusal = notARefusal(exitStatus: status, stderr: stderr) {
                run.outcome = .failed(reason: refusal)
            } else {
                run.issues = [unreadable(stderr: stderr, input: input)]
            }
        case .facts(let facts) where !holdsPictureOrSound(facts):
            // A project file, a sidecar, cover art alone: not a recording.
            run.outcome = .notApplicable(reason: noMediaReason)
        case .facts(let facts):
            run.issues = worstFirst(found(Context(facts: facts, input: input, p: policy)))
        }
        return run
    }

    /// A picture stream (not cover art) or a sound stream whose codec ffprobe
    /// can name. A stream it calls "unknown" is ffprobe guessing at a file
    /// that is not media (a project file taken for MPEG: one such stream,
    /// 11 µs long).
    static func holdsPictureOrSound(_ facts: MediaFacts) -> Bool {
        let unnamed: Set<String> = ["", "unknown", "none"]
        return facts.streams.contains { stream in
            let isMedia = stream.kind == .audio || (stream.kind == .video && !stream.isAttachedPicture)
            return isMedia && !unnamed.contains(stream.codec)
        }
    }

    /// ffprobe's stderr as a classifier may read it: every line, its log
    /// prefix and any path removed. The caller decides what the words mean;
    /// a path never takes part (a folder may be named like a complaint).
    public static func wordsWithoutPaths(_ stderr: String) -> String {
        StructureWords.withoutPaths(stderr)
    }

    /// The first thing ffprobe said, without its log prefix or a path —
    /// what a reason may quote. Nil when it said nothing.
    public static func firstWords(_ stderr: String) -> String? {
        let words = StructureWords.ffprobeWords(stderr)
        return words == StructureWords.noReason ? nil : words
    }

    /// Why an "unreadable" probe is not evidence about the file, or nil when
    /// it is: ffprobe must have exited non-zero AND said something. Refuse
    /// rather than guess — "broken" is never built from a silent tool.
    static func notARefusal(exitStatus: Int32, stderr: String) -> String? {
        if exitStatus == 0 { return "the probe did not refuse the file: nothing to judge" }
        if StructureWords.ffprobeWords(stderr) == StructureWords.noReason {
            return "ffprobe exited \(exitStatus) and gave no reason"
        }
        return nil
    }

    /// One file's facts as every rule sees them.
    struct Context {
        let facts: MediaFacts
        let input: StructureInput
        let p: StructurePolicy

        var containers: Set<Substring> { Set(facts.formatName.split(separator: ",")) }
        /// MPEG-TS (AVCHD's .MTS included): fixed start offsets, field rates.
        var isTransportStream: Bool { containers.contains("mpegts") }
    }

    /// The rules in the design's table order (§5); the notes after them.
    static func found(_ c: Context) -> [MediaIssue] {
        [cutShort(c), unfinishedHeader(c), endApart(c), impossibleTiming(c), referenceMovie(c),
         soundStartsLate(c), soundTracks(c), slideshow(c)].compactMap { $0 }
    }

    /// Worst first; equals keep the table order (an explicit tie-break: the
    /// standard sort does not promise to be stable).
    static func worstFirst(_ issues: [MediaIssue]) -> [MediaIssue] {
        MediaIssue.worstFirst(issues)   // the one sort, shared with the adapters (IssueList.swift)
    }

    /// A stated number worth judging: finite and over zero.
    static func stated(_ value: Double?) -> Double? {
        guard let value, value.isFinite, value > 0 else { return nil }
        return value
    }

    /// A frame rate that can be one: over zero, not over the "impossible" bar.
    static func saneRate(_ value: Double, _ p: StructurePolicy) -> Double? {
        guard let rate = stated(value), rate <= p.impossibleFramesPerSecond else { return nil }
        return rate
    }

    // MARK: Header failures (§5 rows 1–2)

    static func unreadable(stderr: String, input: StructureInput) -> MediaIssue {
        guard stderr.localizedCaseInsensitiveContains("moov atom not found") else {
            let words = StructureWords.ffprobeWords(stderr)
            return MediaIssue(kind: "structure.unreadable", severity: .broken, sentence: "Could not be read: \(words)",
                              evidence: [IssueEvidence(label: "ffprobe said", value: words)])
        }
        return noMovieHeader(input)
    }

    static func noMovieHeader(_ input: StructureInput) -> MediaIssue {
        var sentence = "No movie header: the file holds media but nothing that describes it"
        var evidence = [IssueEvidence(label: "File size", value: StructureWords.bytes(input.fileSizeBytes))]
        if let fork = input.resourceForkBytes, fork > 0 {
            let size = StructureWords.bytes(fork)
            sentence += "; its Mac resource fork is still present (\(size)): the header may be recoverable"
            evidence.append(IssueEvidence(label: "Resource fork", value: size))
        }
        return MediaIssue(kind: "structure.noMovieHeader", severity: .broken, sentence: sentence, evidence: evidence)
    }

    // MARK: Recording cut short (§5 row 3)

    /// The timecode track (a data stream carrying a timecode tag) is written
    /// when recording STARTS, for the planned length; media that stops well
    /// short of it was interrupted.
    static func cutShort(_ c: Context) -> MediaIssue? {
        let track = c.facts.streams.first { $0.kind == .data && !$0.timecode.isEmpty }
        guard let media = stated(c.facts.durationSeconds), let described = stated(track?.durationSeconds),
              described - media > max(c.p.cutShortMinSeconds, c.p.cutShortMinFraction * media) else { return nil }
        let ends = StructureWords.clock(media), planned = StructureWords.clock(described)
        return MediaIssue(
            kind: "structure.cutShort", severity: .broken,
            sentence: "Recording cut short: ends at \(ends); its timecode track describes \(planned)",
            evidence: [IssueEvidence(label: "Media length", value: StructureWords.length(media)),
                       IssueEvidence(label: "Timecode track length", value: StructureWords.length(described))],
            whereSeconds: [media])
    }

    // MARK: Unfinished header (§5 row 4)

    /// How long the described frames can run at most: the count over the
    /// SLOWEST usable rate the header gives (stated or average). The slowest,
    /// because a clip of mixed rates (a Live Photo: stated 59.94, average
    /// 29.03) and a slideshow (average 0.25) both cover their whole length
    /// by the average while the stated rate alone says "under half".
    static func describedSeconds(_ video: MediaStreamFacts, _ p: StructurePolicy) -> (seconds: Double, rate: Double)? {
        let rates = [saneRate(video.rFrameRate, p), saneRate(video.avgFrameRate, p)].compactMap { $0 }
        guard let frames = video.frameCount, let rate = rates.min() else { return nil }
        return (Double(frames) / rate, rate)
    }

    static func unfinishedHeader(_ c: Context) -> MediaIssue? {
        guard let video = c.facts.video, let frames = video.frameCount,
              let runs = stated(video.durationSeconds), runs >= c.p.unfinishedMinStatedSeconds,
              let described = describedSeconds(video, c.p),
              described.seconds < c.p.unfinishedMaxFraction * runs else { return nil }
        let count = StructureWords.count(Int64(frames)), length = StructureWords.clock(runs)
        return MediaIssue(
            kind: "structure.unfinishedHeader", severity: .significant,
            sentence: "The header was never finished (it describes \(count) frames; the file runs \(length)): "
                + "the recording was interrupted",
            evidence: [IssueEvidence(label: "Frames described", value: count),
                       IssueEvidence(label: "Frame rate", value: StructureWords.rate(described.rate)),
                       IssueEvidence(label: "Picture described", value: StructureWords.length(described.seconds)),
                       IssueEvidence(label: "Stated length", value: StructureWords.length(runs))],
            whereSeconds: [described.seconds])
    }

    // MARK: Picture and sound end apart (§5 row 5)

    /// Where a stream starts and ENDS on the file's one timeline (ffprobe
    /// states every stream's start_time on the container's clock), or nil
    /// when the end cannot be known. A LENGTH is not an end: sound that
    /// starts 10 s late and runs 50 s ends with a 60 s picture (Codex #417-5).
    ///  - a stated duration (or AVI's PCM count) runs from the stream's start;
    ///  - Matroska's DURATION tag is ambiguous — ffmpeg writes the stream's
    ///    END there (a sound from 5 s: DURATION 20.021, measured 2026-11-30),
    ///    other writers its length — so it is used only when the stream
    ///    starts at 0, where the two readings agree;
    ///  - no stated start: unknown. Unknowns stay unknown.
    static func startAndEnd(_ stream: MediaStreamFacts?) -> (start: Double, end: Double)? {
        guard let stream, let start = stream.startTimeSeconds, start.isFinite, abs(start) < 1e7 else { return nil }
        if let length = stated(stream.durationSeconds ?? stream.countedSeconds) { return (start, start + length) }
        if let tag = stated(stream.tagDurationSeconds), abs(start) < tagStartTolerance { return (start, tag) }
        return nil
    }

    /// "Starts at 0" for the Matroska tag: a millisecond (one tick of its
    /// default 1 ms timestamp scale).
    static let tagStartTolerance = 0.001

    /// Compares where the first picture and first sound stream END, as the
    /// header states them — so an unfinished header whose two stated lengths
    /// agree is not also reported here. "Where" in the sentence's evidence is
    /// measured from the container's own start (an MPEG-TS clock starts at
    /// ~1.4 s), as a player shows it.
    static func endApart(_ c: Context) -> MediaIssue? {
        guard let picture = startAndEnd(c.facts.video), let sound = startAndEnd(c.facts.audio) else { return nil }
        let gap = abs(picture.end - sound.end)
        let origin = c.facts.startTimeSeconds.flatMap { $0.isFinite ? $0 : nil } ?? min(picture.start, sound.start)
        let covered = max(picture.end, sound.end) - min(picture.start, sound.start)
        guard gap.isFinite, gap > max(c.p.endApartMinSeconds, c.p.endApartMinFraction * covered) else { return nil }
        let by = StructureWords.span(gap)
        let sentence = picture.end < sound.end ? "The picture ends \(by) before the sound"
                                               : "The sound ends \(by) before the picture"
        return MediaIssue(
            kind: "structure.endApart", severity: gap > c.p.endApartSignificantSeconds ? .significant : .minor,
            sentence: sentence,
            evidence: [IssueEvidence(label: "Picture ends at", value: StructureWords.length(picture.end - origin)),
                       IssueEvidence(label: "Sound ends at", value: StructureWords.length(sound.end - origin)),
                       IssueEvidence(label: "Difference", value: by)],
            whereSeconds: [max(0, min(picture.end, sound.end) - origin)])
    }

    // MARK: Impossible timing (§5 row 6)

    /// Frames a second from count ÷ length — never from the stated rate
    /// text, which is junk for raw DV and MPEG-TS.
    static func countedRate(_ c: Context) -> Double? {
        guard let video = c.facts.video, let frames = video.frameCount, let length = stated(video.durationSeconds)
        else { return nil }
        return Double(frames) / length
    }

    /// The highest bit rate stated for the container, the first picture
    /// stream or the first sound stream — the streams every other rule
    /// reads — each only when ITS OWN stated length is long enough to carry
    /// a rate. Not every stream: a stray thumbnail stream (3 JPEG frames in
    /// 33 µs, not flagged as attached) states 60 Gb/s; and not over a
    /// near-zero length: 2.7 MB "lasting" 11 µs is 1,948.8 Gb/s of nothing
    /// (surveys of 2026-11-30).
    static func worstBitRate(_ c: Context) -> Double? {
        let candidates: [(rate: Int64?, length: Double?)] = [
            (c.facts.bitRate, c.facts.durationSeconds),
            (c.facts.video?.bitRate, c.facts.video?.statedSeconds),
            (c.facts.audio?.bitRate, c.facts.audio?.statedSeconds),
        ]
        return candidates
            .filter { (stated($0.length) ?? 0) >= c.p.bitRateMinStatedSeconds }
            .compactMap(\.rate).max().map(Double.init)
    }

    static func impossibleTiming(_ c: Context) -> MediaIssue? {
        let rate = countedRate(c).flatMap { $0 > c.p.impossibleFramesPerSecond ? $0 : nil }
        let bits = worstBitRate(c).flatMap { $0 > c.p.impossibleBitsPerSecond ? $0 : nil }
        var evidence: [IssueEvidence] = []
        if let rate { evidence.append(IssueEvidence(label: "Frames ÷ length", value: StructureWords.wholeRate(rate))) }
        if let bits { evidence.append(IssueEvidence(label: "Bit rate", value: StructureWords.gigabits(bits))) }
        guard let first = evidence.first else { return nil }
        let what = rate == nil ? "a bit rate of \(first.value)" : first.value
        return MediaIssue(kind: "structure.impossibleTiming", severity: .broken, sentence: "Broken timing: \(what)",
                          evidence: evidence)
    }

    // MARK: Notes (§5 rows 7–9): facts, not faults

    /// Size against what the header describes cannot refine this: a
    /// reference movie's header holds the whole sample table, so its streams
    /// state megabits the file does not hold (all 49 in the corpus describe
    /// more than 10× their size). Telling "elsewhere" from "missing" needs
    /// the data reference itself, which the header probe does not report.
    static func referenceMovie(_ c: Context) -> MediaIssue? {
        guard c.containers.contains("mov"), Double(c.input.fileSizeBytes) < c.p.referenceMaxBytes,
              let length = stated(c.facts.durationSeconds), length >= c.p.referenceMinSeconds else { return nil }
        return MediaIssue(kind: "structure.referenceMovie", severity: .note,
                          sentence: "A reference movie: its media is in another file",
                          evidence: [IssueEvidence(label: "File size", value: StructureWords.bytes(c.input.fileSizeBytes)),
                                     IssueEvidence(label: "Stated length", value: StructureWords.length(length))])
    }

    static func soundStartsLate(_ c: Context) -> MediaIssue? {
        guard !c.isTransportStream, let picture = c.facts.video?.startTimeSeconds,
              let sound = c.facts.audio?.startTimeSeconds else { return nil }
        let late = sound - picture
        guard late.isFinite, late > c.p.soundLateMinSeconds else { return nil }
        let by = late < 10 ? String(format: "%.2f s", late) : StructureWords.span(late)
        return MediaIssue(kind: "structure.soundStartsLate", severity: .note,
                          sentence: "Sound starts \(by) after the picture",
                          evidence: [IssueEvidence(label: "Sound starts after the picture by", value: by)],
                          whereSeconds: [0])
    }

    static func soundTracks(_ c: Context) -> MediaIssue? {
        let count = c.facts.audioStreams.count
        guard count > 1 else { return nil }
        return MediaIssue(kind: "structure.soundTracks", severity: .note,
                          sentence: "\(count) sound tracks: only the first is checked",
                          evidence: [IssueEvidence(label: "Sound tracks", value: String(count))])
    }

    static func slideshow(_ c: Context) -> MediaIssue? {
        guard let video = c.facts.video, let average = stated(video.avgFrameRate),
              average < c.p.slideshowMaxFramesPerSecond else { return nil }
        let every = StructureWords.span(1 / average)
        return MediaIssue(kind: "structure.slideshow", severity: .note, sentence: "Slideshow: a still every \(every)",
                          evidence: [IssueEvidence(label: "A still every", value: every),
                                     IssueEvidence(label: "Average rate", value: String(format: "%.3f frames a second", average))])
    }
}
