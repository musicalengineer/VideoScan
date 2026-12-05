// RelatedScore.swift
// The ladder of evidence for TWO recordings — "how are these connected?"
// (docs/archive/design/related_score_2026_10_14.md, event_analyzer_compare_media_2026_10_15.md).
//
// Pure: the app projects what it knows about each side into `RelatedEvidence`
// (hashes, the audio match, dates, people, words, folders, archive state,
// stream facts) and `RelatedLadder.judge` answers with ONE rung, ONE band for
// the page (the colour and the word), a headline, and every line that holds,
// contradicts, differs or is a non-clue — never a blended number.
//
//   rung 6  identical copy        same whole-file SHA-256 and size
//   rung 5  same recording /      the audio match: sameRecording, or one
//           clip of               contained in the other; or, for silent
//                                 footage, the video barcode aligned
//   rung 4  recorded at the same  a short audio overlap at one offset (two
//           moment                cameras in one room); blocked by a reliable
//                                 date conflict
//   rung 3  same occasion         same reliable day and (people in common,
//                                 or the same folder label, or names said in
//                                 both); blocked by a reliable date conflict
//   rung 2  related               people in common, or the same folder label,
//                                 not on the same reliable day
//   rung 1  no connection found
//   —       not enough evidence   nothing above could be asked
//
// Bands (Rick 2026-10-15): SAME EVENT (6, 5 whole) · CLIP FROM SAME EVENT (5
// contained) · SAME EVENT, DIFFERENT CAPTURE (4, 3) · DIFFERENT EVENTS (2, 1) ·
// NOT ENOUGH EVIDENCE. Contradictions are shown, never subtracted.
//
// GH #325: DIFFERENT EVENTS is a claim, so rungs 2 and 1 reach it only on a
// RELIABLE contradiction (`reliablyApart`: both days reliable and apart, or
// the sound compared as different with enough audible seconds on both
// sides). Without one, the absence of shared context is not evidence:
//   rung 1  → NO CONNECTION ESTABLISHED
//   rung 2  → OCCASION UNRESOLVED ("Date unknown; …" only when neither
//             side carries any date, not even a year)
//
// (For Rick: everything here is a value type; `judge` is a function of its
// argument and nothing else, so the truth table in RelatedLadderTests is the
// whole specification.)

import Foundation

// MARK: - Input

/// What a recording's codec says about its generation: an original-quality
/// capture (DV, FFV1, ProRes, uncompressed PCM) or a delivery format
/// (H.264, MPEG-2, AAC, AC-3…).
public enum CodecGeneration: String, Sendable, Equatable {
    case original, delivery, unknown
}

/// The video barcode's answer for a pair (Compare Footage), when it ran.
public enum VideoAlignment: Sendable, Equatable {
    /// The shorter file's frames sit inside the other's at `offsetSeconds`.
    case aligned(coverage: Double, offsetSeconds: Double)
    case noRunInCommon
}

public struct RelatedEvidence: Sendable, Equatable {

    /// One side of the pair, as the catalog knows it.
    public struct Side: Sendable, Equatable {
        /// Whole-file SHA-256 (lowercase), only when it covers the whole file.
        /// An empty string is no digest, however it got here (codex 10/15 F3).
        public var digest: String? {
            didSet { if let d = digest, d.isEmpty { digest = nil } }
        }
        public var sizeBytes: Int64
        public var durationSeconds: Double
        /// Seconds the fingerprint heard sound in; nil = no fingerprint yet.
        public var audibleSeconds: Double?
        /// The recording's day, and whether a person or a tape label stands
        /// behind it (a file date from a rip or a copy is not reliable).
        public var day: EventDay?
        public var dayIsReliable: Bool
        /// People a person confirmed in the recording.
        public var people: Set<String>
        /// Names heard in the transcript.
        public var namesSaid: Set<String>
        /// Scene / occasion words (captions, transcript phrases): "cake", "happy birthday".
        public var occasionWords: Set<String>
        /// The folder's event label, lowercased ("timmy 10th bday"), when one exists.
        public var folderLabel: String?
        /// This file IS the archive's (promoted copy, inside the root).
        public var isArchiveFile: Bool
        /// The archive holds this content (this file, or an identical one)
        /// — PROVEN: the promote link or a matching whole-file SHA-256.
        public var isArchived: Bool
        /// Only a sampled `v1:` signature matches an archive copy: worded
        /// "possibly archived (sampled)", never counted as archived (GH #327).
        public var isPossiblyArchivedSampled: Bool = false
        public var codec: CodecGeneration
        public var frameHeight: Int?
        public var bitRate: Int64?
        /// Whether the file is at its path right now (nil = not asked, e.g.
        /// its drive is not connected). The catalog's hashes describe what
        /// WAS there; a gone file gets no verdict (Rick 2026-10-15: the
        /// staging copy had been gone eleven days and the band said "byte
        /// for byte").
        public var isOnDisk: Bool?
        /// The recording's year: the day's year when there is a day, else the
        /// year-only hint (a "1988" tape label, a folder year — codex 10/15
        /// F2). Follows a corrected day (round 2 F4).
        public var year: Int? {
            get { day?.year ?? yearHint }
            set { yearHint = newValue }
        }
        private var yearHint: Int?
        /// A person or a trusted camera stands behind the YEAR even when the
        /// day is not known ("1988" typed by Rick). A reliable day makes its
        /// own year reliable; see `reliableYear`.
        public var yearIsReliable: Bool
        /// The year a reliable source stands behind: a reliable day's year,
        /// else a reliable year-only date; nil when neither.
        public var reliableYear: Int? {
            if let day, dayIsReliable { return day.year }
            return yearIsReliable ? year : nil
        }

        public init(digest: String? = nil, sizeBytes: Int64 = 0, durationSeconds: Double = 0,
                    audibleSeconds: Double? = nil, day: EventDay? = nil, dayIsReliable: Bool = false,
                    people: Set<String> = [], namesSaid: Set<String> = [], occasionWords: Set<String> = [],
                    folderLabel: String? = nil, isArchiveFile: Bool = false, isArchived: Bool = false,
                    codec: CodecGeneration = .unknown, frameHeight: Int? = nil, bitRate: Int64? = nil,
                    isOnDisk: Bool? = nil, year: Int? = nil, yearIsReliable: Bool = false) {
            // An empty digest is no digest (codex 10/15 F3: "" == "" must never be identity).
            self.digest = digest.flatMap { $0.isEmpty ? nil : $0.lowercased() }
            self.sizeBytes = sizeBytes
            self.durationSeconds = durationSeconds
            self.audibleSeconds = audibleSeconds
            self.day = day
            self.dayIsReliable = dayIsReliable
            self.people = people
            self.namesSaid = namesSaid
            self.occasionWords = occasionWords
            self.folderLabel = folderLabel?.lowercased()
            self.isArchiveFile = isArchiveFile
            self.isArchived = isArchived
            self.codec = codec
            self.frameHeight = frameHeight
            self.bitRate = bitRate
            self.isOnDisk = isOnDisk
            self.yearHint = year
            self.yearIsReliable = yearIsReliable
        }

        public var hasFingerprint: Bool { audibleSeconds != nil }
        public var isSilent: Bool { (audibleSeconds ?? 0) <= 0 && hasFingerprint }
    }

    public var a: Side
    public var b: Side
    /// The audio matcher's answer with `a` as the query and `b` as the
    /// master; nil = not compared (a side has no fingerprint).
    public var audio: AudioMatchVerdict?
    /// The matcher's coverage of the query's audible seconds (0…1).
    public var audioCoverage: Double?
    /// The video barcode's answer, when Compare Footage ran.
    public var video: VideoAlignment?

    public init(a: Side, b: Side, audio: AudioMatchVerdict? = nil, audioCoverage: Double? = nil,
                video: VideoAlignment? = nil) {
        self.a = a
        self.b = b
        self.audio = audio
        self.audioCoverage = audioCoverage
        self.video = video
    }
}

// MARK: - Output

public enum RelatedRung: Int, Sendable, Comparable {
    case none = 1, related, sameOccasion, sameMoment, sameRecording, identicalCopy
    public static func < (l: RelatedRung, r: RelatedRung) -> Bool { l.rawValue < r.rawValue }
}

/// Which side a band or a recommendation points at.
public enum PairSide: Sendable, Equatable { case a, b }

/// The page's band: the word and the colour (Rick 2026-10-15).
public enum RelatedBand: Sendable, Equatable {
    /// Medium green: identical copy, or the same recording whole.
    case sameEvent
    /// Light green: `clip` is cut from the other at `offsetSeconds`, `seconds` long.
    case clipFromSameEvent(clip: PairSide, seconds: Double, offsetSeconds: Double)
    /// Yellow: one occasion, different footage; `sharedSeconds` of common sound (0 for rung 3).
    case differentCapture(sharedSeconds: Double)
    /// Red: a reliable contradiction (`RelatedLadder.reliablyApart`).
    case differentEvents
    /// Grey (GH #325): nothing ties the two together and nothing reliable
    /// sets them apart. Not a verdict about the recordings.
    case noConnectionEstablished
    /// Grey (GH #325): people, names or a folder in common, but no reliable
    /// date (and no reliable contradiction) to say whether it is one occasion.
    /// `dateUnknown`: neither side carries any date, not even a year — the
    /// only case worded "Date unknown" (review 12/04: a known year is a date).
    case occasionUnresolved(dateUnknown: Bool)
    /// Grey.
    case notEnoughEvidence

    public var word: String {
        switch self {
        case .sameEvent: return "Same event"
        case .clipFromSameEvent: return "Clip from same event"
        case .differentCapture: return "Same event · different capture"
        case .differentEvents: return "Different events"
        case .noConnectionEstablished: return "No connection established"
        case .occasionUnresolved(let dateUnknown): return dateUnknown ? "Date unknown; occasion unresolved" : "Occasion unresolved"
        case .notEnoughEvidence: return "Not enough evidence"
        }
    }
}

/// One line of evidence, in words, with what it does to the verdict.
public struct RelatedLine: Sendable, Equatable {
    public enum Kind: Sendable, Equatable {
        /// Holds the rung up.
        case supports
        /// Argues against it — shown, never subtracted.
        case contradicts
        /// A difference that is not a verdict (bytes, codecs, sizes).
        case differs
        /// Looks like a clue and is not ("happy birthday" in both).
        case nonClue
        /// Something the catalog does not have yet.
        case missing
    }
    public var kind: Kind
    public var words: String
    public init(_ kind: Kind, _ words: String) {
        self.kind = kind
        self.words = words
    }
}

/// Which of two transfers of ONE recording is the better keep.
public enum BetterTransfer: Sendable, Equatable {
    case a(why: String), b(why: String), tie
    public var side: PairSide? {
        switch self {
        case .a: return .a
        case .b: return .b
        case .tie: return nil
        }
    }
}

public struct RelatedVerdict: Sendable, Equatable {
    public var rung: RelatedRung?
    public var band: RelatedBand
    public var headline: String
    public var lines: [RelatedLine]
    /// Rung 5 only: the better transfer, by the ordered list.
    public var better: BetterTransfer?
    public var isIdenticalCopy: Bool { rung == .identicalCopy }
}

// MARK: - The ladder

public enum RelatedLadder {

    /// Rung 4 needs at least this much shared sound.
    public static let minSharedSeconds: Double = 5
    /// Two reliable days this far apart or less are "the same day" (an
    /// occasion that ran past midnight; a date written the morning after).
    public static let sameDayToleranceDays = 1

    /// The ladder, top rung first: each step answers or adds its lines and
    /// passes the pair down. A file that is not on disk gets no verdict at
    /// all: the catalog's hashes and fingerprints describe a file that was
    /// there, and nothing can be verified against one that is not.
    public static func judge(_ e: RelatedEvidence) -> RelatedVerdict {
        var lines: [RelatedLine] = []
        if let v = notOnDisk(e, into: &lines) { return v }
        let dates = dateRelation(e, into: &lines)
        if let v = identicalCopy(e, into: &lines) { return v }
        if let v = whatTheSoundSays(e, dates: dates, into: &lines) { return v }
        if let v = whatTheFramesSay(e, into: &lines) { return v }
        return calendarAndPeople(e, dates: dates, into: &lines)
    }

    // MARK: Before the ladder — is the file there?

    static func notOnDisk(_ e: RelatedEvidence, into lines: inout [RelatedLine]) -> RelatedVerdict? {
        let goneA = e.a.isOnDisk == false, goneB = e.b.isOnDisk == false
        guard goneA || goneB else { return nil }
        let which = goneA && goneB ? "Neither file is" : goneA ? "The first file is not" : "The second file is not"
        lines.append(.init(.missing, "\(which) at its path — the catalog row points at nothing. Rescan the drive."))
        if let da = e.a.digest, let db = e.b.digest, da == db, e.a.sizeBytes == e.b.sizeBytes {
            lines.append(.init(.nonClue, "The catalog's stored SHA-256s match (\(short(da))) — what WAS there, not what is."))
        }
        return RelatedVerdict(rung: nil, band: .notEnoughEvidence,
                              headline: goneA && goneB ? "Neither file is on disk." : "One file is not on disk — nothing can be verified.",
                              lines: lines, better: nil)
    }

    // MARK: Rung 6

    static func identicalCopy(_ e: RelatedEvidence, into lines: inout [RelatedLine]) -> RelatedVerdict? {
        if let da = e.a.digest, let db = e.b.digest, !da.isEmpty, da == db, e.a.sizeBytes == e.b.sizeBytes, e.a.sizeBytes > 0 {
            lines.insert(.init(.supports, "Whole-file SHA-256 equal (\(short(da))), \(bytes(e.a.sizeBytes)) both."), at: 0)
            // A contradiction is shown even when a higher rung wins (codex 10/15 F4).
            switch e.audio {
            case .different?:
                lines.append(.init(.contradicts, "Sound: nothing in common at any offset — the bytes are identical, so one fingerprint is stale or partial. Fingerprint again."))
            case .overlap(_, let seconds)?:
                lines.append(.init(.contradicts, "Sound: only \(Int(seconds.rounded())) s matched at one offset although the bytes are identical — one fingerprint is stale or partial. Fingerprint again."))
            default: break
            }
            peopleAndWords(e, rung: .identicalCopy, into: &lines)
            return RelatedVerdict(rung: .identicalCopy, band: .sameEvent,
                                  headline: "The same recording, byte for byte.", lines: lines, better: nil)
        }
        if e.a.digest != nil, e.b.digest != nil {
            lines.append(.init(.differs, "Different bytes (SHA-256 differs)."))
        } else {
            // Rick 2026-10-16: two byte-identical Christmas .flv copies carried only
            // the sampled `v1:` hash, so this rung never fired and the pair read as
            // "two transfers" — say so, instead of staying silent.
            let which = e.a.digest == nil && e.b.digest == nil ? "either file" : e.a.digest == nil ? "the first file" : "the second file"
            lines.append(.init(.missing, "No whole-file SHA-256 for \(which) — Content Analysis ▸ Full Hashes proves whether these are copies."))
        }
        return nil
    }

    // MARK: Rungs 5 and 4 — the sound

    static func whatTheSoundSays(_ e: RelatedEvidence, dates: DateRelation, into lines: inout [RelatedLine]) -> RelatedVerdict? {
        switch e.audio {
        case .sameRecording?:
            lines.insert(.init(.supports, "Sound: \(pct(e.audioCoverage)) of the audible seconds match at one offset, the whole length."), at: 0)
            peopleAndWords(e, rung: .sameRecording, into: &lines)
            return RelatedVerdict(rung: .sameRecording, band: .sameEvent, headline: "Two transfers of one recording.",
                                  lines: lines, better: betterTransfer(e, into: &lines))
        case .containedInMaster(let offset)?:
            return clip(e, clip: .a, offset: offset, into: &lines)
        case .masterContainedInQuery(let offset)?:
            return clip(e, clip: .b, offset: offset, into: &lines)
        case .overlap(let offset, let seconds)? where seconds >= minSharedSeconds:
            return sameMoment(e, offset: offset, seconds: seconds, dates: dates, into: &lines)
        case .overlap?, .different?:
            lines.append(.init(.contradicts, "Sound: nothing in common at any offset."))
        case .inconclusive(let why)?:
            lines.append(.init(.missing, "Sound: the fingerprints can't be compared (\(inconclusive(why)))."))
        case nil:
            soundAbsence(e, into: &lines)
        }
        return nil
    }

    /// One side is cut from the other.
    static func clip(_ e: RelatedEvidence, clip: PairSide, offset: Double, into lines: inout [RelatedLine]) -> RelatedVerdict {
        let clipSide = clip == .a ? e.a : e.b
        let off = max(0, offset)
        lines.insert(.init(.supports, "Sound: \(pct(e.audioCoverage)) of the clip's audible seconds match the other at one offset, \(mmss(off)), spread end to end."), at: 0)
        peopleAndWords(e, rung: .sameRecording, into: &lines)
        return RelatedVerdict(rung: .sameRecording,
                              band: .clipFromSameEvent(clip: clip, seconds: clipSide.durationSeconds, offsetSeconds: off),
                              headline: "A \(mmss(clipSide.durationSeconds)) clip cut from the other at \(mmss(off)).",
                              lines: lines, better: nil)
    }

    /// Two microphones in one room — unless the reliable dates say otherwise.
    static func sameMoment(_ e: RelatedEvidence, offset: Double, seconds: Double, dates: DateRelation,
                           into lines: inout [RelatedLine]) -> RelatedVerdict? {
        let shared = Int(seconds.rounded()), at = mmss(max(0, offset))
        if dates == .conflict {
            lines.insert(.init(.contradicts, "\(shared) s of shared sound at \(at), but the reliable dates disagree — the same song at two parties, or one date is wrong."), at: 0)
            return nil
        }
        lines.insert(.init(.supports, "Sound: \(shared) s shared at \(at), then each goes its own way — two microphones in one room."), at: 0)
        peopleAndWords(e, rung: .sameMoment, into: &lines)
        return RelatedVerdict(rung: .sameMoment, band: .differentCapture(sharedSeconds: seconds),
                              headline: "Two cameras at one moment: \(shared) s of shared sound at \(at).",
                              lines: lines, better: nil)
    }

    /// Why the sound could not be asked: silence, or no fingerprint yet.
    static func soundAbsence(_ e: RelatedEvidence, into lines: inout [RelatedLine]) {
        func which(_ a: Bool, _ b: Bool) -> String { a && b ? "either file" : a ? "the first file" : "the second file" }
        if e.a.isSilent || e.b.isSilent {
            lines.append(.init(.nonClue, "No sound in \(which(e.a.isSilent, e.b.isSilent)) — the sound can't say."))
        } else if !e.a.hasFingerprint || !e.b.hasFingerprint {
            lines.append(.init(.missing, "No sound fingerprint yet for \(which(!e.a.hasFingerprint, !e.b.hasFingerprint)) — Content Analysis ▸ Sound Prints"))
        }
    }

    // MARK: Rung 5 for silent footage — the frames

    static func whatTheFramesSay(_ e: RelatedEvidence, into lines: inout [RelatedLine]) -> RelatedVerdict? {
        switch e.video {
        case .aligned(let coverage, let offset)? where coverage >= 0.5:
            let clip: PairSide = e.a.durationSeconds <= e.b.durationSeconds ? .a : .b
            let clipSide = clip == .a ? e.a : e.b
            let off = max(0, offset)
            lines.insert(.init(.supports, "Frames: \(pct(coverage)) of the shorter file's frames sit inside the other at \(mmss(off))."), at: 0)
            peopleAndWords(e, rung: .sameRecording, into: &lines)
            let whole = coverage >= 0.95 && abs(e.a.durationSeconds - e.b.durationSeconds) <= 2
            return RelatedVerdict(rung: .sameRecording,
                                  band: whole ? .sameEvent : .clipFromSameEvent(clip: clip, seconds: clipSide.durationSeconds, offsetSeconds: off),
                                  headline: whole ? "Two transfers of one recording (by the frames; no sound to compare)."
                                                  : "A \(mmss(clipSide.durationSeconds)) clip cut from the other at \(mmss(off)) (by the frames).",
                                  lines: lines, better: whole ? betterTransfer(e, into: &lines) : nil)
        case .aligned?, .noRunInCommon?:
            lines.append(.init(.contradicts, "Frames: no run in common."))
            return nil
        case nil:
            return nil
        }
    }

    // MARK: Rungs 3, 2, 1 — the calendar and the people

    static func calendarAndPeople(_ e: RelatedEvidence, dates: DateRelation, into lines: inout [RelatedLine]) -> RelatedVerdict {
        let people = e.a.people.intersection(e.b.people)
        let names = e.a.namesSaid.intersection(e.b.namesSaid)
        let sameFolder = e.a.folderLabel != nil && e.a.folderLabel == e.b.folderLabel
        peopleAndWords(e, rung: nil, into: &lines)
        guard evidenceAvailable(e) else {
            return RelatedVerdict(rung: nil, band: .notEnoughEvidence, headline: "Not enough evidence yet.", lines: lines, better: nil)
        }
        // GH #325: "different" is said only on a reliable contradiction;
        // without one the band says what is not known, in its own word.
        let apart = reliablyApart(e, dates: dates)
        guard !people.isEmpty || !names.isEmpty || sameFolder else {
            guard apart else {
                let band = RelatedBand.noConnectionEstablished
                return RelatedVerdict(rung: RelatedRung.none, band: band, headline: band.word + ".", lines: lines, better: nil)
            }
            return RelatedVerdict(rung: RelatedRung.none, band: .differentEvents,
                                  headline: "These files do not represent the same event in any way.", lines: lines, better: nil)
        }
        if dates == .sameDay {
            return RelatedVerdict(rung: .sameOccasion, band: .differentCapture(sharedSeconds: 0),
                                  headline: "The same day, the same people — different footage.", lines: lines, better: nil)
        }
        guard apart else {
            // Not the same reliable day and not reliably apart: the date relation is unknown.
            let band = RelatedBand.occasionUnresolved(dateUnknown: e.a.year == nil && e.b.year == nil)
            return RelatedVerdict(rung: .related, band: band, headline: band.word + ".", lines: lines, better: nil)
        }
        let what = people.isEmpty ? (names.isEmpty ? "a folder" : "names") : "people"
        return RelatedVerdict(rung: .related, band: .differentEvents,
                              headline: "Different occasions that share \(what).", lines: lines, better: nil)
    }

    /// A RELIABLE contradiction (GH #325) — the only ground for "Different
    /// events" on rungs 2 and 1:
    ///   • both days are reliable and apart (`dates == .conflict`), or
    ///   • the sound was compared and nothing matched (`.different`, or an
    ///     overlap too short for rung 4) AND each side has at least
    ///     `minSharedSeconds` of audible sound. Below that floor no run the
    ///     matcher would call anything can exist, so "different" is the only
    ///     answer it could have given and proves nothing; audible seconds
    ///     that are not known count as below it.
    /// Frames with no run in common, different confirmed people and
    /// different folder names are shown as lines but are not this: two
    /// cameras at one party can differ in all three.
    static func reliablyApart(_ e: RelatedEvidence, dates: DateRelation) -> Bool {
        if dates == .conflict { return true }
        switch e.audio {
        case .different?, .overlap?:
            return min(e.a.audibleSeconds ?? 0, e.b.audibleSeconds ?? 0) >= minSharedSeconds
        default:
            return false
        }
    }

    // MARK: Pieces

    enum DateRelation { case sameDay, conflict, unknown }

    /// Both days reliable: the same day (within tolerance) or a conflict.
    /// Anything else is unknown — and said so, as a non-clue, when one side
    /// has only an unreliable date. A side without a day may still carry a
    /// year (`yearsWithoutADay`).
    static func dateRelation(_ e: RelatedEvidence, into lines: inout [RelatedLine]) -> DateRelation {
        guard let da = e.a.day, let db = e.b.day else { return yearsWithoutADay(e, into: &lines) }
        let both = e.a.dayIsReliable && e.b.dayIsReliable
        let gap = abs(daysBetween(da, db))
        if both {
            if gap <= sameDayToleranceDays {
                lines.append(.init(.supports, "Same day: \(words(da))."))
                return .sameDay
            }
            lines.append(.init(.contradicts, "Dates disagree: \(words(da)) vs \(words(db))."))
            return .conflict
        }
        if gap <= sameDayToleranceDays {
            lines.append(.init(.nonClue, "Same day on the file (\(words(da))), but one date is not reliable."))
        } else {
            lines.append(.init(.nonClue, "File dates differ (\(words(da)) vs \(words(db))) — one is a file date, not the event's."))
        }
        return .unknown
    }

    /// A day is missing on at least one side (review 12/04): what the YEARS
    /// say. Two reliable years that differ are a conflict, like two reliable
    /// days apart; the same year is not "the same day", so it stays unknown.
    /// "No date" is said only of a side that carries no year at all.
    static func yearsWithoutADay(_ e: RelatedEvidence, into lines: inout [RelatedLine]) -> DateRelation {
        guard let ya = e.a.year, let yb = e.b.year else {
            switch (e.a.year == nil, e.b.year == nil) {
            case (true, true): lines.append(.init(.missing, "No date on either file."))
            case (true, false): lines.append(.init(.missing, "No date on the first file."))
            default: lines.append(.init(.missing, "No date on the second file."))
            }
            return .unknown
        }
        if let ra = e.a.reliableYear, let rb = e.b.reliableYear, ra != rb {
            lines.append(.init(.contradicts, "Years disagree: \(ra) vs \(rb)."))
            return .conflict
        }
        if ya == yb {
            lines.append(.init(.nonClue, "Same year (\(ya)); the day is not known."))
        } else {
            lines.append(.init(.nonClue, "Years differ (\(ya) vs \(yb)), but one date is not reliable."))
        }
        return .unknown
    }

    /// People, names and words — supports or contradicts by rung; occasion
    /// words in common are never more than a non-clue.
    static func peopleAndWords(_ e: RelatedEvidence, rung: RelatedRung?, into lines: inout [RelatedLine]) {
        let people = e.a.people.intersection(e.b.people).sorted()
        if !people.isEmpty {
            lines.append(.init(.supports, "\(people.joined(separator: ", ")) seen in both."))
        } else if !e.a.people.isEmpty, !e.b.people.isEmpty {
            let kind: RelatedLine.Kind = (rung ?? RelatedRung.none) >= .sameRecording ? .differs : .contradicts
            lines.append(.init(kind, "Different people: \(e.a.people.sorted().joined(separator: ", ")) vs \(e.b.people.sorted().joined(separator: ", "))."))
        }
        let names = e.a.namesSaid.intersection(e.b.namesSaid).sorted()
        if !names.isEmpty { lines.append(.init(.supports, "Names said in both: \(names.joined(separator: ", ")).")) }
        let words = e.a.occasionWords.intersection(e.b.occasionWords).sorted()
        if !words.isEmpty { lines.append(.init(.nonClue, "Both say \"\(words.joined(separator: "\", \""))\": the kind of occasion, not the occasion.")) }
        if let fa = e.a.folderLabel, fa == e.b.folderLabel { lines.append(.init(.supports, "Same folder label: \(fa).")) }
        if let r = rung, r >= .sameRecording { codecLines(e, into: &lines) }
    }

    static func codecLines(_ e: RelatedEvidence, into lines: inout [RelatedLine]) {
        if e.a.codec != e.b.codec, e.a.codec != .unknown, e.b.codec != .unknown {
            lines.append(.init(.differs, "Codecs differ: \(e.a.codec.rawValue) vs \(e.b.codec.rawValue) — expected between a capture and an export."))
        }
    }

    /// Rung 5: which transfer to keep. Ordered: longer audible duration
    /// (by more than 5 %), original-generation codec, frame size, bit rate.
    static func betterTransfer(_ e: RelatedEvidence, into lines: inout [RelatedLine]) -> BetterTransfer {
        let la = e.a.audibleSeconds ?? e.a.durationSeconds, lb = e.b.audibleSeconds ?? e.b.durationSeconds
        if la > lb * 1.05 { return .a(why: "longer: \(mmss(la)) vs \(mmss(lb))") }
        if lb > la * 1.05 { return .b(why: "longer: \(mmss(lb)) vs \(mmss(la))") }
        if e.a.codec == .original, e.b.codec == .delivery { return .a(why: "an original-generation codec; the other is a delivery re-encode") }
        if e.b.codec == .original, e.a.codec == .delivery { return .b(why: "an original-generation codec; the other is a delivery re-encode") }
        if let ha = e.a.frameHeight, let hb = e.b.frameHeight, ha != hb { return ha > hb ? .a(why: "larger frame: \(ha) vs \(hb) lines") : .b(why: "larger frame: \(hb) vs \(ha) lines") }
        if let ra = e.a.bitRate, let rb = e.b.bitRate, ra != rb { return ra > rb ? .a(why: "higher bit rate") : .b(why: "higher bit rate") }
        return .tie
    }

    /// Could the ladder ask anything at all?
    static func evidenceAvailable(_ e: RelatedEvidence) -> Bool {
        if let v = e.audio { if case .inconclusive = v { } else { return true } }
        if e.video != nil { return true }
        if e.a.dayIsReliable, e.b.dayIsReliable, e.a.day != nil, e.b.day != nil { return true }
        // Two reliable years that differ are a contradiction even with no day (review 12/04).
        if let ya = e.a.reliableYear, let yb = e.b.reliableYear, ya != yb { return true }
        if !e.a.people.isEmpty, !e.b.people.isEmpty { return true }
        if e.a.folderLabel != nil, e.b.folderLabel != nil { return true }
        return false
    }

    static func inconclusive(_ why: AudioMatchInconclusiveReason) -> String {
        switch why {
        case .incompatibleRecipe: return "different fingerprint recipes — fingerprint again"
        case .queryIncomplete: return "the first file's fingerprint is partial"
        case .masterIncomplete: return "the second file's fingerprint is partial"
        case .bothIncomplete: return "both fingerprints are partial"
        }
    }

    // MARK: Words

    static func daysBetween(_ a: EventDay, _ b: EventDay) -> Int {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC") ?? .current
        guard let da = cal.date(from: DateComponents(year: a.year, month: a.month, day: a.day)),
              let db = cal.date(from: DateComponents(year: b.year, month: b.month, day: b.day)) else { return Int.max / 2 }
        return cal.dateComponents([.day], from: da, to: db).day ?? Int.max / 2
    }
    public static func mmss(_ s: Double) -> String {
        let t = max(0, Int(s.rounded()))
        return t >= 3600 ? String(format: "%d:%02d:%02d", t / 3600, t % 3600 / 60, t % 60) : String(format: "%d:%02d", t / 60, t % 60)
    }
    static func pct(_ v: Double?) -> String { v.map { "\(Int(($0 * 100).rounded())) %" } ?? "most" }
    static func short(_ digest: String) -> String { digest.count > 8 ? "\(digest.prefix(4))…\(digest.suffix(4))" : digest }
    static func bytes(_ n: Int64) -> String {
        let gb = Double(n) / 1_000_000_000
        return gb >= 1 ? String(format: "%.1f GB", gb) : String(format: "%.0f MB", Double(n) / 1_000_000)
    }
    static func words(_ d: EventDay) -> String {
        let months = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]
        let m = (1...12).contains(d.month) ? months[d.month - 1] : "\(d.month)"
        return "\(m) \(d.day), \(d.year)"
    }
}
