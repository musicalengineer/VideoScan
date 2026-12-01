// ArchiveAngelScorer+Rules.swift
// The scorer's rule interpreter (Consolidation S3b): what each built-in
// floor and signal KIND does. WHICH of them run, in what order, and any
// rule Rick adds, come from the recommendation policy's `floors` /
// `signals` arrays (AngelPolicyDefaults, policy.json); the numbers from its
// `weights`, the lookups from its `tables`. Split out of
// ArchiveAngelScorer.swift so each file stays readable.
//
// (For Rick: a switch over the rule's tag — the "virtual dispatch" of the
// rule table — with the thresholds passed in, never read from globals.)

import Foundation
import VideoScanCore

extension ArchiveAngelScorer {

    // MARK: Floors

    /// The first enabled floor that rejects `c`, in the policy's order
    /// (the order = the reason the user should hear first), with the rule
    /// itself so a policy rule's own words can be shown. A `starExempt`
    /// floor passes any starred file (machine evidence yields to a
    /// person's star); `when` narrows any floor to the files it names.
    static func floorHit(_ c: ArchiveAngelCandidate, policy p: AngelRecommendationPolicy,
                         now: Date = Date()) -> (rejection: ArchiveAngelRejection, rule: AngelRule)? {
        // Read the rules in place (a `for rule in` loop copies each rule —
        // its strings and arrays — per record: most of the interpreter's
        // cost at 100k). ≈ iterating a const std::vector by reference.
        // The weights and tables are hoisted once per record; each floor
        // gets only what it reads (no rule or policy copy per floor).
        // One context per record, shared by every floor's `when` (it only
        // caches the date resolution, which is per candidate anyway).
        var ctx = AngelEvalContext(now: now)
        // Through the element POINTER: `buffer[i].field` returns a copy of
        // the whole rule (strings, arrays) in an unoptimized build; a
        // pointer subscript is an in-place address (≈ `const Rule&`).
        return p.floors.withUnsafeBufferPointer { buffer -> (rejection: ArchiveAngelRejection, rule: AngelRule)? in
            guard let floors = buffer.baseAddress else { return nil }
            for i in 0..<buffer.count {
                guard floors[i].enabled, let kind = floors[i].resolvedKind else { continue }
                if floors[i].starExempt && c.starRating > 0 { continue }
                if !floors[i].when.isEmpty {
                    guard AngelCondition.all(floors[i].when, c, &ctx) else { continue }
                    if kind == .match {
                        let reason = floors[i].rejection.flatMap(ArchiveAngelRejection.named) ?? .policyRule
                        return (reason, floors[i])
                    }
                }
                if let rejection = floorFires(kind, c, policy: p, now: now) { return (rejection, floors[i]) }
            }
            return nil
        }
    }

    /// The SAFETY pass (codex #1643 A2): the first of the CANONICAL safety
    /// floors (AngelPolicyDefaults.safetyFloors — not the policy's copy,
    /// so no rule set can reorder or reach them) that fires on `c`, or nil.
    /// Its own pass, independent of the optional floors: `floorHit` reports
    /// the first floor in POLICY order (the reason a person should hear —
    /// "Too short" outlives a drive being unplugged), and a record with an
    /// optional floor recorded first used to hide an offline volume from a
    /// classifier told to ignore the Angel's floors. Five cheap checks per
    /// record; none reads a weight or table.
    static func safetyHit(_ c: ArchiveAngelCandidate, now: Date = Date()) -> ArchiveAngelRejection? {
        var ctx = AngelEvalContext(now: now)
        let policy = AngelRecommendationPolicy.builtIn
        return AngelPolicyDefaults.safetyFloors.withUnsafeBufferPointer { buffer -> ArchiveAngelRejection? in
            guard let floors = buffer.baseAddress else { return nil }
            for i in 0..<buffer.count {
                guard let kind = floors[i].resolvedKind else { continue }
                if kind == .match {
                    guard !floors[i].when.isEmpty, AngelCondition.all(floors[i].when, c, &ctx) else { continue }
                    return floors[i].rejection.flatMap(ArchiveAngelRejection.named) ?? .policyRule
                }
                if let rejection = floorFires(kind, c, policy: policy, now: now) { return rejection }
            }
            return nil
        }
    }

    /// One built-in floor's verdict on `c` (nil = passes); thresholds come
    /// from `weights` and `tables`. A `match` floor is decided by its `when`
    /// in `floorHit` (never here — an empty `when` matches nothing).
    /// Each family of floors asks one kind of question, so each has its own
    /// interpreter below: the file's own media, where it lives (the safety
    /// floors), whether it is original material, and what a person, the
    /// machine or the attention memory has already said about it.
    static func floorFires(_ kind: AngelRuleKind, _ c: ArchiveAngelCandidate,
                           policy p: AngelRecommendationPolicy, now: Date) -> ArchiveAngelRejection? {
        switch kind {
        case .match:
            return nil
        case .notVideo, .notPlayable, .pairedHalf, .noSound:
            return mediaFloorFires(kind, c)
        case .onMasterArchive, .angelWorkingCopy, .archivedCopy, .volumeOffline:
            return custodyFloorFires(kind, c)
        case .livePhotoMotion, .recentPhoneClip, .appCache, .derivativeOfOriginal, .tooShort, .proxyStream:
            return materialFloorFires(kind, c, policy: p, now: now)
        case .markedJunk, .suspectedJunk, .junkScore, .resting:
            return judgementFloorFires(kind, c, weights: p.weights, now: now)
        case .cleanerCopy:
            return cleanerCopyFloorFires(c)   // rules v17 (ArchiveAngelScorer+Issues.swift)
        default:
            return nil   // a signal kind in the floors list — validation refuses it
        }
    }

    /// The floors about where the file lives and whether the archive
    /// already holds it: on the Master Archive, inside the Angel's own
    /// buffer, a copy (or the footage's original) already archived, on a
    /// drive that is not connected. Pure.
    static func custodyFloorFires(_ kind: AngelRuleKind, _ c: ArchiveAngelCandidate) -> ArchiveAngelRejection? {
        switch kind {
        case .onMasterArchive:
            return c.isOnMasterArchive ? .alreadyArchived : nil
        case .angelWorkingCopy:
            // Rules v12: the Angel's own buffer is never material.
            return c.isAngelWorkingCopy ? .angelWorkingCopy : nil
        case .archivedCopy:
            // Rules v12: a footage group whose likely original is archived
            // is done. A byte copy in the archive keeps its own reason; a
            // re-encode or export says what is true — the ORIGINAL of this
            // footage is archived (QA v12 #6).
            if c.hasArchivedDuplicate { return .duplicateArchived }
            return c.archivedFootageOriginal ? .footageOriginalArchived : nil
        case .volumeOffline:
            return c.volumeOnline ? nil : .volumeOffline
        default:
            return nil
        }
    }

    /// The floors that ask "is this original family material, or a piece
    /// or by-product of something else?" — a Live Photo's motion half, a
    /// recent phone clip, an app's cache or render file, a derivative
    /// export, a clip too short to be more than a piece, a proxy-rate
    /// stream. Thresholds and switches from the policy's `weights` /
    /// `tables`. Pure over `now`.
    static func materialFloorFires(_ kind: AngelRuleKind, _ c: ArchiveAngelCandidate,
                                   policy p: AngelRecommendationPolicy, now: Date) -> ArchiveAngelRejection? {
        switch kind {
        case .livePhotoMotion:
            // Rick 2026-09-21. Ahead of `.tooShort` so a 3 s Live Photo
            // half is counted as what it is, not as a short clip.
            return p.weights.excludeLivePhotoMotion && c.isLivePhotoMotion ? .livePhotoMotion : nil
        case .recentPhoneClip:
            guard p.weights.excludeRecentPhoneClips, c.isPhoneClip,
                  Self.isRecent(captureDate: c.captureDate, years: p.weights.recentPhoneClipYears, now: now) else { return nil }
            return .recentPhoneClip
        case .appCache:
            return Self.looksLikeAppCache(filename: c.filename, fullPath: c.fullPath, tables: p.tables) ? .appCache : nil
        case .derivativeOfOriginal:
            return c.derivativeOfOriginal != nil ? .derivativeOfOriginal : nil
        case .tooShort:
            return c.durationSeconds < p.weights.minimumDurationSeconds ? .tooShort : nil
        case .proxyStream:
            guard c.durationSeconds > 0, c.sizeBytes > 0,
                  Double(c.sizeBytes) * 8 / c.durationSeconds / 1000 < p.weights.minimumAverageKilobitsPerSecond else { return nil }
            return .proxyStream
        default:
            return nil
        }
    }

    /// The floors that carry a verdict already given: a person marked it
    /// junk, the machine suspects junk (by disposition or by score), or the
    /// person has passed on it often enough that it is resting. Pure over
    /// `now`.
    static func judgementFloorFires(_ kind: AngelRuleKind, _ c: ArchiveAngelCandidate,
                                    weights w: ArchiveAngelWeights, now: Date) -> ArchiveAngelRejection? {
        switch kind {
        case .markedJunk:
            return c.mediaDisposition == .confirmedJunk ? .junk : nil
        case .suspectedJunk:
            return c.mediaDisposition == .suspectedJunk ? .suspectedJunk : nil
        case .junkScore:
            return c.junkScore >= w.junkFloor ? .suspectedJunk : nil
        case .resting:
            return c.attention.restingUntil(now: now, weights: w) != nil ? .resting : nil
        default:
            return nil
        }
    }

    /// The floors about the file's own media — is it a video, can it be
    /// played, is it half of an A/V pair, does it have usable sound (rules
    /// v15 `noSound`: ArchiveReadiness.lacksUsableSound). Pure.
    static func mediaFloorFires(_ kind: AngelRuleKind, _ c: ArchiveAngelCandidate) -> ArchiveAngelRejection? {
        switch kind {
        case .notVideo:
            let video = c.streamTypeRaw == StreamType.videoAndAudio.rawValue
                || c.streamTypeRaw == StreamType.videoOnly.rawValue
            return video ? nil : .notVideo
        case .notPlayable:
            let playable = c.isPlayable.lowercased()
            return playable.hasPrefix("no") || playable.contains("unsupported") ? .notPlayable : nil
        case .pairedHalf:
            return c.isPairedHalf ? .pairedHalf : nil
        case .noSound:
            let lacks = ArchiveReadiness.lacksUsableSound(streamTypeRaw: c.streamTypeRaw,
                                                          audioVerifyStatus: c.audioVerifyStatus,
                                                          audioVerifyNote: c.audioProblem ?? "")
            return lacks ? .noSound : nil
        default:
            return nil
        }
    }

    // MARK: Signals

    /// The lines that say a fact about the file's own media in words, for
    /// 0 points (never a grade): its one-sided sound, and — rules v17 — its
    /// issues (ArchiveAngelScorer+Issues.swift). Pure.
    static func mediaFactLine(_ kind: AngelRuleKind, _ c: ArchiveAngelCandidate) -> ArchiveAngelEvidence? {
        kind == .issues ? issuesLine(c) : audioProblemLine(c)
    }

    /// "Audio: … — will balance", said only of what Prepare actually
    /// balances: sound on one side. Mono, surround and two live tracks are
    /// facts, not problems (Rick 2026-11-16), and a silent or damaged track
    /// is the noSound floor's business. Pure.
    static func audioProblemLine(_ c: ArchiveAngelCandidate) -> ArchiveAngelEvidence? {
        guard let problem = c.audioProblem,
              case .unbalanced = ArchiveReadiness.soundStanding(audio: .verifiedProblem(problem),
                                                                audioVerifyStatus: c.audioVerifyStatus) else { return nil }
        return .init(points: 0, line: "Audio: \(problem) — will balance")
    }

    /// One signal's evidence line, or nil when it has nothing to say.
    /// The built-in kinds read their numbers from `weights`; `match` adds
    /// the rule's own points and line. The cap and fatigue act on `lines`
    /// (the total so far), so they belong at the end of the list.
    static func signal(_ kind: AngelRuleKind, rule: AngelRule, _ c: ArchiveAngelCandidate,
                       lines: [ArchiveAngelEvidence], policy p: AngelRecommendationPolicy,
                       now: Date) -> ArchiveAngelEvidence? {
        let w = p.weights
        switch kind {
        case .match:
            return .init(points: rule.points, line: rule.displayLine)
        case .stars:
            switch c.starRating {
            case 3...: return .init(points: w.threeStars, line: "You rated it best (★★★)")
            case 2:    return .init(points: w.twoStars, line: "You rated it better (★★)")
            case 1:    return .init(points: w.oneStar, line: "You rated it good (★)")
            default:   return nil
            }
        case .confirmedPeople:
            guard !c.confirmedPeople.isEmpty else { return nil }
            let pts = min(w.confirmedPersonCap, Self.product(w.confirmedPersonEach, c.confirmedPeople.count))
            return .init(points: pts, line: c.confirmedPeople.joined(separator: ", ") + " (confirmed)")
        case .machinePeople:
            var seen = Set<String>()
            let machineOnly = (c.detectedPeople + c.suspectedPeople).filter {
                !c.confirmedPeople.contains($0) && seen.insert($0).inserted
            }
            guard !machineOnly.isEmpty else { return nil }
            let pts = min(w.machinePersonCap, Self.product(w.machinePersonEach, machineOnly.count))
            return .init(points: pts, line: "Looks like " + machineOnly.joined(separator: ", ") + " (machine)")
        case .playHistory:
            return playHistoryLine(c, weights: w, now: now)
        case .richness:
            let richness = Self.richnessItems(c)
            guard !richness.isEmpty else { return nil }
            return .init(points: min(w.richnessCap, Self.product(w.richnessEach, richness.count)),
                         line: "Has " + richness.joined(separator: ", "))
        case .date:
            return dateLine(c, weights: w)
        case .duration:
            guard let (pts, tier) = Self.durationTier(c.durationSeconds, weights: w) else { return nil }
            return .init(points: pts, line: "Runs \(Self.durationText(c.durationSeconds)) — \(tier)")
        case .formatAtRisk:
            return c.formatAtRisk ? .init(points: w.formatAtRisk, line: "At-risk format — archive sooner") : nil
        case .onlyCopy:
            return c.isOnlyCopy ? .init(points: w.onlyCopy, line: "This is the only copy") : nil
        case .unassignedVolume:
            return c.volumeRole == .unassigned
                ? .init(points: w.riskyVolume, line: "Lives on \(c.volumeName) (no role assigned)") : nil
        case .audioProblem, .issues:
            return mediaFactLine(kind, c)
        case .backlogBonus:
            return backlogBonusLine(c, coverage: p.coverage)
        case .downloadCap:
            return downloadCapLine(c, lines: lines, policy: p)
        case .fatigue:
            // Attention memory (Phase 1): fatigue last, as a negative line
            // over everything above it, so the score stays the sum of its
            // printed reasons. Novelty is deliberately NOT points — being
            // new earns a reserved slot (`withFreshSlots`), not a grade.
            return fatigueLine(c, lines: lines, weights: w, now: now)
        default:
            return nil   // a floor kind in the signals list — validation refuses it
        }
    }

    static func playHistoryLine(_ c: ArchiveAngelCandidate, weights w: ArchiveAngelWeights,
                                now: Date) -> ArchiveAngelEvidence? {
        guard c.useCount > 0 else { return nil }
        var pts = min(w.playHistoryCap,
                      Self.clampedInt((w.playHistoryPerDoubling * log2(1.0 + Double(c.useCount))).rounded()))
        var line = c.useCount == 1 ? "Played once" : "Played \(c.useCount) times"
        if let last = c.lastUsed {
            line += ", last on " + Self.dayFormatter.string(from: last)
            if now.timeIntervalSince(last) < w.playedRecentlyDays * 86_400 { pts = Self.sum(pts, w.playedRecentlyBonus) }
        }
        return .init(points: pts, line: line)
    }

    /// Rules v13 coverage: `backlogBonusMax × (unarchived ÷ (unarchived +
    /// archived))` for the file's year, when the year holds at least
    /// `backlogMinimumUnarchived` videos still to archive. The 9/25 live
    /// table — 2010: 156 to archive / 27 archived → 17 points; 2011: 77 / 7
    /// → 18; 2023: 70 / 2 → 19; a year with 40 of each → 10. The numbers
    /// come from the sweep's ONE pre-pass (ArchiveAngelEvent.applyCoverage,
    /// written onto the candidate); a candidate projected without it
    /// (0 / 0) earns nothing — never a lookup here. Pure.
    static func backlogBonusLine(_ c: ArchiveAngelCandidate, coverage: AngelCoverageRules) -> ArchiveAngelEvidence? {
        guard coverage.backlogBonusMax > 0, c.yearUnarchived > 0,
              c.yearUnarchived >= coverage.backlogMinimumUnarchived, let year = c.eventYear else { return nil }
        let total = Double(c.yearUnarchived + c.yearArchived)
        let share = Double(c.yearUnarchived) / total
        let points = Self.clampedInt((Double(coverage.backlogBonusMax) * share).rounded())
        guard points > 0 else { return nil }
        return .init(points: points, line: "Fills a gap — \(year) has \(c.yearUnarchived) videos still to archive and "
                     + (c.yearArchived == 1 ? "1 archived" : "\(c.yearArchived) archived"))
    }

    static func dateLine(_ c: ArchiveAngelCandidate, weights w: ArchiveAngelWeights) -> ArchiveAngelEvidence? {
        if let userDate = c.userDate, !userDate.isEmpty {
            return .init(points: w.dateKnown, line: "Dated \(userDate) (yours)")
        }
        if let d = c.inferredRecordDate {
            let conf = c.inferredDateConfidence ?? 0
            if conf >= w.dateConfidenceKnown {
                return .init(points: w.dateKnown, line: "Dated " + Self.dayFormatter.string(from: d)
                             + String(format: " (consensus %.2f)", conf))
            }
            return .init(points: w.dateLowConfidence, line: "Date uncertain — "
                         + Self.dayFormatter.string(from: d) + String(format: " (%.2f)", conf))
        }
        return c.hasEmbeddedDate ? .init(points: w.dateKnown, line: "Dated by the camera") : nil
    }
}
