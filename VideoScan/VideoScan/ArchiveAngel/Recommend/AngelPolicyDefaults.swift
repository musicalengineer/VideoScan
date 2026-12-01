// AngelPolicyDefaults.swift
// The Archive Angel's DEFAULT recommendation rules, written as data
// (Consolidation S3b, 2026-09-22). Everything the scorer and the classifier
// used to hard-code as a recommendation criterion lives in one of these
// values, and ArchiveAngelPolicy.default.json is exactly their encoding
// (AngelRecommendationPolicyTests pins bundled == built-in):
//
//   floors     the ordered hard floors (first hit excludes; `starExempt`
//              lets a person's star override machine evidence;
//              `explicitPicks: false` = only the Angel's own proposals)
//   signals    the evidence lines that add up to the score (order = the
//              order printed; the download cap and fatigue come last
//              because they act on the total so far)
//   grades     the A/B/C/D score bands
//   tables     originality ranks, delivery codecs, family-origin folders,
//              app-cache folders + stem names/globs (no regex — codex
//              #1643), the derivative index cap
//   recommend  the classes (Ready / Needs a date / Worth a look), vouches,
//              the date rule, the copy chooser
//
// The numbers each built-in kind uses (★★★ = 100, the 2-minute floor…) stay
// in `weights` (ArchiveAngelWeights) so a schema-1 policy.json still means
// what it meant.
//
// NOT in the policy, deliberately (the policy says WHAT to recommend, not
// how the machine paces itself): the sweep cadence (launch 90 s, 1 min after
// an edit, every 15 min, 500-record slices), evidence freshness (24 h) and
// the fresh-slot scan budget (200), the attention memory's per-record event
// cap (12), and the buffer rules. Those protect the Mac's memory and the
// user's attention and change only with a code review.

import Foundation
import VideoScanCore

// MARK: - Grade bands

/// Score → letter. A ≥ `a`, B ≥ `b`, C ≥ `c`, D ≥ `d`, else X.
struct AngelGradeBands: Codable, Sendable, Equatable {
    var a = 100
    var b = 60
    var c = 25
    var d = 1

    static let standard = AngelGradeBands()

    func grade(for score: Int) -> ArchiveAngelGrade {
        if score >= a { return .a }
        if score >= b { return .b }
        if score >= c { return .c }
        if score >= d { return .d }
        return .x
    }

    var problems: [String] {
        guard 1 <= d, d < c, c < b, b < a, a <= AngelRecommendationPolicy.pointRange.upperBound else {
            return ["grades must rise: 1 ≤ d < c < b < a ≤ \(AngelRecommendationPolicy.pointRange.upperBound) (got a \(a), b \(b), c \(c), d \(d))"]
        }
        return []
    }
}

// MARK: - Coverage (rules v13; event labels v14)

/// How a batch spreads across events and years (2026-09-26,
/// docs/design/footage_groups_gap_plan_2026-09-26.md Stage 2). Rick: promote the
/// most content with the most signal while avoiding noise — "if AA
/// recommends 5 different versions of the same Thanksgiving 1994, rather
/// than misc birthdays, trips, christmas from other years not yet
/// archived, then AA is not working that well." Every field is a
/// post-band batch rule or a signal's numbers; none of them reorders the
/// ranked list (codex #1643 A4). Every key has a default, so a policy.json
/// written before v13 reads exactly as it did plus today's coverage.
struct AngelCoverageRules: Codable, Sendable, Equatable {
    /// One pick per EVENT per batch (ArchiveAngelEvent: the same day, or —
    /// rules v14, `eventLabels` — the same labelled occasion in the same
    /// year). The rest wait for a later batch.
    var onePerEvent = true
    /// At most this many picks of one YEAR per batch; 0 = no cap. A batch
    /// is never left short for it — when other years cannot fill the
    /// batch, the best held-back rows top it up.
    var maxPerYearPerBatch = 2
    /// The `backlogBonus` signal: the most points a year with a deep
    /// unarchived backlog and few archived files can earn (scaled by the
    /// share of the year still unarchived). 0 switches the signal off.
    var backlogBonusMax = 20
    /// A year earns the bonus only with at least this many videos still
    /// to archive (a year with three clips is not a backlog).
    var backlogMinimumUnarchived = 10
    /// Rules v14 (2026-09-29): event LABELS widen `onePerEvent`'s event
    /// from a day to an occasion — Christmas Dec 24–26, a family birthday
    /// ±`birthdayWindowDays`, a name word ("xmas94") with the year
    /// (VideoScanCore.EventLabeler). A labelled file's event is
    /// "e:christmas:1994" AS WELL AS its day, so two Christmas-1994 files
    /// on different days are one event and two files of one day still
    /// are. false = rules v13's day key exactly.
    var eventLabels = true
    /// A day within this many days of a People-tab birthday is that
    /// person's birthday (0…14).
    var birthdayWindowDays = EventLabeler.defaultBirthdayWindowDays

    /// Any rule on: the sweep and the walk run the coverage pre-pass, and
    /// the cached pick checks the catalog stamps. All off = rules v12 and
    /// the pre-pass costs nothing (QA MINOR, 2026-09-26: ~0.8 s per 100k on
    /// the main actor otherwise). The labels only refine `onePerEvent`, so
    /// they never make coverage active on their own.
    var isActive: Bool { onePerEvent || maxPerYearPerBatch > 0 || backlogBonusMax > 0 }

    static let standard = AngelCoverageRules()
    /// Rules v12 behaviour: no event pass, no cap, no bonus.
    static let off = AngelCoverageRules(onePerEvent: false, maxPerYearPerBatch: 0,
                                        backlogBonusMax: 0, backlogMinimumUnarchived: 0, eventLabels: false)

    init(onePerEvent: Bool = true, maxPerYearPerBatch: Int = 2, backlogBonusMax: Int = 20,
         backlogMinimumUnarchived: Int = 10, eventLabels: Bool = true,
         birthdayWindowDays: Int = EventLabeler.defaultBirthdayWindowDays) {
        self.onePerEvent = onePerEvent
        self.maxPerYearPerBatch = maxPerYearPerBatch
        self.backlogBonusMax = backlogBonusMax
        self.backlogMinimumUnarchived = backlogMinimumUnarchived
        self.eventLabels = eventLabels
        self.birthdayWindowDays = birthdayWindowDays
    }

    /// Every key optional: an older file, or one that names a single key,
    /// keeps the defaults for the rest (the merge does this too; this is
    /// the belt to its braces for a directly decoded file).
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        onePerEvent = try c.decodeIfPresent(Bool.self, forKey: .onePerEvent) ?? true
        maxPerYearPerBatch = try c.decodeIfPresent(Int.self, forKey: .maxPerYearPerBatch) ?? 2
        backlogBonusMax = try c.decodeIfPresent(Int.self, forKey: .backlogBonusMax) ?? 20
        backlogMinimumUnarchived = try c.decodeIfPresent(Int.self, forKey: .backlogMinimumUnarchived) ?? 10
        eventLabels = try c.decodeIfPresent(Bool.self, forKey: .eventLabels) ?? true
        birthdayWindowDays = try c.decodeIfPresent(Int.self, forKey: .birthdayWindowDays)
            ?? EventLabeler.defaultBirthdayWindowDays
    }

    private enum CodingKeys: String, CodingKey {
        case onePerEvent, maxPerYearPerBatch, backlogBonusMax, backlogMinimumUnarchived, eventLabels, birthdayWindowDays
    }

    var problems: [String] {
        var out: [String] = []
        if !(0...1_000).contains(maxPerYearPerBatch) {
            out.append("coverage.maxPerYearPerBatch = \(maxPerYearPerBatch) — must be 0…1000 (0 = no cap)")
        }
        if !AngelRecommendationPolicy.pointRange.contains(backlogBonusMax) {
            out.append("coverage.backlogBonusMax = \(backlogBonusMax) — must be "
                       + "\(AngelRecommendationPolicy.pointRange.lowerBound)…\(AngelRecommendationPolicy.pointRange.upperBound)")
        }
        if !(0...1_000_000).contains(backlogMinimumUnarchived) {
            out.append("coverage.backlogMinimumUnarchived = \(backlogMinimumUnarchived) — must be 0…1000000")
        }
        if !(0...EventLabeler.maxBirthdayWindowDays).contains(birthdayWindowDays) {
            out.append("coverage.birthdayWindowDays = \(birthdayWindowDays) — must be 0…\(EventLabeler.maxBirthdayWindowDays)")
        }
        return out
    }
}

// MARK: - Tables

/// The lookup tables the built-in floors, signals and the batch order read.
/// No field is a regular expression (codex #1643): the app-cache stem rule
/// is AngelStemMatcher's closed, linear-time language.
struct AngelPolicyTables: Codable, Sendable, Equatable {
    /// "Most original" rank of an ffprobe codec name, 0 = most original
    /// (T10 H2, Rick 2026-09-11) — a tie-break only, never points.
    var originality: [String: Int]
    /// The rank of a codec not in `originality` (empty = un-probed).
    var originalityUnknown: Int
    /// Codecs a download or rip arrives in (the download cap, T10 H1).
    var deliveryCodecs: [String]
    /// Folder names only a family's own editing leaves behind; a name
    /// starting with "." matches as a suffix (".imovielibrary").
    var familyOriginFolders: [String]
    /// Folder names an editing app writes for itself (whole components).
    var appCacheFolders: [String]
    /// A file stem that is a bare tool noun ("Cache", "render") —
    /// compared whole, case-insensitively.
    var appCacheStemNames: [String]
    /// true: a noun may carry a number — one optional separator (space,
    /// `_`, `-`) then digits ("Cache-30", "render_7", "tmp12").
    var appCacheStemNumbered: Bool
    /// Extra whole-stem patterns: literal text, `*` = any run ("render*",
    /// "*_proxy", "pre*post", "*cache*"). At most one `*`, or two when
    /// they are the first and last character. Default: none.
    var appCacheStemGlobs: [String]
    /// T10 H3: originals indexed per key when relating exports to their
    /// originals — bounds the pass at 100k same-named clips.
    var maxOriginalsPerKey: Int

    // Derived once (lower-cased lookups, the compiled stem matcher). Not
    // encoded, not compared (`==` below reads only the fields above).
    private(set) var originalityLower: [String: Int] = [:]
    private(set) var deliveryCodecSet: Set<String> = []
    private(set) var appCacheFolderSet: Set<String> = []
    private(set) var familyOriginLower: [String] = []
    /// Linear time, no backtracking (AngelStemMatcher).
    private(set) var appCacheStemMatcher = AngelStemMatcher(names: [], numbered: false, globs: [])

    static func == (a: AngelPolicyTables, b: AngelPolicyTables) -> Bool {
        a.originality == b.originality && a.originalityUnknown == b.originalityUnknown
            && a.deliveryCodecs == b.deliveryCodecs && a.familyOriginFolders == b.familyOriginFolders
            && a.appCacheFolders == b.appCacheFolders && a.appCacheStemNames == b.appCacheStemNames
            && a.appCacheStemNumbered == b.appCacheStemNumbered && a.appCacheStemGlobs == b.appCacheStemGlobs
            && a.maxOriginalsPerKey == b.maxOriginalsPerKey
    }

    private enum CodingKeys: String, CodingKey {
        case originality, originalityUnknown, deliveryCodecs, familyOriginFolders, appCacheFolders
        case appCacheStemNames, appCacheStemNumbered, appCacheStemGlobs, maxOriginalsPerKey
    }

    init(originality: [String: Int], originalityUnknown: Int, deliveryCodecs: [String],
         familyOriginFolders: [String], appCacheFolders: [String], appCacheStemNames: [String],
         appCacheStemNumbered: Bool, appCacheStemGlobs: [String], maxOriginalsPerKey: Int) {
        self.originality = originality
        self.originalityUnknown = originalityUnknown
        self.deliveryCodecs = deliveryCodecs
        self.familyOriginFolders = familyOriginFolders
        self.appCacheFolders = appCacheFolders
        self.appCacheStemNames = appCacheStemNames
        self.appCacheStemNumbered = appCacheStemNumbered
        self.appCacheStemGlobs = appCacheStemGlobs
        self.maxOriginalsPerKey = maxOriginalsPerKey
        derive()
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        originality = try c.decode([String: Int].self, forKey: .originality)
        originalityUnknown = try c.decode(Int.self, forKey: .originalityUnknown)
        deliveryCodecs = try c.decode([String].self, forKey: .deliveryCodecs)
        familyOriginFolders = try c.decode([String].self, forKey: .familyOriginFolders)
        appCacheFolders = try c.decode([String].self, forKey: .appCacheFolders)
        appCacheStemNames = try c.decode([String].self, forKey: .appCacheStemNames)
        appCacheStemNumbered = try c.decode(Bool.self, forKey: .appCacheStemNumbered)
        appCacheStemGlobs = try c.decode([String].self, forKey: .appCacheStemGlobs)
        maxOriginalsPerKey = try c.decode(Int.self, forKey: .maxOriginalsPerKey)
        derive()
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(originality, forKey: .originality)
        try c.encode(originalityUnknown, forKey: .originalityUnknown)
        try c.encode(deliveryCodecs, forKey: .deliveryCodecs)
        try c.encode(familyOriginFolders, forKey: .familyOriginFolders)
        try c.encode(appCacheFolders, forKey: .appCacheFolders)
        try c.encode(appCacheStemNames, forKey: .appCacheStemNames)
        try c.encode(appCacheStemNumbered, forKey: .appCacheStemNumbered)
        try c.encode(appCacheStemGlobs, forKey: .appCacheStemGlobs)
        try c.encode(maxOriginalsPerKey, forKey: .maxOriginalsPerKey)
    }

    private mutating func derive() {
        originalityLower = Dictionary(originality.map { ($0.key.lowercased(), $0.value) }, uniquingKeysWith: { a, _ in a })
        deliveryCodecSet = Set(deliveryCodecs.map { $0.lowercased() })
        appCacheFolderSet = Set(appCacheFolders.map { $0.lowercased() })
        familyOriginLower = familyOriginFolders.map { $0.lowercased() }
        // A glob validation refuses compiles to nothing here; such a table
        // never runs — validation refuses the whole policy.
        appCacheStemMatcher = AngelStemMatcher(names: appCacheStemNames, numbered: appCacheStemNumbered,
                                               globs: appCacheStemGlobs)
    }

    static let maxEntries = 500

    var problems: [String] {
        var out: [String] = []
        for (name, n) in [("originality", originality.count), ("deliveryCodecs", deliveryCodecs.count),
                          ("familyOriginFolders", familyOriginFolders.count), ("appCacheFolders", appCacheFolders.count)]
        where n > Self.maxEntries {
            out.append("tables.\(name): more than \(Self.maxEntries) entries")
        }
        for (codec, rank) in originality where !(0...100).contains(rank) {
            out.append("tables.originality[\"\(codec)\"] = \(rank) — must be 0…100")
        }
        if !(0...100).contains(originalityUnknown) { out.append("tables.originalityUnknown = \(originalityUnknown) — must be 0…100") }
        if !(1...64).contains(maxOriginalsPerKey) { out.append("tables.maxOriginalsPerKey = \(maxOriginalsPerKey) — must be 1…64") }
        out += AngelStemMatcher.problems(names: appCacheStemNames, globs: appCacheStemGlobs)
        return out
    }

    static let standard = AngelPolicyTables(
        originality: [
            "dvvideo": 0, "dv": 0,
            "mjpeg": 1,
            "mpeg2video": 2, "hdv": 3,
            "prores": 4,
            "ffv1": 5,
            "mpeg1video": 6,
            "svq3": 7,
            "h264": 8, "avc1": 8, "hevc": 8, "mpeg4": 8, "vp9": 8,
        ],
        originalityUnknown: 9,
        deliveryCodecs: [
            "h264", "avc1", "mpeg4", "xvid", "divx", "msmpeg4v3", "msmpeg4v2", "msmpeg4",
            "hevc", "h265", "vp8", "vp9", "av1", "wmv3", "wmv2", "vc1", "flv1", "theora",
        ],
        familyOriginFolders: [
            ".imovielibrary", ".imovieproject", "imovie events", "imovie projects", "family movies",
            "home movies", "home videos", "original media",
        ],
        appCacheFolders: [
            "imovie cache", "imovie movie cache", "imovie thumbnails", "imovie thumbnails.localized",
            "render files", "transcoded media", "proxy media", "analysis files", "thumbnail media",
            "cache", "caches", "renders", "proxies", "thumbnails", "temp", "tmp", ".cache", ".thumbnails",
            // Rules v12: Person Finder's compilation output folder — machine
            // edits of other files, never originals (three reached the live
            // list as Ready).
            "personsearchresults",
        ],
        // Exactly the retired `^(cache|render|proxy|proxies|preview|thumb|
        // thumbnail|temp|tmp)([ _-]?\d+)?$` (AngelStemMatcherTests: parity).
        appCacheStemNames: ["cache", "render", "proxy", "proxies", "preview", "thumb", "thumbnail", "temp", "tmp"],
        appCacheStemNumbered: true,
        // Rules v12: Person Finder's "Donna_compilation_39_h264_720p…" —
        // wherever it was copied to.
        appCacheStemGlobs: ["*_compilation_*"],
        maxOriginalsPerKey: 8)
}

// MARK: - The default rules

enum AngelPolicyDefaults {

    /// SAFETY floors (QA on S3, 2026-09-22 — the delete-safety principle:
    /// refuse over guess). A file that is not a video, is already in the
    /// Master Archive, has an archived copy, is gone, or sits on an offline
    /// volume must never be recommended. A policy.json that disables one of
    /// these, narrows it (`when`), exempts stars, spares explicit picks,
    /// changes its kind or reason — or drops it — is REFUSED whole.
    static let safetyFloorIDs: [String] = ["notVideo", "onMasterArchive", "angelWorkingCopy", "archivedCopy", "fileGone", "volumeOffline"]

    /// The canonical safety floors, in policy order. A `let` (computed
    /// once): the scorer's independent safety pass reads it per record.
    static let safetyFloors: [AngelRule] = floors.filter { safetyFloorIDs.contains($0.id) }

    /// Problems with the safety floors in `floors`; empty = all intact.
    static func safetyProblems(in floors: [AngelRule]) -> [String] {
        var out: [String] = []
        for canonical in safetyFloors {
            guard let r = floors.first(where: { $0.id == canonical.id }) else {
                out.append("floors: safety floor \"\(canonical.id)\" is missing — it cannot be removed, by design")
                continue
            }
            if !r.enabled || r.kind != canonical.kind || r.when != canonical.when || r.starExempt
                || !r.explicitPicks || r.rejection != canonical.rejection {
                out.append("floors: safety floor \"\(canonical.id)\" cannot be disabled or loosened (enabled, kind, when, "
                           + "starExempt, explicitPicks and rejection are fixed) — delete-safety principle")
            }
        }
        return out
    }

    /// The hard floors, in the order a person should hear the reason.
    static let floors: [AngelRule] = [
        AngelRule(id: "notVideo", kind: .notVideo, note: "Audio-only files, stills and un-probed files are not videos"),
        AngelRule(id: "onMasterArchive", kind: .onMasterArchive,
                  note: "The file is in the Master Archive or already has its copy there"),
        // Rules v12 (2026-09-25): the Angel's own buffer — companions it
        // prepared for review — is never material. Two 60-minute buffer
        // copies reached the live list as "Worth a look". A safety floor.
        AngelRule(id: "angelWorkingCopy", kind: .angelWorkingCopy,
                  note: "A companion Archive Angel prepared in its buffer — never material of its own"),
        // Rick 2026-09-22 (decision 3): archiveStage is never "archived" —
        // but Relocate's terminal stages mean the FILE IS GONE. v10 caught
        // them by accident ("stage ≥ Master"); this names them. Live catalog
        // that day: 839 of v10's 1,132 "Already in the archive" were these.
        AngelRule(id: "fileGone", kind: .match,
                  note: "Relocate marked the file deleted or unsalvageable",
                  when: [.init(field: .archiveStage, op: .in, value: .strings(["manuallyDeleted", "salvageFailed"]))],
                  rejection: "fileGone"),
        AngelRule(id: "archivedCopy", kind: .archivedCopy,
                  note: "A copy of it, or the original this is a version of, is already archived"),
        // QA on S3 (2026-09-22): Rick's "Extra copy" is a floor, so neither
        // the classes nor Prepare ever offer it over the Keep copy. A
        // default (switchable), not a safety floor: it is a curation choice.
        AngelRule(id: "extraCopy", kind: .match,
                  note: "You marked it an Extra copy — the Keep copy is the one to archive",
                  when: [.init(field: .duplicateDisposition, op: .eq, value: .string("extraCopy"))],
                  rejection: "extraCopy"),
        AngelRule(id: "notPlayable", kind: .notPlayable),
        AngelRule(id: "pairedHalf", kind: .pairedHalf, note: "Combine the A/V pair first; the combined file is the candidate"),
        // Rules v15 (Rick 2026-10-06): a video-only export was "Ready".
        // After pairedHalf, so a correlated half hears "combine first".
        // NOT a safety floor: `"enabled": false` in policy.json is how a
        // person allows silent footage. Never star-exempt; an explicit
        // pick (Prepare on a selection) may still take silent film.
        AngelRule(id: "noSound", kind: .noSound,
                  note: "No sound track, or Verify Audio found it silent or damaged — switch off to allow silent footage",
                  explicitPicks: false),
        AngelRule(id: "livePhotoMotion", kind: .livePhotoMotion,
                  note: "Rick 2026-09-21: a Live Photo's motion half is part of a photo", explicitPicks: false),
        AngelRule(id: "recentPhoneClip", kind: .recentPhoneClip,
                  note: "Rick 2026-09-21: only phone clips older than weights.recentPhoneClipYears",
                  explicitPicks: false),
        AngelRule(id: "appCache", kind: .appCache, starExempt: true),
        AngelRule(id: "derivativeOfOriginal", kind: .derivativeOfOriginal, starExempt: true),
        AngelRule(id: "tooShort", kind: .tooShort,
                  note: "weights.minimumDurationSeconds (explicit picks: explicitPickMinimumDurationSeconds)"),
        AngelRule(id: "proxyStream", kind: .proxyStream, starExempt: true),
        AngelRule(id: "markedJunk", kind: .markedJunk),
        AngelRule(id: "suspectedJunk", kind: .suspectedJunk, starExempt: true),
        AngelRule(id: "junkScore", kind: .junkScore, note: "weights.junkFloor", starExempt: true),
        AngelRule(id: "volumeOffline", kind: .volumeOffline),
        AngelRule(id: "resting", kind: .resting, note: "Attention memory: passed on three times, back after weights.restDays"),
    ]

    /// The evidence lines, in print order. The cap and fatigue act on the
    /// total of the lines above them, so they stay last.
    static let signals: [AngelRule] = [
        AngelRule(id: "stars", kind: .stars),
        AngelRule(id: "confirmedPeople", kind: .confirmedPeople),
        AngelRule(id: "machinePeople", kind: .machinePeople),
        AngelRule(id: "playHistory", kind: .playHistory),
        AngelRule(id: "richness", kind: .richness),
        AngelRule(id: "date", kind: .date),
        AngelRule(id: "duration", kind: .duration),
        AngelRule(id: "formatAtRisk", kind: .formatAtRisk),
        AngelRule(id: "onlyCopy", kind: .onlyCopy),
        AngelRule(id: "unassignedVolume", kind: .unassignedVolume),
        AngelRule(id: "audioProblem", kind: .audioProblem),
        // Rules v17: the file's issues in words (0 points) — the minor ones
        // listed; a flawed file's worst issue and its fix.
        AngelRule(id: "issues", kind: .issues),
        // Rules v13 coverage: a year the archive is missing earns points
        // (coverage.backlogBonusMax / backlogMinimumUnarchived).
        AngelRule(id: "backlogBonus", kind: .backlogBonus,
                  note: "A year with a deep backlog and few archived files earns up to coverage.backlogBonusMax"),
        AngelRule(id: "downloadCap", kind: .downloadCap),
        AngelRule(id: "fatigue", kind: .fatigue),
    ]

    /// Who vouched (the same signals the nudge counted) — Rick 2026-09-22:
    /// stage Ready / Master is a VOTE to archive, never "already archived".
    static let vouch: [AngelRule] = [
        AngelRule(id: "important", kind: .match,
                  when: [.init(field: .mediaDisposition, op: .eq, value: .string("important"))],
                  points: 3, line: "marked Important"),
        AngelRule(id: "stars", kind: .stars,
                  when: [.init(field: .starRating, op: .ge, value: .number(2))],
                  points: 1),
        AngelRule(id: "stageReady", kind: .match,
                  when: [.init(field: .archiveStage, op: .eq, value: .string("readyForArchive"))],
                  points: 2, line: "stage: Ready"),
        AngelRule(id: "stageMaster", kind: .match,
                  when: [.init(field: .archiveStage, op: .eq, value: .string("masterAssigned"))],
                  points: 1, line: "stage: Master"),
        AngelRule(id: "keeper", kind: .match,
                  when: [.init(field: .duplicateDisposition, op: .eq, value: .string("keep"))],
                  line: "the copy to keep", vouches: false),
    ]

    /// "Vouched, or grade A".
    static let recommendedByPersonOrAngel = AngelCondition(any: [
        .init(field: .vouched, op: .eq, value: .bool(true)),
        .init(field: .grade, op: .eq, value: .string("A")),
    ])

    /// "Vouched, or grade A or B" — anything the classes below would
    /// recommend at all.
    static let recommendedAtAll = AngelCondition(any: [
        .init(field: .vouched, op: .eq, value: .bool(true)),
        .init(field: .grade, op: .in, value: .strings(["A", "B"])),
    ])

    /// Rules v12 (docs/design/archive_angel_wise_design.md §3.4): a file whose
    /// bytes per second no real recording reaches (the live catalog holds
    /// 116 above 1 Gbps — a 43 GB file for 37 s of picture) is a broken
    /// encode until a person has looked: Worth a look, never Ready.
    static let absurdBitrateKbps = 1_000_000.0
    static let absurdBitrateLine = "Unusually large for its length — check it before archiving"
    static let absurdBitrateClass = AngelClassRule(
        .worthALook,
        when: [recommendedAtAll, .init(field: .averageKbps, op: .ge, value: .number(absurdBitrateKbps))],
        note: "A broken encode (over 1 Gbit/s) needs a look, not a promote",
        line: absurdBitrateLine)

    /// Rules v17 (DECISIONS 2026-11-30): a significant or broken file that
    /// passed the floors — the only copy, or no cleaner copy is connected
    /// and recommended — is "Worth a look", never "Ready" and never "Not
    /// now", whatever its grade ("the only copy, however flawed, is shown
    /// under Worth a look … never silently dropped"; Codex #411 F5): its
    /// issues are in its evidence, in words, with the fix where there is one.
    static let flawedIssues = ["significant", "broken"]
    static let flawedLine = "Flawed — read its issues before you archive it"
    static let flawedClass = AngelClassRule(
        .worthALook,
        when: [.init(field: .issues, op: .in, value: .strings(flawedIssues))],
        note: "A significant or broken file is worth a look, never Ready (DECISIONS 2026-11-30)",
        line: flawedLine)

    /// The Issues standard's two policy items are SAFETY items (DECISIONS
    /// 2026-11-30, "every path to the archive applies the same Issues
    /// standard"), kept the way the safety floors are kept — but a list may
    /// MOVE them: a policy.json whose `recommend.classes` leaves out
    /// `flawedClass`, or whose `recommend.copies.prefer` leaves out
    /// "fewestIssues", gets them back (the class first; the preference after
    /// "userKeeper", else first), and the load says so once (the returned
    /// notes). A list that already holds them is untouched. Pure.
    static func keepIssuesStandard(_ r: inout AngelRecommendRules) -> [String] {
        var notes: [String] = []
        // The rule is its class and its conditions; a note or line of the
        // person's own is still the rule (Codex #418 F8).
        if !r.classes.contains(where: { $0.assign == flawedClass.assign && sameMeaning($0.when, flawedClass.when) }) {
            r.classes.insert(flawedClass, at: 0)
            notes.append("recommend.classes leaves out the Issues rule (a significant or broken file is Worth a look, "
                         + "never Ready) — added first; it can be moved, not removed")
        }
        if !r.copies.prefer.contains(fewestIssues) {
            let at = r.copies.prefer.firstIndex(of: "userKeeper").map { $0 + 1 } ?? 0
            r.copies.prefer.insert(fewestIssues, at: at)
            notes.append("recommend.copies.prefer leaves out \"\(fewestIssues)\" (the cleaner copy of a recording wins) — "
                         + "added \(at == 0 ? "first" : "after \"userKeeper\""); it can be moved, not removed")
        }
        return notes
    }

    static let fewestIssues = "fewestIssues"

    /// Two condition lists say the same thing: the same conditions in any
    /// order, each list of names in any order, names in any case, trimmed,
    /// each once (Codex #419 F2, #420 F3: ["broken", " significant "] is the
    /// Issues rule too). Pure.
    static func sameMeaning(_ a: [AngelCondition], _ b: [AngelCondition]) -> Bool {
        a.map(conditionKey).sorted() == b.map(conditionKey).sorted()
    }

    static func conditionKey(_ c: AngelCondition) -> String {
        let value: String
        switch c.value {
        // As the condition compiler reads a list: trimmed, any case, each once (Codex #420 F3).
        case .strings(let names)?:
            value = Set(names.map { $0.trimmingCharacters(in: .whitespaces).lowercased() }).sorted().joined(separator: ",")
        case let other?: value = String(describing: other)
        case nil: value = ""
        }
        let any = (c.any ?? []).map(conditionKey).sorted().joined(separator: ";")
        return "\(c.field ?? "")|\(c.op ?? "")|\(value)|\(any)"
    }

    /// Rules v12 (§3.3): a file the ONE date rule places within the last
    /// year, with no camera or phone named in its tags (make or model — QA v12 #5), in a codec a
    /// digitizer or an editor writes (FFV1, ProRes, DV, MPEG-2, MJPEG) is
    /// almost always a tape converted THIS year — the 22 live files under
    /// "Converted_VHS_Tapes_2026" the Angel called Ready under 2026. It
    /// needs its date confirmed (one click), so: Needs a date, with the
    /// reason. A genuine 2026 ProRes export pays one click too — a year the
    /// person typed outranks everything.
    static let recentDigitizationCodecs = ["ffv1", "prores", "dvvideo", "mpeg2video", "mjpeg"]
    static let recentDigitizationLine =
        "Dated {year}, but it looks like a digitization of older footage — confirm when it was filmed"
    static let recentDigitizationClass = AngelClassRule(
        .needsDate,
        when: [recommendedByPersonOrAngel,
               .init(field: .hasUserDate, op: .eq, value: .bool(false)),
               .init(field: .yearsAgo, op: .le, value: .number(1)),
               .init(field: .hasCameraOrigin, op: .eq, value: .bool(false)),
               .init(field: .videoCodec, op: .in, value: .strings(recentDigitizationCodecs))],
        note: "Dated within the last year by a machine, no camera named, a digitizer's or editor's codec: confirm the year",
        line: recentDigitizationLine)
}

extension AngelRecommendRules {

    /// The unified rules (Rick 2026-09-22, decisions 2 and 3):
    ///   Ready        passes the Angel's floors AND (vouched: Important or
    ///                ★★+ or stage Ready/Master, OR grade A) AND dated to
    ///                at least a year;
    ///   Needs a date the same, undated;
    ///   Worth a look grade B, nobody vouched;
    ///   Not now      C / D;   Excluded — a floor (grade X) or an extra copy.
    /// One per recording (duplicate group, else name + length): the Keep
    /// copy, else the best-ranked.
    static let standard = AngelRecommendRules(
        useAngelFloors: true,
        exclude: [],   // the Extra copy rule is a floor now (QA on S3)
        vouch: AngelPolicyDefaults.vouch,
        date: AngelDateRule(minimum: "year"),
        classes: [
            // Rules v17: a flawed file is never Ready — first, so no later
            // rule can call it Ready or ask only for its date.
            AngelPolicyDefaults.flawedClass,
            // Rules v12: two truthfulness rules ahead of Ready.
            AngelPolicyDefaults.absurdBitrateClass,
            AngelPolicyDefaults.recentDigitizationClass,
            AngelClassRule(.ready, when: [AngelPolicyDefaults.recommendedByPersonOrAngel,
                                          .init(field: .dated, op: .eq, value: .bool(true))]),
            AngelClassRule(.needsDate, when: [AngelPolicyDefaults.recommendedByPersonOrAngel]),
            AngelClassRule(.worthALook, when: [.init(field: .grade, op: .eq, value: .string("B"))]),
        ],
        copies: AngelCopyRules(collapseBy: ["footageGroup", "duplicateGroup", "nameAndDuration"],
                               prefer: ["userKeeper", "fewestIssues", "footageOriginal", "best"],
                               classes: ["ready", "needsDate", "worthALook"],
                               noteCopies: true),
        order: "angelRank")
}
