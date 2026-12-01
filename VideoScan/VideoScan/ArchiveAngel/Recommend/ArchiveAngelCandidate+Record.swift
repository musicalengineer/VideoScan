// ArchiveAngelCandidate+Record.swift
// VideoRecord → ArchiveAngelCandidate projection (main actor; the record
// lives there) plus the pure name/date helpers the plan entries use.
// Play history is NOT read here — the job fills it off-main for the
// eligible records only (design §3.3).

import Foundation
import VideoScanCore

extension ArchiveAngelCandidate {

    /// Snapshot one record. `facts` = the scan-target facts for its
    /// volume (nil when the path is under no scan target); `readiness`
    /// = ArchiveReadiness.assess(record:); `archivedCopyExists` = the
    /// model already holds an archive copy of this content (or the
    /// record IS an archive copy, or is a VERSION of something archived —
    /// `VideoScanModel.isArchivedOrVersionOfArchived`, codex #1345).
    @MainActor
    init(record r: VideoRecord,
         facts: DuplicateKeeperPolicy.VolumeFacts?,
         readiness: ArchiveReadiness,
         archivedCopyExists: Bool,
         isOnMasterArchive: Bool,
         volumeName: String,
         volumeOnline: Bool) {
        var formatAtRisk = false
        if case .atRisk = readiness.format { formatAtRisk = true }
        var audioProblem: String?
        if case .verifiedProblem(let s) = readiness.audio { audioProblem = s }

        self.init(
            id: r.id,
            filename: r.filename,
            fullPath: r.fullPath,
            sizeBytes: r.sizeBytes,
            durationSeconds: r.durationSeconds,
            streamTypeRaw: r.streamTypeRaw,
            isPlayable: r.isPlayable,
            starRating: r.starRating,
            mediaDisposition: r.mediaDisposition,
            archiveStage: r.archiveStage,
            junkScore: r.junkScore,
            confirmedPeople: r.confirmedByUserPeople.map(\.name),
            detectedPeople: r.detectedPeople,
            suspectedPeople: r.suspectedPeople,
            hasUserNotes: Self.hasHumanNote(r.userNotes),
            tagCount: r.tags.count,
            hasCaptions: !r.sceneCaptions.isEmpty,
            hasOCRText: !r.ocrText.isEmpty,
            hasEmbeddedDate: r.embeddedCreationDate != nil,
            hasTapeOrClipName: !r.tapeName.isEmpty || !r.avidClipName.isEmpty,
            userDate: r.userDate,
            inferredRecordDate: r.inferredRecordDate,
            inferredDateConfidence: r.inferredDateConfidence,
            formatAtRisk: formatAtRisk,
            audioProblem: audioProblem,
            isPairedHalf: r.pairedWith != nil || r.pairGroupID != nil,
            hasArchivedDuplicate: archivedCopyExists,
            isOnlyCopy: r.duplicateGroupID == nil,
            volumeRole: facts?.role ?? .unassigned,
            volumeName: volumeName,
            volumeOnline: volumeOnline,
            isOnMasterArchive: isOnMasterArchive,
            useCount: 0,
            lastUsed: nil,
            videoCodec: r.videoCodec,
            duplicateGroupID: r.duplicateGroupID,
            contentKey: VideoScanModel.ledgerContentKey(for: r),
            deviceModel: r.originModel ?? "",
            captureDate: r.embeddedCreationDate,
            duplicateGroupCount: r.duplicateGroupCount,
            duplicateDisposition: r.duplicateDisposition,
            userDateConfidence: r.userDateConfidence,
            originMake: r.originMake,
            originEncoder: r.originEncoder,
            footageGroupID: r.footage?.groupID,
            footageRank: r.footage?.rank,
            footageConfidence: r.footage?.confidence,
            inferredDateRange: r.inferredDateRange,
            audioVerifyStatus: r.audioVerifyStatus)
    }

    /// The slice of a record the recommendation classifier reads — no
    /// keeper policy, no readiness, no volume probe (Consolidation S3a:
    /// the nudge's inputs, cheap enough for the Archive tab's memo over
    /// every not-yet-archived record). Scorer-only facts keep their
    /// neutral defaults; a record projected this way is never SCORED.
    @MainActor
    init(recommendationFactsOf r: VideoRecord) {
        self.init(
            id: r.id,
            filename: r.filename,
            fullPath: r.fullPath,
            sizeBytes: r.sizeBytes,
            durationSeconds: r.durationSeconds,
            streamTypeRaw: r.streamTypeRaw,
            isPlayable: r.isPlayable,
            starRating: r.starRating,
            mediaDisposition: r.mediaDisposition,
            archiveStage: r.archiveStage,
            junkScore: r.junkScore,
            userDate: r.userDate,
            inferredRecordDate: r.inferredRecordDate,
            inferredDateConfidence: r.inferredDateConfidence,
            videoCodec: r.videoCodec,
            duplicateGroupID: r.duplicateGroupID,
            deviceModel: r.originModel ?? "",
            captureDate: r.embeddedCreationDate,
            duplicateGroupCount: r.duplicateGroupCount,
            duplicateDisposition: r.duplicateDisposition,
            userDateConfidence: r.userDateConfidence,
            originMake: r.originMake,
            originEncoder: r.originEncoder,
            footageGroupID: r.footage?.groupID,
            footageRank: r.footage?.rank,
            footageConfidence: r.footage?.confidence,
            inferredDateRange: r.inferredDateRange)
    }

    /// The projection the job uses: keeper policy built ONCE by the
    /// caller (it snapshots every scan target), readiness computed here.
    /// `issues`: the store the Inspector reads (the MFO center's
    /// IssueRunStore); nil = the standing is `.unknown` — the old behaviour.
    @MainActor
    static func project(_ r: VideoRecord,
                        model: VideoScanModel,
                        policy: DuplicateKeeperPolicy,
                        bufferPrefix: String?? = nil,
                        issues: IssueRunStore? = nil) -> ArchiveAngelCandidate {
        let facts = policy.facts(forPath: r.fullPath)
        let readiness = ArchiveReadiness.assess(record: r)
        // codex #1345: the SAME predicate the to-do view negates. A
        // balance-audio/trim/transcode whose original is archived (via
        // derivedFrom, up to four hops; repairs exempt) is `archived` here
        // → hardFloor `.duplicateArchived` → never graded, badged or picked.
        // markDerivatives is only a filename heuristic and cannot see
        // provenance; this can.
        let archived = model.isArchivedOrVersionOfArchived(r)
        // `promoteWouldRefusePermanently` — NOT a path test. A promoted
        // original stays on its own volume and gains a LINKED copy, so
        // "is this path inside the archive?" answers no for every file
        // Rick has ever promoted, and the Angel proposed them all over
        // again (Rick 2026-09-16: clicking one said "already promoted").
        // Same function the promote engine refuses with; see
        // VideoScanModel.promoteRefusal.
        // The PROMOTED-ORIGINAL case only. A promoted original stays on
        // its own volume and gains a linked copy, so the path test alone
        // answered "no" for every file Rick has ever promoted and the
        // Angel proposed them again (2026-09-16).
        //
        // Deliberately NOT the full `promoteWouldRefusePermanently`: that
        // also covers archive copies and purged records, which hardFloor
        // already rejects further down as `.duplicateArchived` /
        // `.notActive`. Using it here re-labelled those rejections,
        // because `isOnMasterArchive` is tested FIRST (nightly 2026-09-17,
        // ArchiveAngelCandidateProjectionTests). Same files refused either
        // way — but the reason Rick reads should stay the true one.
        let onMaster = facts?.isMasterArchive == true
            || model.isInsideMasterArchive(path: r.fullPath)
            || model.masterArchiveCopy(of: r) != nil
        let name = r.volumeName.isEmpty ? VolumeReachability.displayLabel(forPath: r.fullPath) : r.volumeName
        // A scan-target fact answers reachability without touching the
        // disk; only pathless strays pay for a stat.
        let online = facts?.isReachable ?? VolumeReachability.isReachable(path: r.fullPath)
        var c = ArchiveAngelCandidate(record: r, facts: facts, readiness: readiness,
                                      archivedCopyExists: archived, isOnMasterArchive: onMaster,
                                      volumeName: name, volumeOnline: online)
        // Phase 1 attention memory: what the Angel already showed about
        // this file or any copy of its content.
        c.attention = model.archiveAngel.attention.summary(recordID: r.id, contentKey: c.contentKey)
        // Rules v12: a companion inside the Angel's own buffer is never
        // material (the `angelWorkingCopy` safety floor). One string prefix
        // test per record; the sweep standardizes the root ONCE per pass
        // and hands the prefix in (QA v12 #4: URL standardization per
        // record was 0.15 s per 100k on the main actor). A lone caller
        // (the job's few picks) pays for it here.
        let prefix = bufferPrefix ?? Self.bufferPrefix(model.archiveAngel.environment.bufferRoot)
        c.isAngelWorkingCopy = Self.isUnder(prefix: prefix, path: r.fullPath)
        // Rules v17: the ONE issues standing (ArchiveReadiness), O(1) — the
        // same list the Inspector shows for this record now.
        c.issues = ArchiveReadiness.issuesStanding(of: r, store: issues)
        c.contentDigest = CatalogCommit.digest(of: r)
        return c
    }

    /// The buffer root as a "…/" prefix, standardized; nil for an empty
    /// or "/" root (never treat the whole disk as the buffer).
    nonisolated static func bufferPrefix(_ bufferRoot: URL) -> String? {
        let root = bufferRoot.standardizedFileURL.path
        guard !root.isEmpty, root != "/" else { return nil }
        return root.hasSuffix("/") ? root : root + "/"
    }

    /// Is `path` the root or inside it? A string prefix test — O(|path|).
    nonisolated static func isUnder(prefix: String?, path: String) -> Bool {
        guard let prefix else { return false }
        return path.hasPrefix(prefix) || path + "/" == prefix
    }

    /// Is `path` inside the Angel's buffer root (the root itself or any
    /// descendant)? Pure — a prefix test on the standardized root.
    nonisolated static func isUnder(bufferRoot: URL, path: String) -> Bool {
        isUnder(prefix: bufferPrefix(bufferRoot), path: path)
    }
}

// MARK: - Human vs machine notes (pure)

extension ArchiveAngelCandidate {
    /// T10 H1 (night of 2026-09-10): 9,977 of 13,842 records carry text in
    /// `userNotes` that no person typed — ffprobe/ffmpeg stderr ("Unsupported
    /// codec with id…", "[aac @ 0x…] …", "Last message repeated…"), the
    /// Find-and-Tag recipe ("FindPerson(Donna) recipe-v1-native …: score …"),
    /// Promote's "copy at /Volumes/…" line. About ten records hold a real
    /// note ("Mark's first birthday, …"). Only those are a HUMAN mark: they
    /// earn the richness point and exempt a file from the machine floors.
    /// Exact writer signatures seen in the live catalog census (2026-09-10),
    /// nothing broader: "[1984] Dad and Donna at Thanksgiving" is a human
    /// note and must stay one (codex #1303). ffmpeg/ffprobe log lines are
    /// matched by their `[<component> @ 0x<address>]` header, not by a
    /// leading bracket.
    ///
    /// GH #176 (2026-09-11): the table moved to VideoScanCore.MachineNote
    /// (the one classifier — UserNotesMigration reads it too) and grew the
    /// SIGNED shape every machine writer now produces ("ffprobe: …",
    /// "recipe: …", "cleanup: …"). The names below stay as views onto it
    /// so this reader keeps working on the legacy (unsigned) catalog.
    nonisolated static var machineNotePrefixes: [String] {
        MachineNote.ffprobePhrases + MachineNote.scanPhrases
            + ["combined: ", "findperson(", "copy at /"]
            + MachineNote.Author.allCases.map { $0.rawValue + ": " }
    }
    nonisolated static var ffmpegLogHeader: String { MachineNote.ffmpegLogHeader }

    nonisolated static func isMachineNoteLine(_ line: String) -> Bool {
        MachineNote.isMachineLine(line)
    }

    /// Lines of `notes` a person could have written. Pure; table-tested.
    nonisolated static func humanNoteLines(_ notes: String) -> [String] {
        notes.split(whereSeparator: { $0.isNewline }).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !isMachineNoteLine($0) }
    }

    nonisolated static func hasHumanNote(_ notes: String) -> Bool { !humanNoteLines(notes).isEmpty }
}

// MARK: - Plan-entry helpers (pure)

enum ArchiveAngelNaming {

    /// T10 H3 (night of 2026-09-10): the stem an export was cut from, or nil
    /// when the name carries no derivative token. 300 catalog records carry
    /// one of these with the original's stem present: `.vs.edit`,
    /// `.vs.preserve`, `.vs.archive`, `_balanced`, `_preserve_balanced`,
    /// `_fixed`, `_trimmed`, `_reformatted`, `_cleaned`, `_restored`,
    /// `_corrections`, `_converted`, `_reencoded`, `_proxy`, `_copy`/` copy 2`,
    /// `_denoise…`, `_NV12`/`_NV12_2`, `_nyx3`, `_thm2`. Tokens are stripped
    /// from the END, repeatedly ("Clip 08_converted.vs.edit" → "Clip 08");
    /// "cape-1992-edit" is NOT a derivative — "edit" only counts after
    /// ".vs.". Pure, table-tested.
    nonisolated static func derivativeBaseStem(_ stem: String) -> String? {
        var current = stem
        var stripped = 0
        while let r = derivativeTokenRegex.firstMatch(in: current, range: NSRange(current.startIndex..., in: current)),
              let range = Range(r.range, in: current) {
            current = String(current[..<range.lowerBound])
            stripped += 1
        }
        let base = current.trimmingCharacters(in: .whitespaces)
        return stripped > 0 && !base.isEmpty ? base : nil
    }

    /// Compiled once — `String.range(of:options:.regularExpression)` compiles
    /// per call, which made a 100k-candidate pass cost over a second.
    /// (≈ a C++ function-local `static const std::regex`.)
    nonisolated static let derivativeTokenRegex = try! NSRegularExpression(
        pattern: #"(\.vs\.(edit|preserve|archive)(_balanced)?|[_-](balanced|preserve_balanced|fixed|trimmed|reformatted|cleaned|restored|corrections|converted|reencoded|proxy|copy)|_denoise[A-Za-z0-9]*|_nv12(_\d+)?|_nyx\d*|_thm\d*| copy( \d+)?)$"#,
        options: [.caseInsensitive])

    /// "1992-07-xx" → "1992-07"; "1992-xx-xx" → "1992"; "xxxx-xx-xx" → nil;
    /// "1992-07-15" → "1992-07-15".
    nonisolated static func proposedDate(fromFilenamePrefix prefix: String) -> String? {
        var parts = prefix.split(separator: "-").map(String.init)
        while let last = parts.last, last.allSatisfy({ $0 == "x" }) { parts.removeLast() }
        guard !parts.isEmpty else { return nil }
        return parts.joined(separator: "-")
    }

    /// The archive filename the existing Promote naming rule would give
    /// this record today, with the advisor's title when the stem is a
    /// camera counter. Pure over the facts.
    nonisolated static func proposedName(facts: ArchivePathResolver.RecordFacts,
                                         people: [String], tags: [String]) -> String {
        let stem = (facts.filename as NSString).deletingPathExtension
        let title = ArchiveNameAdvisor.isGenericStem(stem)
            ? ArchiveNameAdvisor.suggestedTitle(people: people, tags: tags)
            : nil
        return (ArchivePathResolver.baseRelativePath(facts: facts, title: title) as NSString).lastPathComponent
    }
}
