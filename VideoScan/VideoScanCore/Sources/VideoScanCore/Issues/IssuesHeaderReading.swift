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
// trouble. The path is removed before the words are read (a folder can be
// named like a complaint).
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
        return read(exitStatus: r.exitCode, stdout: r.stdout, stderr: r.stderr)
    }

    /// An ffprobe that RAN TO ITS END and exited `exitStatus`. Both callers
    /// end here; nothing else turns a probe into a refusal.
    public static func read(exitStatus: Int32, stdout: String?, stderr: String) -> IssuesHeader {
        if exitStatus == 0 {
            guard let data = stdout?.data(using: .utf8), let facts = try? MediaFacts.parse(probeJSON: data) else {
                return .toolFailed(reason: "ffprobe exited 0 but its answer could not be read")
            }
            return .facts(facts)
        }
        if stderr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .toolFailed(reason: "ffprobe exited \(exitStatus) and gave no reason")
        }
        guard probeStderrBlamesContent(stderr) else {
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

    /// Does ffprobe's stderr, AS IT WROTE IT, blame the file's contents? Its
    /// paths are removed first (a folder can be named "Invalid data found"),
    /// then `stderrBlamesContent` reads what is left. The one entry for every
    /// header-probe surface — Check for Issues here, Verify Video and Check
    /// Media through `VerifyVideoRules` (hard rule 4; Codex #547 r3 #2: those
    /// two read the raw words, path and all).
    public static func probeStderrBlamesContent(_ stderr: String) -> Bool {
        stderrBlamesContent(StructureDetector.wordsWithoutPaths(stderr))
    }

    /// Does ffprobe's failure point at the FILE (a verdict) rather than the
    /// I/O path (no verdict)? Only content complaints count. Reads words
    /// whose paths are ALREADY removed — callers holding raw stderr use
    /// `probeStderrBlamesContent`. (Moved from the
    /// app's VerifyVideoRules, which forwards here: Verify and Issues read
    /// ffprobe's words with one allowlist.)
    public static func stderrBlamesContent(_ stderr: String) -> Bool {
        let s = stderr.lowercased()
        if s.contains("input/output error") || s.contains("no such file")
            || s.contains("operation timed out") || s.contains("permission denied") {
            return false
        }
        return s.contains("moov atom not found")
            || s.contains("invalid data found")
            || s.contains("could not find codec parameters")
            || s.contains("end of file")
    }
}
