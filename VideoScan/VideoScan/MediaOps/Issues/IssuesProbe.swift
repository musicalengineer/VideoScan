// IssuesProbe.swift
// ONE SENTENCE: what Check for Issues measures for one file — ONE header
// probe and ONE decode of the sound — handed to Core's three detectors
// (structure, sound, checkMedia) to become that file's runs.
//
// Design: docs/design/issues.md §3 ("a detector is a pure function from
// measurements to a DetectorRun; the measuring stays where it is today"),
// §4 (the three detectors), §5 (structure v2: a tool failure is never a
// verdict). Hard rule 4: no second measuring path — the header probe is
// Check Media's (`CheckMediaProbe.headerArgs`), the decode is Sound Grade's
// (`SoundGradeProbe.grade`), the card is the one Check Media stored.
//
// A TOOL FAILURE IS NOT A VERDICT (hard rule 1). ffprobe's answer is read
// by `classify`, and only one ending is evidence about the FILE: it ran,
// exited non-zero, its words blame the file's contents (an allowlist), and
// the file can still be read. A probe that could not start, timed out, answered
// something unreadable, or failed because the drive went away is
// `toolFailed`: the structure run is `failed` with the reason and no issue.
//
// ONE ENGINE, TWO CALLERS (hard rule 4): the verb (IssuesCheckJob, asked by
// hand) and the background pass (IssuesBackgroundJob, `asked: .inBackground`)
// both call `check`. The background differs only by what the REQUEST says:
// an audio-only file is not decoded (Rick 2026-11-30), and a `listens: false`
// call stops after the header so every file has its structure answer before
// any sound is decoded. IssuesBackgroundSensorTests holds that there is no
// second measuring path.
//
// Read-only on the media: ffprobe, ffmpeg (through SoundGradeProbe) and
// stat. Nothing is stored here.
//
// MEMORY: the header's JSON (tens of KB, capped at 1 MB) and the decode's
// O(channels) state; nothing of the media is buffered.
//
// (For Rick: `Header` ≈ a std::variant<Facts, Refused{status, words},
// ToolFailed{reason}>; `answer(…)` is the pure function the tests drive.)

import Foundation
import VideoScanCore

enum IssuesProbe {

    /// What one header probe came to. Only `refused` is evidence about the file.
    enum Header: Sendable, Equatable {
        case facts(MediaFacts)
        /// ffprobe ran to its end and exited non-zero: its status and its words.
        case refused(exitStatus: Int32, stderr: String)
        case toolFailed(reason: String)
    }

    /// One file to check.
    struct Request: Sendable {
        let path: String
        /// The file's size (the job has just checked it against the catalog).
        let fileSizeBytes: Int64
        /// The stored Check Media report card for this content, if there is one.
        let card: MediaReportCard?
        var policy: SoundGradePolicy = .default
        /// Who asked. In the background an audio-only file gets the
        /// structure check only: its sound is not decoded (Rick 2026-11-30).
        var asked: SoundIssueAdapter.Asked = .byHand
        /// False: this call reads the header only — the background pass's
        /// first round, so every file has its structure answer before any
        /// sound is decoded. The sound run is then in the answer only when
        /// it needs no decode (an audio-only file in the background, a
        /// header that could not be read).
        var listens = true
    }

    /// One file's runs, and the sound report behind the sound run (kept for
    /// the "Sound quality" letter line).
    struct Answer: Sendable, Equatable {
        var runs: [DetectorRun]
        var sound: SoundGradeReport?
        /// The header probe ran to its deadline without a word: no evidence
        /// about the FILE, and — several in a row on one volume — the sign
        /// of a volume macOS is not letting the tool read
        /// (IssueBackfillRules.VolumeSilenceGuard).
        var driveDidNotAnswer = false
    }

    static let headerDeadlineSeconds = 30.0

    /// How a finished ffprobe is read. Pure. `refused` here still needs the
    /// caller's "the file can be read" check (`header` makes it).
    ///
    /// AN ALLOWLIST: a non-zero exit is the file's refusal only when
    /// ffprobe's words blame the file's CONTENTS — the one classifier Verify
    /// uses (`VerifyVideoRules.stderrBlamesContent`, rule 4). Anything else
    /// — no words, the drive, memory, descriptors, words nobody has seen —
    /// is the tool's trouble. The path is removed before the words are read:
    /// a folder can be named like a complaint.
    static func classify(_ r: ProcessRunner.Result, deadlineSeconds: Double = headerDeadlineSeconds) -> Header {
        if !r.launched { return .toolFailed(reason: "could not start ffprobe") }
        if r.exitCode == 0 {
            guard let data = r.stdout?.data(using: .utf8), let facts = try? MediaFacts.parse(probeJSON: data) else {
                return .toolFailed(reason: "ffprobe exited 0 but its answer could not be read")
            }
            return .facts(facts)
        }
        if r.timedOut { return .toolFailed(reason: driveSilentReason(deadlineSeconds: deadlineSeconds)) }
        if r.stderr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .toolFailed(reason: "ffprobe exited \(r.exitCode) and gave no reason")
        }
        guard VerifyVideoRules.stderrBlamesContent(StructureDetector.wordsWithoutPaths(r.stderr)) else {
            // Its first words, when they can be quoted without a path ("Input/output error" cannot: a slash).
            let said = StructureDetector.firstWords(r.stderr).map { ": \($0)" } ?? ""
            return .toolFailed(reason: "ffprobe exited \(r.exitCode) and did not blame the file\(said)")
        }
        return .refused(exitStatus: r.exitCode, stderr: r.stderr)
    }

    /// The words of a header probe that ran to its deadline. ONE place makes
    /// them and one predicate reads them (`driveDidNotAnswer`).
    static func driveSilentReason(deadlineSeconds: Double = headerDeadlineSeconds) -> String {
        "the drive did not answer in \(Int(deadlineSeconds)) s"
    }

    /// True for the header a probe that timed out came to.
    static func driveDidNotAnswer(_ header: Header, deadlineSeconds: Double = headerDeadlineSeconds) -> Bool {
        header == .toolFailed(reason: driveSilentReason(deadlineSeconds: deadlineSeconds))
    }

    /// The header probe: one ffprobe, Check Media's own arguments.
    #if compiler(>=6.2)
    @concurrent
    #endif
    static func header(path: String, control: ProcessControl? = nil) async -> Header {
        let ffprobe = ToolLocator.ffprobePath
        guard FileManager.default.isExecutableFile(atPath: ffprobe) else {
            return .toolFailed(reason: "ffprobe not found")
        }
        let r = await ProcessRunner.runProcess(executable: ffprobe, arguments: CheckMediaProbe.headerArgs(input: path),
                                               stdoutLimitBytes: 1 << 20, deadlineSeconds: headerDeadlineSeconds,
                                               control: control)
        let read = classify(r)
        // A refusal is the file's only while the file itself can still be read.
        if case .refused = read, !(await VerifyVideoProbe.sourceStillReadable(path: path)) {
            return .toolFailed(reason: "the file could not be read: the drive may be unavailable")
        }
        return read
    }

    /// Size of the file's Mac resource fork; nil when it has none. One stat.
    static func resourceForkBytes(path: String) -> Int64? {
        var info = stat()
        guard stat(path + "/..namedfork/rsrc", &info) == 0, info.st_size > 0 else { return nil }
        return Int64(info.st_size)
    }

    /// An Avid OP-Atom MXF half: the app reads these with its own reader.
    static func isAvidMediaHalf(path: String) -> Bool {
        (path as NSString).pathExtension.lowercased() == "mxf" && CleanupPathRules.isAvidMediaFiles(path)
    }

    /// One file: the header, then the sound, then the three detectors.
    /// Only cancellation throws.
    #if compiler(>=6.2)
    @concurrent
    #endif
    static func check(_ request: Request, control: ProcessControl? = nil,
                      progress: (@Sendable (Double?) -> Void)? = nil, now: Date = Date()) async throws -> Answer {
        let header = await self.header(path: request.path, control: control)
        try Task.checkCancellation()
        progress?(nil)
        var sound: Result<SoundGradeReport, CheckMediaSkip>?
        if case .facts(let facts) = header, request.listens,
           SoundIssueAdapter.decodes(isAudioOnly: facts.video == nil, asked: request.asked) {
            sound = try await SoundGradeProbe.grade(path: request.path, facts: facts, policy: request.policy,
                                                    control: control, progress: progress, now: now)
        }
        return answer(header: header, sound: sound, request: request,
                      resourceForkBytes: resourceForkBytes(path: request.path),
                      isAvidMediaHalf: isAvidMediaHalf(path: request.path), now: now)
    }

    static let headerUnreadableReason = "the file's header could not be read"

    /// The sound detector's run beside a header that WAS read. PURE. nil:
    /// the sound was not asked for in this call (`listens` false) and needs
    /// a decode to answer.
    static func soundAnswer(facts: MediaFacts, sound: Result<SoundGradeReport, CheckMediaSkip>?, request: Request,
                         now: Date) -> DetectorRun? {
        let policy = request.policy.identity
        let isAudioOnly = facts.video == nil
        // In the background an audio-only file is the structure detector's alone (Rick 2026-11-30).
        guard SoundIssueAdapter.decodes(isAudioOnly: isAudioOnly, asked: request.asked) else {
            return SoundIssueAdapter.audioOnly(policy: policy, now: now)
        }
        switch sound {
        case .success(let report)?:
            // Asked by hand: an audio-only file is still graded (Rick 2026-11-30).
            return SoundIssueAdapter.run(report, isAudioOnly: isAudioOnly, asked: request.asked)
        case .failure(let skip)?:
            return SoundIssueAdapter.failed(skip.reason, policy: policy, now: now)
        case nil:
            return request.listens ? SoundIssueAdapter.failed("the sound was not decoded", policy: policy, now: now) : nil
        }
    }

    /// The measurements as runs. PURE: every rule about what a probe or a
    /// decode means for each detector is here, and tested without a process.
    static func answer(header: Header, sound: Result<SoundGradeReport, CheckMediaSkip>?, request: Request,
                       resourceForkBytes: Int64? = nil, isAvidMediaHalf: Bool = false, now: Date) -> Answer {
        let policy = request.policy.identity
        // A sound report counts only beside a header that was read: it is that header's decode.
        var graded: SoundGradeReport?
        // … and never for an audio-only file met in the background: its sound is not this pass's to grade.
        if case .facts(let facts) = header, case .success(let report)? = sound,
           SoundIssueAdapter.decodes(isAudioOnly: facts.video == nil, asked: request.asked) { graded = report }

        let structure: DetectorRun
        // nil: the sound was not asked for in this call (`listens` false) and needs a decode to answer.
        let soundRun: DetectorRun?
        switch header {
        case .toolFailed(let reason):
            structure = DetectorRun(detector: StructureDetector.name, version: StructureDetector.version,
                                    policy: StructurePolicy.default.identity, outcome: .failed(reason: reason),
                                    analyzedAt: now)
            soundRun = SoundIssueAdapter.failed("\(headerUnreadableReason): \(reason)", policy: policy, now: now)
        case .refused(let status, let stderr):
            structure = StructureDetector.run(
                StructureInput(probe: .unreadable(exitStatus: status, stderr: stderr), fileSizeBytes: request.fileSizeBytes,
                               resourceForkBytes: resourceForkBytes, isAvidMediaHalf: isAvidMediaHalf), now: now)
            // Nothing to listen to; the structure run says what is wrong (or that it could not tell).
            soundRun = SoundIssueAdapter.notApplicable(headerUnreadableReason, policy: policy, now: now)
        case .facts(let facts):
            structure = StructureDetector.run(
                StructureInput(probe: .facts(facts), fileSizeBytes: request.fileSizeBytes,
                               resourceForkBytes: resourceForkBytes, isAvidMediaHalf: isAvidMediaHalf,
                               soundDecodedSeconds: graded?.measurements?.durationSeconds), now: now)
            soundRun = soundAnswer(facts: facts, sound: sound, request: request, now: now)
        }
        var runs = [structure] + (soundRun.map { [$0] } ?? [])
        if let card = request.card {
            runs.append(CheckMediaIssueAdapter.run(card, fileSizeBytes: request.fileSizeBytes))
        }
        return Answer(runs: runs, sound: graded, driveDidNotAnswer: driveDidNotAnswer(header))
    }
}
