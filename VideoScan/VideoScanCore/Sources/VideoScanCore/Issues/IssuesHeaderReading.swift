// IssuesHeaderReading.swift (VideoScanCore/Issues)
// ONE SENTENCE: how a finished ffprobe header probe is read — the ONE rule
// that decides whether its answer is the file's facts, the file's refusal,
// or the tool's trouble.
//
// Two callers, one rule (hard rule 4): the app's Check for Issues
// (`IssuesProbe.classify`, which forwards here) and the corpus survey
// driver (`IssuesStructureSurveyDriver.classify`, Core tests). Until
// 2026-11-30 the driver kept its own rule — any non-zero exit with words was
// "Could not be read" — while the app allowlisted content complaints; the
// same file could be broken in the survey and unexamined in the app.
// IssuesHeaderReadingTests holds both callers to one table.
//
// A TOOL FAILURE IS NOT A VERDICT (hard rule 1). A non-zero exit is the
// file's refusal only when ffprobe's words blame the file's CONTENTS (an
// allowlist, `stderrBlamesContent` — the classifier Verify uses too). No
// words, the drive, memory, descriptors, words nobody has seen: the tool's
// trouble. The path is removed before the allowlist is read (a folder can be
// named like a complaint), never before the vetoes are; and words that held
// bytes that are not UTF-8 are not read at all (GH #547 round 4).
//
// PURE: no process, no file, no clock.
//
// (For Rick: `IssuesHeader` ≈ std::variant<Facts, Refused{status, words},
// ToolFailed{reason}>; the enum of statics ≈ a namespace of free functions.)

import Foundation

/// What one header probe came to. Only `refused` is evidence about the file.
public enum IssuesHeader: Sendable, Equatable {
    case facts(MediaFacts)
    /// ffprobe ran to its end, exited non-zero and blamed the file's contents.
    case refused(exitStatus: Int32, stderr: String)
    case toolFailed(reason: String)
}

public enum IssuesHeaderReading {

    /// A finished ffprobe, as the app's runner reports it. `refused` here
    /// still needs the caller's "the file can still be read" check.
    public static func classify(_ r: ProcessRunner.Result, deadlineSeconds: Double) -> IssuesHeader {
        if !r.launched { return .toolFailed(reason: "could not start ffprobe") }
        // The runner's race note: a nonzero exit first, only then `timedOut`.
        if r.exitCode != 0, r.timedOut { return .toolFailed(reason: driveSilentReason(deadlineSeconds: deadlineSeconds)) }
        return read(exitStatus: r.exitCode, stdout: r.stdout, stderr: r.stderr, stderrWasLossy: r.stderrWasLossy)
    }

    /// An ffprobe that RAN TO ITS END and exited `exitStatus`. Both callers
    /// end here; nothing else turns a probe into a refusal. `stderrWasLossy`
    /// is the runner's `Result.stderrWasLossy` (required, on purpose: a
    /// caller cannot forget it).
    public static func read(exitStatus: Int32, stdout: String?, stderr: String,
                            stderrWasLossy: Bool) -> IssuesHeader {
        if exitStatus == 0 {
            guard let data = stdout?.data(using: .utf8), let facts = try? MediaFacts.parse(probeJSON: data) else {
                return .toolFailed(reason: "ffprobe exited 0 but its answer could not be read")
            }
            return .facts(facts)
        }
        if stderr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .toolFailed(reason: "ffprobe exited \(exitStatus) and gave no reason")
        }
        if stderrWasLossy { return .toolFailed(reason: lossyReason(exitStatus: exitStatus)) }
        guard probeStderrBlamesContent(stderr, wasLossy: stderrWasLossy) else {
            // Its first words, when they can be quoted without a path ("Input/output error" cannot: a slash).
            let said = StructureDetector.firstWords(stderr).map { ": \($0)" } ?? ""
            return .toolFailed(reason: "ffprobe exited \(exitStatus) and did not blame the file\(said)")
        }
        return .refused(exitStatus: exitStatus, stderr: stderr)
    }

    /// The words of a header probe that ran to its deadline.
    public static func driveSilentReason(deadlineSeconds: Double) -> String {
        "the drive did not answer in \(Int(deadlineSeconds)) s"
    }

    /// The reason a probe whose stderr held bytes that are not UTF-8 is not
    /// read: the tool's trouble, never the file's refusal.
    public static func lossyReason(exitStatus: Int32) -> String {
        "ffprobe exited \(exitStatus) and its words held bytes that are not text, so they were not read"
    }

    /// Does ffprobe's stderr, AS IT WROTE IT, blame the file's contents? The
    /// one entry for every header-probe surface — Check for Issues here,
    /// Verify Video and Check Media through `VerifyVideoRules` (hard rule 4).
    /// Three rules, in order, each only ever a refusal:
    ///   1. `wasLossy` (the runner's `Result.stderrWasLossy`): bytes that are
    ///      not UTF-8 — almost always a file name ffprobe echoed — make the
    ///      words unfit to judge (GH #547 round 4). Before #547 such stderr was
    ///      "", which no caller read as a verdict; this keeps that answer.
    ///   2. The tool-trouble vetoes (`blamesTheTool`) are read on the RAW
    ///      text: removing a path must never remove a veto (Codex #547 r3 #1 —
    ///      the slash in "Input/output error" read as a path, and the I/O veto
    ///      went with it). A path that holds a veto phrase refuses too.
    ///   3. Only then the content allowlist, on the words with their paths
    ///      removed (a folder can be named "Invalid data found", r3 #2).
    public static func probeStderrBlamesContent(_ stderr: String, wasLossy: Bool) -> Bool {
        if wasLossy || blamesTheTool(stderr) { return false }
        return stderrBlamesContent(StructureDetector.wordsWithoutPaths(stderr))
    }

    /// True when ffprobe's words name the I/O path, not the file's contents
    /// (the denylist). Read on RAW text by `probeStderrBlamesContent`; also
    /// by readers that pick a content reason (`VerifyVideoRules
    /// .unopenableDetail`, `ScanEngine.humanReadableDiagnosis`), so a veto
    /// anywhere in the words means no content reason is given.
    public static func blamesTheTool(_ stderr: String) -> Bool {
        let s = stderr.lowercased()
        return s.contains("input/output error") || s.contains("no such file")
            || s.contains("operation timed out") || s.contains("permission denied")
    }

    /// Does ffprobe's failure point at the FILE (a verdict) rather than the
    /// I/O path (no verdict)? Only content complaints count. Reads words
    /// whose paths are ALREADY removed — callers holding raw stderr use
    /// `probeStderrBlamesContent`. (Moved from the
    /// app's VerifyVideoRules, which forwards here: Verify and Issues read
    /// ffprobe's words with one allowlist.)
    public static func stderrBlamesContent(_ stderr: String) -> Bool {
        if blamesTheTool(stderr) { return false }
        let s = stderr.lowercased()
        return s.contains("moov atom not found")
            || s.contains("invalid data found")
            || s.contains("could not find codec parameters")
            || s.contains("end of file")
    }
}
