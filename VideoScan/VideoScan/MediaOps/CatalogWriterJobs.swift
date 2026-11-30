// CatalogWriterJobs.swift
// Which Media File Operations WRITE the catalog while they run (GH #350,
// QA r1). Two readers wait for them: the viewer-snapshot publisher (no
// 240 MB seal + integrity check every 2 min for the length of a run) and
// the Catalog folder Table's paint clock (job churn repaints at most once
// per 10 s). A job that only reads, or writes one derivative at the very
// end, is not a writer; a PAUSED job writes nothing, so it does not count.
//
// TWO explicit lists, one per answer, so a new kind cannot slip in
// unclassified: CatalogWriterJobsTests pins that together they are exactly
// `MediaFileOperationKind.all`, with no kind in both. When in doubt a kind
// is a writer — the cost of a wrong "writer" is a slower repaint and a
// later viewer copy; the cost of a wrong "not a writer" is the #350 churn.
//
// (For Rick: two `static let` sets ≈ two constexpr lookup tables; the
// check is one hash lookup, no switch.)

import Foundation

extension MediaFileOperationKind {

    /// Kinds whose jobs commit catalog rows as they go (checkpoint saves,
    /// per-file stamps, verdicts, removals, imports).
    static let catalogWriters: Set<MediaFileOperationKind> = [
        .analyze, .verifyAudio, .verifyVideo, .checkMedia, .repair, .findPerson, .promote,
        .verifyArchive, .archiveAngel, .deleteDuplicates, .pruneCopies, .findSimilarFootage,
        .bindFixity, .lockArchive, .fingerprintBackfill, .showAgain, .checkCopies, .fillFullHashes,
        .cleanupTrash, .fingerprintSound, .auditCatalog, .verifyCatalog, .validateCatalog,
        .estimateProvenance, .remeasureSoundLevels,
    ]

    /// Kinds that read media, or add one derivative when they finish.
    /// `.findMaster` (2026-10-26) writes nothing at all: it reads the
    /// fingerprint sidecar read-only and logs its answers. `.indexFrames`
    /// (2026-11-07) writes only its own cache folder (FrameIndexJob).
    /// `.findMovedCopies` (2026-11-25, #339) writes nothing: it hands its
    /// proven pairs to the held-back store; the carry is a separate commit.
    /// `.checkAVSync` (2026-11-27) reads two files and writes nothing to the
    /// catalog: its results live in AVSyncResultStore (session memory) and
    /// videoscan.log until a table for them is approved.
    /// `.checkIssues` (2026-11-30; it replaced `.gradeSound`) reads one
    /// file's header and sound and writes nothing to the catalog: its runs
    /// live in IssueRunStore (session memory) and videoscan.log until the
    /// issue_runs table is built.
    static let notCatalogWriters: Set<MediaFileOperationKind> = [
        .combine, .compare, .extract, .ripFrames, .reformat, .transcode, .cleanup, .trim,
        .balanceAudio, .rebuildAudio, .compareFootage, .findMaster, .indexFrames, .findMovedCopies,
        .checkAVSync, .checkIssues,
    ]

    var writesCatalog: Bool { Self.catalogWriters.contains(self) }
}

extension MediaFileOperationsCenter {

    /// The first live, unpaused catalog-writing job's title; nil when none
    /// runs. O(jobs). Read by CatalogWriteActivity's two callers.
    var runningCatalogWriterTitle: String? {
        Self.catalogWriterTitle(in: jobs)
    }

    /// The rule, over any job list (tests hand in fakes).
    static func catalogWriterTitle(in jobs: [any MediaFileOperationJob]) -> String? {
        jobs.first { $0.state.isActive && !$0.isQuiescentForQuit && !$0.isPaused && $0.kind.writesCatalog }?.title
    }
}
