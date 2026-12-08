// AudioFingerprintVideoOnlyProofTests.swift
// GH #569 (Rick's ruling 2026-12-07, option A — one engine, one proof): a
// row the SCAN saw as video-only (ScanEngine writes streamType = videoOnly
// whenever its ffprobe lists only [video]) is a hint, never proof of "no
// sound". The backfill used to stamp such a row "no sound" with no decode and
// no proof (AudioFingerprintBackfillJob.lookAtOne), a second door around the
// #565 proof: a header cut, a zeroed sector over the sound trak or a raw-
// demuxer fallback all list only [video]. Now the row goes through the same
// decode + MediaStreamPresence proof as every other row:
//   LOGIC  — a video-only row reaches the decode pass (stubbed);
//   TRUTH  — a whole MP4 with genuinely no sound still earns "no sound"
//            (decoded, ffprobe's stream list + the walked ISO header agree);
//            a video-only-flagged MKV and AVI, and a header-cut MP4, end
//            "not checked" (no stamp; a failed try, retried next run);
//   MEDIA  — mp4/h264, mkv/ffv1, avi/dv through the REAL job, ffmpeg and
//            ffprobe.
// (Regression stage of the gauntlet; needs Homebrew ffmpeg/ffprobe.)

import Foundation
import Testing
@testable import VideoScan
import VideoScanCore

@Suite("Fingerprint sound — a scanned 'video-only' row needs the #565 proof (#569)")
@MainActor
struct AudioFingerprintVideoOnlyProofTests {

    private static let picture = ["-f", "lavfi", "-i", "testsrc=duration=6:size=160x120:rate=25"]
    private static func sound(_ seconds: Int) -> [String] {
        ["-f", "lavfi", "-i",
         "aevalsrc=0.4*sin(2*PI*(400+150*sin(2*PI*0.7*t))*t)+0.03*random(0):s=8000:d=\(seconds)"]
    }

    private static func model(in dir: URL) -> VideoScanModel {
        let model = VideoScanModel(logDirectory: dir.appendingPathComponent("logs", isDirectory: true))
        model.catalogStore = CatalogStore(directory: dir.appendingPathComponent("catalog", isDirectory: true))
        return model
    }

    /// A row as the scan leaves it for a file whose ffprobe listed only
    /// [video] (ScanEngine): streamType videoOnly, no audio codec.
    private static func scannedVideoOnly(_ path: String, in model: VideoScanModel) throws -> VideoRecord {
        let r = VideoRecord()
        r.fullPath = path; r.filename = (path as NSString).lastPathComponent; r.directory = (path as NSString).deletingLastPathComponent
        r.sizeBytes = (try FileManager.default.attributesOfItem(atPath: path)[.size] as? NSNumber)?.int64Value ?? 0
        r.contentHash = "v1:" + r.filename
        r.durationSeconds = 6
        r.streamTypeRaw = StreamType.videoOnly.rawValue
        model.records.append(r)
        return r
    }

    private static func run(_ model: VideoScanModel, pass: AudioFingerprintBackfillJob.Pass? = nil) async -> AudioFingerprintBackfillJob {
        let job = AudioFingerprintBackfillJob(model: model)
        job.volumeOnline = { _ in true }
        job.tickMilliseconds = 20
        job.passForTesting = pass
        job.ffmpegPath = ToolLocator.ffmpegPath
        job.ffprobePath = ToolLocator.ffprobePath
        job.start()
        await job.task?.value
        return job
    }

    private static func problems(_ job: AudioFingerprintBackfillJob) -> Comment {
        Comment(rawValue: job.totals.line + " — " + job.problems.map { "\($0.filename): \($0.detail)" }.joined(separator: " | "))
    }

    /// LOGIC: the catalog's video-only flag no longer short-circuits; the
    /// row is handed to the decode pass like any other.
    @Test("a scanned video-only row is decoded (the flag is a hint, not a stamp)")
    func videoOnlyRowReachesTheDecoder() async throws {
        let dir = try CleanupTestMedia.makeScratchDir("afb569_logic")
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = Self.model(in: dir)
        let path = dir.appendingPathComponent("test_afb569_v.mov").path
        try Data(repeating: 7, count: 2_000).write(to: URL(fileURLWithPath: path))
        let row = try Self.scannedVideoOnly(path, in: model)
        let seen = PathLog569()
        // The stub says "ffmpeg gave nothing and the proof says no stream" —
        // the only way the production decoder throws `.noAudioStream`.
        let job = await Self.run(model, pass: { item in
            await seen.append(item.path)
            throw AudioPCMDecoder.Failure.noAudioStream
        })
        #expect(await seen.paths == [path], "the video-only row never reached the decoder")
        #expect(job.totals[.noAudio] == 1, Self.problems(job))
        #expect(row.audioFingerprint?.outcome == .noAudio)
        #expect(job.totals.readBytes == row.sizeBytes, "the stamp rests on a read of the file")
    }

    /// Review round 2 (#569): every unsettled ending names its evidence —
    /// "lists sound" only when a list was read; a row whose header names a
    /// codec keeps ffmpeg's exit code and stderr tail; no codec and nothing
    /// proven reads "could not prove", never "could not decode".
    @Test("words: each unsettled decoder ending names its evidence; a codec row keeps ffmpeg's exit code and tail")
    func unsettledWordsNameTheirEvidence() {
        func w(_ f: AudioPCMDecoder.Failure, _ codec: String = "") -> String {
            AudioFingerprintBackfillJob.unsettledWords(f, codec: codec) ?? "(nil)"
        }
        #expect(w(.decodedNothing).contains("stream list names sound"))
        let unlisted = w(.decodedNothingUnlisted(reason: "ffprobe exit 1"))
        #expect(unlisted.contains("could not list the file's streams (ffprobe exit 1)") && !unlisted.contains("names sound"),
                Comment(rawValue: unlisted))
        let unproven = w(.absenceUnproven(reason: "matroska is not walked", ffmpegExit: 234, stderrTail: "kb/s"))
        #expect(unproven.contains("could not prove there is no sound (matroska is not walked)") && !unproven.contains("could not decode"),
                Comment(rawValue: unproven))
        let codecFailed = w(.absenceUnproven(reason: "matroska is not walked", ffmpegExit: 1, stderrTail: "Invalid data found\n"), "aac")
        #expect(codecFailed.contains("exit 1") && codecFailed.contains("Invalid data found") && codecFailed.contains("aac"),
                Comment(rawValue: codecFailed))
        #expect(w(.absenceUnproven(reason: "r", ffmpegExit: 0, stderrTail: ""), "aac").contains("0 samples"))
        #expect(AudioFingerprintBackfillJob.unsettledWords(.noAudioStream, codec: "") == nil, "a proof is not unsettled")
        #expect(AudioFingerprintBackfillJob.unsettledWords(.decodeFailed(exitCode: 1, stderrTail: "x"), codec: "") == nil)
    }

    /// RED before the fix (#569): the fragmented MP4 cut after its picture
    /// trak lists only [video] — what ScanEngine stores as video-only — and
    /// was stamped "no sound" from the catalog field without any proof.
    @Test("RED #569: a header-cut MP4 the scan saw as video-only is never stamped 'no sound'", .timeLimit(.minutes(1)))
    func headerCutScannedAsVideoOnlyNeverStampsNoSound() async throws {
        try #require(CleanupTestMedia.toolsAvailable)
        let dir = try CleanupTestMedia.makeScratchDir("afb569_trakcut")
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = Self.model(in: dir)
        let source = dir.appendingPathComponent("test_afb569_source.mp4").path
        try CleanupTestMedia.runFFmpeg(Self.picture + Self.sound(6)
                                       + ["-shortest", "-map", "0:v", "-map", "1:a", "-c:v", "libx264", "-preset", "ultrafast", "-c:a", "aac",
                                          "-movflags", "frag_keyframe+empty_moov", "-f", "mp4"], output: source)
        let bytes = [UInt8](try Data(contentsOf: URL(fileURLWithPath: source)))
        try FileManager.default.removeItem(atPath: source)
        func boxes(_ from: Int, _ to: Int) -> [(type: String, start: Int, size: Int)] {
            var found: [(type: String, start: Int, size: Int)] = []
            var offset = from
            while offset + 8 <= to {
                let size = bytes[offset..<offset + 4].reduce(0) { $0 << 8 | Int($1) }
                found.append((String(decoding: bytes[offset + 4..<offset + 8], as: UTF8.self), offset, size))
                guard size >= 8 else { break }
                offset += size
            }
            return found
        }
        let moov = try #require(boxes(0, bytes.count).first { $0.type == "moov" })
        let trak = try #require(boxes(moov.start + 8, moov.start + moov.size).first { $0.type == "trak" })
        let path = dir.appendingPathComponent("test_afb569_cut_after_trak.mp4").path
        try Data(bytes.prefix(trak.start + trak.size)).write(to: URL(fileURLWithPath: path))
        let cut = try Self.scannedVideoOnly(path, in: model)
        #expect(cut.audioCodec.isEmpty)

        let job = await Self.run(model)
        #expect(job.totals[.noAudio] == 0, Self.problems(job))
        #expect(cut.audioFingerprint == nil, "a header cut scanned as video-only became a 'no sound' stamp without any proof")
        #expect(job.problems.first { $0.path == path }?.result == .failed, Self.problems(job))
    }

    /// TRUTH: the proof still says "no sound" when it is true (a whole ISO
    /// file), and "not checked" for every format the proof cannot walk.
    @Test("TRUTH #569: a whole MP4 with no sound earns 'no sound'; video-only-flagged MKV and AVI end 'not checked'",
          .timeLimit(.minutes(2)))
    func truthAcrossContainers() async throws {
        try #require(CleanupTestMedia.toolsAvailable)
        let dir = try CleanupTestMedia.makeScratchDir("afb569_truth")
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = Self.model(in: dir)
        let mp4 = dir.appendingPathComponent("test_afb569_silentpicture.mp4").path
        try CleanupTestMedia.runFFmpeg(Self.picture + ["-an", "-c:v", "libx264", "-preset", "ultrafast"], output: mp4)
        let mkv = dir.appendingPathComponent("test_afb569_picture.mkv").path
        try CleanupTestMedia.runFFmpeg(Self.picture + ["-an", "-c:v", "ffv1"], output: mkv)
        let avi = dir.appendingPathComponent("test_afb569_picture.avi").path
        try CleanupTestMedia.runFFmpeg(["-f", "lavfi", "-i", "testsrc=duration=3:size=720x480:rate=30000/1001",
                                        "-an", "-c:v", "dvvideo", "-pix_fmt", "yuv411p"], output: avi)
        let whole = try Self.scannedVideoOnly(mp4, in: model)
        let matroska = try Self.scannedVideoOnly(mkv, in: model)
        let dv = try Self.scannedVideoOnly(avi, in: model)
        let before = try [mp4, mkv, avi].map { try MediaFingerprint.of($0) }

        let job = await Self.run(model)
        #expect(job.totals[.noAudio] == 1 && job.totals[.failed] == 2, Self.problems(job))
        #expect(whole.audioFingerprint?.outcome == .noAudio, "a whole MP4 with no sound must still earn 'no sound'")
        let words = job.sample.first { $0.path == mp4 }?.detail ?? "(no sample row)"
        #expect(words.contains("ISO header walks whole") && words.contains("ffprobe's stream list"), Comment(rawValue: words))
        #expect(!words.contains("catalog"), "the stamp names the decode, never the catalog's field: \(words)")
        for (row, name) in [(matroska, "mkv"), (dv, "avi")] {
            #expect(row.audioFingerprint == nil, "\(name): a scanned video-only flag became a 'no sound' stamp")
            let why = job.problems.first { $0.path == row.fullPath }
            #expect(why?.result == .failed, Self.problems(job))
            #expect(why?.detail.contains("could not prove there is no sound") == true, Self.problems(job))
            #expect(why?.detail.contains("could not decode") == false, "\(name): nothing failed to decode")
        }
        // Planned again. These rows carry only a sampled "v1:" hash, which
        // records no try, so nothing caps their re-reads; a row with a full
        // SHA-256 is capped at AudioFingerprintAttempt.cap (review G1).
        #expect(model.audioFingerprintBackfillPlan().fileCount == 2, "the unproven two are planned again")
        #expect(try [mp4, mkv, avi].map { try MediaFingerprint.of($0) } == before, "no file changed")
    }
}

/// #569 follow-up (coordinator, 2026-12-08): a "no sound" stamp written
/// before stamp rule 5 may rest on the old catalog shortcut, so it is not
/// proof. It reads as `.notEvidence` ("could not check") and the plan
/// queues the file once more; the stamp is never deleted, only superseded
/// when the re-read writes a new one. Older stamps of any other kind stay
/// trusted (the existing `describes` rule).
@Suite("Fingerprint sound — a pre-rule-5 'no sound' stamp is not proof (#569)")
@MainActor
struct AudioFingerprintOldNoSoundStampTests {

    private static func model(in dir: URL) -> VideoScanModel {
        let model = VideoScanModel(logDirectory: dir.appendingPathComponent("logs", isDirectory: true))
        model.catalogStore = CatalogStore(directory: dir.appendingPathComponent("catalog", isDirectory: true))
        return model
    }

    private static func row(_ name: String, in dir: URL, model: VideoScanModel, stamp: (String, Int64) -> AudioFingerprintStamp) throws -> VideoRecord {
        let path = dir.appendingPathComponent(name).path
        try Data(repeating: 7, count: 2_000).write(to: URL(fileURLWithPath: path))
        let r = VideoRecord()
        r.fullPath = path; r.filename = name; r.directory = dir.path
        r.sizeBytes = 2_000
        r.contentHash = "v1:" + name
        r.durationSeconds = 60
        r.streamTypeRaw = StreamType.videoOnly.rawValue
        r.audioFingerprint = stamp(r.contentHash, r.sizeBytes)
        model.records.append(r)
        return r
    }

    private static func noSound(version: Int) -> (String, Int64) -> AudioFingerprintStamp {
        { AudioFingerprintStamp(engineVersion: version, contentDigest: $0, sizeBytes: $1, outcome: .noAudio,
                                analyzedSeconds: 0, complete: true, landmarks: 0, bytes: 0) }
    }

    @Test("RED #569: v2/v3/v4 'no sound' stamps are queued again and read 'not checked' until re-read; nothing is deleted",
          arguments: [2, 3, 4])
    func oldNoSoundStampIsQueuedAgain(version: Int) async throws {
        let dir = try CleanupTestMedia.makeScratchDir("afb569_old_v\(version)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = Self.model(in: dir)
        let old = try Self.row("test_afb569_old.mov", in: dir, model: model, stamp: Self.noSound(version: version))
        let before = try #require(old.audioFingerprint)

        #expect(before.hearing == .notEvidence, "a v\(version) 'no sound' stamp is shown as proof")
        let plan = model.audioFingerprintBackfillPlan()
        #expect(plan.fileCount == 1 && plan.noSoundStamped == 0, "a v\(version) 'no sound' stamp is not queued again")

        // A re-read the proof cannot settle: the old stamp stays, unchanged
        // and still "not checked"; the file is planned again.
        let unsettled = AudioFingerprintBackfillJob(model: model)
        unsettled.volumeOnline = { _ in true }; unsettled.tickMilliseconds = 20; unsettled.ffmpegPath = "/bin/ls"
        unsettled.passForTesting = { _ in throw AudioPCMDecoder.Failure.decodedNothing }
        unsettled.start(); await unsettled.task?.value
        #expect(old.audioFingerprint == before, "the old stamp is never deleted or rewritten without proof")
        #expect(model.audioFingerprintBackfillPlan().fileCount == 1)

        // A re-read the proof settles: the new stamp supersedes the old one.
        let proven = AudioFingerprintBackfillJob(model: model)
        proven.volumeOnline = { _ in true }; proven.tickMilliseconds = 20; proven.ffmpegPath = "/bin/ls"
        proven.passForTesting = { _ in throw AudioPCMDecoder.Failure.noAudioStream }
        proven.start(); await proven.task?.value
        #expect(proven.totals[.noAudio] == 1, Comment(rawValue: proven.totals.line))
        #expect(old.audioFingerprint?.engineVersion == AudioFingerprintStamp.currentEngineVersion)
        #expect(old.audioFingerprint?.hearing == .noAudioTrack)
        #expect(model.audioFingerprintBackfillPlan().fileCount == 0)
    }

    @Test("v4 fingerprint stamps (heard sound, measured silence) stay trusted: not queued, still evidence")
    func oldFingerprintStampsStayTrusted() throws {
        let dir = try CleanupTestMedia.makeScratchDir("afb569_old_print")
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = Self.model(in: dir)
        let heard = try Self.row("test_afb569_heard.mov", in: dir, model: model) {
            AudioFingerprintStamp(engineVersion: 4, contentDigest: $0, sizeBytes: $1, outcome: .fingerprinted,
                                  analyzedSeconds: 60, complete: true, landmarks: 120, bytes: 960)
        }
        let silent = try Self.row("test_afb569_silent.mov", in: dir, model: model) {
            AudioFingerprintStamp(engineVersion: 4, contentDigest: $0, sizeBytes: $1, outcome: .fingerprinted,
                                  analyzedSeconds: 60, complete: true, landmarks: 0, bytes: 8)
        }
        #expect(heard.audioFingerprint?.hearing == .heardSound)
        #expect(silent.audioFingerprint?.hearing == .measuredSilence)
        let plan = model.audioFingerprintBackfillPlan()
        #expect(plan.fileCount == 0 && plan.alreadyFingerprinted == 2, "a v4 print was queued again")
    }
}

/// Order recorder for the stubbed pass (an actor ≈ a mutex-guarded vector).
private actor PathLog569 {
    private(set) var paths: [String] = []
    func append(_ p: String) { paths.append(p) }
}
