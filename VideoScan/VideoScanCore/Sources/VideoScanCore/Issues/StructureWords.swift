// StructureWords.swift (VideoScanCore/Issues)
// ONE SENTENCE: how the `structure` detector writes a number — a clock time,
// a span, a count, a rate — and how it quotes ffprobe without quoting a path.
//
// Design: docs/design/issues.md §5 (the sentences). One formatter per kind
// of number, used for the sentence AND its evidence row, so the two can
// never disagree (the truth test holds every number in a sentence to its
// evidence). Locale-independent on purpose: a stored sentence reads the
// same on every machine.

import Foundation

enum StructureWords {
    /// "19:27", "1:02:03". `AVSyncWords.clock` converts to Int and so traps
    /// on a non-finite or absurd value; callers pass only finite seconds,
    /// and this clamps anyway.
    static func clock(_ seconds: Double) -> String {
        seconds.isFinite ? AVSyncWords.clock(min(max(seconds, 0), 1e9)) : "?"
    }

    /// A length of time in words: "0.8 s", "4 s", "42 s", then a clock ("12:05").
    static func span(_ seconds: Double) -> String {
        guard seconds.isFinite else { return "?" }
        if seconds >= 60 { return clock(seconds) }
        if seconds >= 10 { return String(format: "%.0f s", seconds) }
        let tenths = (seconds * 10).rounded() / 10
        return tenths == tenths.rounded() ? String(format: "%.0f s", tenths) : String(format: "%.1f s", tenths)
    }

    /// "3,742" — grouped by hand (no locale).
    static func count(_ value: Int64) -> String {
        let digits = String(value.magnitude)
        var out = ""
        for (offset, digit) in digits.enumerated() {
            if offset > 0, (digits.count - offset) % 3 == 0 { out.append(",") }
            out.append(digit)
        }
        return value < 0 ? "-" + out : out
    }

    static func bytes(_ value: Int64) -> String { count(value) + " bytes" }

    /// "1167.20 s": the raw number beside a clock time, for the evidence.
    static func length(_ seconds: Double) -> String {
        "\(clock(seconds)) (\(String(format: "%.2f", seconds)) s)"
    }

    /// "29.97 frames a second"
    static func rate(_ framesPerSecond: Double) -> String {
        String(format: "%.2f frames a second", framesPerSecond)
    }

    /// "60,000 frames a second" — a rate so large that decimals mean nothing.
    static func wholeRate(_ framesPerSecond: Double) -> String {
        count(Int64(min(framesPerSecond, 1e15).rounded())) + " frames a second"
    }

    /// "3.2 gigabits a second" (in words: a sentence never holds a slash,
    /// so a slash in one can only be a path — the sensor's rule).
    static func gigabits(_ bitsPerSecond: Double) -> String {
        String(format: "%.1f gigabits a second", bitsPerSecond / 1e9)
    }

    // MARK: ffprobe's words, without a path

    static let noReason = "ffprobe gave no reason"
    private static let maxQuotedCharacters = 160

    /// The first line ffprobe wrote, as words a person can read: its
    /// "[demuxer @ 0x…]" prefix and any path removed. A path is never shown
    /// (a sentence is stored and may be shared; identity is the digest).
    static func ffprobeWords(_ stderr: String) -> String {
        let lines = stderr.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        guard let first = lines.first(where: { !$0.isEmpty }) else { return noReason }
        let words = withoutPath(withoutLogPrefix(first)).trimmingCharacters(in: .whitespaces)
        return words.isEmpty ? noReason : String(words.prefix(maxQuotedCharacters))
    }

    /// Every line of ffprobe's stderr with its log prefix and any path
    /// removed: what a classifier may read. A path is the user's own words
    /// (a folder can be named "No Such File Yet"), never the tool's.
    static func withoutPaths(_ stderr: String) -> String {
        stderr.split(whereSeparator: \.isNewline)
            .map { withoutPath(withoutLogPrefix($0.trimmingCharacters(in: .whitespaces))) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
    }

    /// True when `text` holds a path that STARTS a word: "/Volumes/…" or
    /// "~/Movies/…" at the start, or after a space, a quote or a bracket. A
    /// slash inside a word ("30000/1001") is not a path.
    static func holdsAbsolutePath(_ text: String) -> Bool {
        let starts: Set<Character> = [" ", "'", "\"", "(", "\u{201C}", "\u{2018}"]
        var previous: Character?, beforeThat: Character?
        for character in text {
            if character == "/" {
                if previous == nil || starts.contains(previous ?? " ") { return true }
                if previous == "~", beforeThat == nil || starts.contains(beforeThat ?? " ") { return true }
            }
            beforeThat = previous
            previous = character
        }
        return false
    }

    /// `text` with its path removed when it holds one that starts a word;
    /// otherwise unchanged (another analyzer's sentence, quoted as it is).
    static func withoutAbsolutePath(_ text: String) -> String {
        holdsAbsolutePath(text) ? withoutPath(text) : text
    }

    /// "[mov,mp4,m4a,3gp,3g2,mj2 @ 0x14f6a0b70] words" → "words".
    static func withoutLogPrefix(_ line: String) -> String {
        var rest = Substring(line)
        while rest.hasPrefix("["), let close = rest.firstIndex(of: "]"), rest[..<close].contains("@ 0x") {
            rest = rest[rest.index(after: close)...].drop(while: { $0 == " " })
        }
        return String(rest)
    }

    /// Removes a path wherever it sits. A path may hold spaces and colons,
    /// so nothing between the first and the last slash can be trusted:
    /// keep the words BEFORE the token that holds the first slash, and the
    /// words AFTER the last ": " that follows the last slash (ffprobe's
    /// "<path>: <reason>"). Errs towards saying less.
    static func withoutPath(_ line: String) -> String {
        guard let firstSlash = line.firstIndex(of: "/"), let lastSlash = line.lastIndex(of: "/") else { return line }
        let before = line[..<firstSlash]
        let head = before.lastIndex(of: " ").map { String(before[..<$0]) } ?? ""
        let after = line[line.index(after: lastSlash)...]
        let tail = after.range(of: ": ", options: .backwards).map { String(after[$0.upperBound...]) } ?? ""
        let edges = CharacterSet(charactersIn: " '\"(.")
        let parts = [head.trimmingCharacters(in: edges), tail.trimmingCharacters(in: .whitespaces)]
        return parts.filter { !$0.isEmpty }.joined(separator: " ")
    }
}
