// AudioFingerprintVideoOnlyProofReviewTests.swift
// Reviewer's tests for fix/569-video-only-proof (GH #569, review 2026-12-08).
//
//   RED   R1  VideoScanModel+RelatedEvidence.swift:104 — Compare still shows
//             "No sound track" (and draws an all-quiet strip) from the scan's
//             video-only flag alone, with no stamp and no proof. DECISIONS
//             2026-12-07: "a scanned 'video-only' header is a hint, never
//             proof of no sound". A row whose pre-rule-5 stamp is correctly
//             "not checked" becomes "No sound track" the moment it has NO
//             stamp at all, or one made from a file of another size.
//   RED   R2  AudioFingerprintBackfillJob.swift:487 — a healthy picture-only
//             MKV (the format the proof cannot walk) is listed as "ffmpeg
//             could not decode it". Nothing failed to decode: the file has no
//             sound stream and the proof could not say so. MediaStreamPresence's
//             own reason is dropped at AudioPCMDecoder.swift:271.
//   GUARD G1  production shape (rule 8: catalog writer + relaunch): a stored
//             pre-rule-5 "no sound" print survives three unsettled re-reads
//             and a tool fault, byte for byte, in catalog.sqlite; the tries are
//             counted there and capped; a tool fault is not a try.
//   GUARD G2  production shape: the proven re-read supersedes the old print in
//             catalog.sqlite and ends the tries.
// The branch's own old-stamp tests use rows with only a sampled "v1:" hash,
// which never get a try and never reach catalog.sqlite — so neither the cap
// nor the stored print was exercised.

import Foundation
import Testing
@testable import VideoScan
import VideoScanCore

@Suite("Review #569 — a scanned video-only flag is never shown as a no-sound fact")
@MainActor
struct AudioFingerprintVideoOnlyProofReviewRedTests {

    private static func videoOnlyRow(stamp: AudioFingerprintStamp?) -> VideoRecord {
        let r = VideoRecord()
        r.fullPath = "/Volumes/Projects/tapes/picture.mkv"; r.filename = "picture.mkv"
        r.sizeBytes = 100
        r.durationSeconds = 3
        r.streamTypeRaw = StreamType.videoOnly.rawValue
        r.audioCodec = ""
        r.audioFingerprint = stamp
        return r
    }

    private static func noSound(version: Int, sizeBytes: Int64 = 100) -> AudioFingerprintStamp {
        AudioFingerprintStamp(engineVersion: version, contentDigest: "sha256:" + String(repeating: "a", count: 64),
                              sizeBytes: sizeBytes, outcome: .noAudio, analyzedSeconds: 0, complete: true, landmarks: 0, bytes: 0)
    }

    /// Pins VideoScanModel+RelatedEvidence.swift:104.
    @Test("RED R1: Compare's strip says nothing about sound for a video-only row with no proven stamp")
    func scannedVideoOnlyFlagAloneIsNotShownAsNoSoundTrack() {
        // The control: an old stamp is "not checked" (green on the branch).
        let old = VideoScanModel.stampStrip(Self.videoOnlyRow(stamp: Self.noSound(version: 4)))
        #expect(old.words == nil && old.active == nil, "a pre-rule-5 'no sound' stamp is not proof")
        // The same row with LESS evidence must not say MORE.
        let unstamped = VideoScanModel.stampStrip(Self.videoOnlyRow(stamp: nil))
        #expect(unstamped.words == nil, "the scan's video-only flag alone is shown as '\(unstamped.words ?? "")'")
        #expect(unstamped.active == nil, "and drawn as measured quiet")
        // A proven stamp made from a file of another size is about other bytes.
        let otherBytes = VideoScanModel.stampStrip(Self.videoOnlyRow(stamp: Self.noSound(version: 5, sizeBytes: 99)))
        #expect(otherBytes.words == nil, "a stale stamp falls back to the header's opinion: '\(otherBytes.words ?? "")'")
    }

    /// Pins AudioFingerprintBackfillJob.swift:487 (and AudioPCMDecoder.swift:271).
    @Test("RED R2: a healthy picture-only MKV is 'could not prove', never 'ffmpeg could not decode it'", .timeLimit(.minutes(1)))
    func healthyVideoOnlyMatroskaIsNotCalledADecodeFailure() async throws {
        try #require(CleanupTestMedia.toolsAvailable)
        let dir = try CleanupTestMedia.makeScratchDir("afb569_review_words")
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = VideoScanModel(logDirectory: dir.appendingPathComponent("logs", isDirectory: true))
        model.catalogStore = CatalogStore(directory: dir.appendingPathComponent("catalog", isDirectory: true))
        let mkv = dir.appendingPathComponent("test_afb569_review_picture.mkv").path
        try CleanupTestMedia.runFFmpeg(["-f", "lavfi", "-i", "testsrc=duration=3:size=160x120:rate=25", "-an", "-c:v", "ffv1"], output: mkv)
        let r = VideoRecord()
        r.fullPath = mkv; r.filename = (mkv as NSString).lastPathComponent; r.directory = dir.path
        r.sizeBytes = (try FileManager.default.attributesOfItem(atPath: mkv)[.size] as? NSNumber)?.int64Value ?? 0
        r.contentHash = "v1:" + r.filename
        r.durationSeconds = 3
        r.streamTypeRaw = StreamType.videoOnly.rawValue
        model.records.append(r)

        let job = AudioFingerprintBackfillJob(model: model)
        job.volumeOnline = { _ in true }
        job.tickMilliseconds = 20
        job.ffmpegPath = ToolLocator.ffmpegPath
        job.ffprobePath = ToolLocator.ffprobePath
        job.start()
        await job.task?.value

        let detail = try #require(job.problems.first { $0.path == mkv }?.detail)
        #expect(r.audioFingerprint == nil, "never a stamp")
        #expect(!detail.contains("could not decode"), Comment(rawValue: "a file with no sound to decode is reported as: \(detail)"))
        #expect(detail.contains("could not prove there is no sound ("), Comment(rawValue: "the proof's reason is carried: \(detail)"))
    }
}

@Suite("Review #569 — a stored pre-rule-5 'no sound' print across re-reads and relaunches", .serialized)
@MainActor
struct AudioFingerprintOldNoSoundStoredTests {

    /// A committed video-only row with a full SHA-256 and a v4 "no sound"
    /// print already in catalog.sqlite (what the old shortcut left behind).
    private static func storedOldNoSound(_ scene: CutoverScene, label: String) throws -> (id: UUID, digest: String, stamp: AudioFingerprintStamp) {
        let (r, digest) = try AttemptScene.soundFile(scene, label: label)
        r.streamTypeRaw = StreamType.videoOnly.rawValue
        r.audioCodec = ""
        let stamp = AudioFingerprintStamp(computedAt: Date(timeIntervalSince1970: 1_760_000_000), engineVersion: 4,
                                          contentDigest: "sha256:" + digest, sizeBytes: r.sizeBytes, outcome: .noAudio,
                                          analyzedSeconds: 0, complete: true, landmarks: 0, bytes: 0)
        r.audioFingerprint = stamp
        try #require(scene.model.saveCatalogNow(), "fixture: the old print is in catalog.sqlite")
        try #require(try AttemptScene.count(scene, "SELECT engine_version FROM sound_prints WHERE digest = '\(digest)'") == 4)
        return (r.id, digest, stamp)
    }

    private static func row(_ scene: CutoverScene, _ id: UUID) throws -> VideoRecord {
        try #require(scene.model.records.first { $0.id == id })
    }

    @Test("GUARD G1: three unsettled re-reads and a tool fault leave the stored v4 print untouched; the tries are capped at 3; a tool fault is not a try")
    func unsettledReReadsKeepTheStoredPrintAndAreCapped() async throws {
        let scene = try CutoverScene.make("afb569_review_unsettled"); defer { scene.cleanup() }
        try await scene.launchOnSQLite()
        let (id, digest, stamp) = try Self.storedOldNoSound(scene, label: "old569a")

        // A tool fault first: ffprobe could not be asked.
        try await scene.relaunch()
        #expect(AttemptScene.planned(scene.model).contains(id), "a pre-rule-5 'no sound' print is read again")
        let fault = await AttemptScene.run(scene.model, pass: { _ in
            throw AudioPCMDecoder.Failure.streamListUnavailable(reason: "ffprobe is not installed")
        })
        #expect(fault.totals[.failed] == 1 && fault.totals[.noAudio] == 0, Comment(rawValue: fault.totals.line))
        #expect(try Self.row(scene, id).audioFingerprintAttempt == nil, "a tool fault is not the file's try")
        #expect(try Self.row(scene, id).audioFingerprint == stamp)

        for run in 1...3 {
            try await scene.relaunch()
            let r = try Self.row(scene, id)
            #expect(AttemptScene.planned(scene.model).contains(id), "run \(run): still to try")
            #expect(r.audioFingerprint?.engineVersion == 4, "run \(run): the old print came back from the store")
            #expect(r.audioFingerprint?.hearing == .notEvidence, "run \(run): still 'not checked'")
            let job = await AttemptScene.run(scene.model, pass: { _ in throw AudioPCMDecoder.Failure.decodedNothing })
            #expect(job.totals[.failed] == 1 && job.totals[.noAudio] == 0, "run \(run): \(job.totals.line)")
            #expect(try AttemptScene.count(scene, "SELECT attempts FROM sound_attempts WHERE digest = '\(digest)'") == run,
                    "run \(run): the try is counted beside the old print")
        }
        try await scene.relaunch()
        let last = try Self.row(scene, id)
        #expect(!AttemptScene.planned(scene.model).contains(id), "after 3 tries it is not read a fourth time")
        #expect(scene.model.audioFingerprintBackfillPlan().gaveUpFailed == 1)
        #expect(last.audioFingerprint?.engineVersion == 4 && last.audioFingerprint?.outcome == .noAudio, "the old print is never deleted")
        #expect(last.audioFingerprint?.hearing == .notEvidence, "and never becomes proof by giving up")
        #expect(try AttemptScene.count(scene, "SELECT count(*) FROM sound_prints WHERE digest = '\(digest)' AND engine_version = 4 AND computed_at = 1760000000") == 1)
    }

    @Test("GUARD G2: the proven re-read supersedes the stored v4 print with a rule-5 one and ends the tries")
    func provenReReadSupersedesTheStoredPrint() async throws {
        let scene = try CutoverScene.make("afb569_review_proven"); defer { scene.cleanup() }
        try await scene.launchOnSQLite()
        let (id, digest, _) = try Self.storedOldNoSound(scene, label: "old569b")
        try await scene.relaunch()
        await AttemptScene.run(scene.model, pass: { _ in throw AudioPCMDecoder.Failure.decodedNothing })
        try await scene.relaunch()
        let job = await AttemptScene.run(scene.model, pass: { _ in throw AudioPCMDecoder.Failure.noAudioStream })
        #expect(job.totals[.noAudio] == 1, Comment(rawValue: job.totals.line))
        try await scene.relaunch()
        let r = try Self.row(scene, id)
        #expect(r.audioFingerprint?.engineVersion == AudioFingerprintStamp.currentEngineVersion)
        #expect(r.audioFingerprint?.hearing == .noAudioTrack)
        #expect(r.audioFingerprintAttempt == nil)
        #expect(!AttemptScene.planned(scene.model).contains(id))
        #expect(try AttemptScene.count(scene, "SELECT count(*) FROM sound_prints WHERE digest = '\(digest)'") == 1)
        #expect(try AttemptScene.count(scene, "SELECT count(*) FROM sound_attempts WHERE digest = '\(digest)'") == 0)
    }
}
