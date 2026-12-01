// IssuesStructureRulesTests.swift — the `structure` detector's rules
// (docs/design/issues.md §5), one suite per kind of answer: the issues, the
// notes, the corpus shapes that must NOT fire, and the policy.
//
// Each rule has a firing case with its sentence, and a boundary case each
// side of every threshold. Probes are literal ffprobe JSON through
// `MediaFacts.parse` (IssuesStructureFixtures.swift).

import Foundation
import Testing
@testable import VideoScanCore

private typealias P = IssuesProbe

/// Picture `v` seconds, sound `a` seconds, in a container as long as the longer.
private func lengths(_ v: Double, _ a: Double) -> String {
    let text = { (x: Double) in String(format: "%.6f", x) }
    return P.json(duration: text(max(v, a)), streams: [P.video(duration: text(v)), P.audio(duration: text(a))])
}

struct IssuesStructureRulesTests {

    // MARK: The run itself

    @Test("a sound file's run is stamped: detector, version, policy, time — and has looked and found nothing")
    func cleanRun() throws {
        let run = try P.run(P.plain())
        // v3 (Codex #417-5): ends compared on one timeline — every stored v2 row is due again.
        #expect(run.detector == "structure" && run.version == StructureDetector.version && run.version == 3)
        #expect(run.policy == "v2" && run.analyzedAt == P.now && run.summary == nil)
        #expect(run.outcome == .looked)
        #expect(run.issues.isEmpty && run.worst == nil && run.issueCount == 0)
    }

    // MARK: No movie header / cannot be read

    @Test("no movie header: broken, in the design's words, with the file size as evidence")
    func noMovieHeader() {
        let run = P.run(stderr: IssuesShapes.noHeaderStderr, size: 48_112_640)
        #expect(run.outcome == .looked && run.worst == .broken && run.issueCount == 1)
        let issue = run.issues.first
        #expect(issue?.kind == "structure.noMovieHeader")
        #expect(issue?.sentence == "No movie header: the file holds media but nothing that describes it")
        #expect(issue?.evidence == [IssueEvidence(label: "File size", value: "48,112,640 bytes")])
    }

    @Test("no movie header with a resource fork still present: says it may be recoverable, with the fork's size")
    func noMovieHeaderWithFork() {
        let issue = P.run(stderr: IssuesShapes.noHeaderStderr, size: 48_112_640, fork: 3_742).issues.first
        #expect(issue?.severity == .broken)
        #expect(issue?.sentence == "No movie header: the file holds media but nothing that describes it; "
            + "its Mac resource fork is still present (3,742 bytes): the header may be recoverable")
        #expect(issue?.evidence.last == IssueEvidence(label: "Resource fork", value: "3,742 bytes"))
    }

    @Test("an empty resource fork (0 bytes) is no fork", arguments: [Int64(0), -1])
    func emptyForkIsNoFork(fork: Int64) {
        let issue = P.run(stderr: IssuesShapes.noHeaderStderr, fork: fork).issues.first
        #expect(issue?.sentence == "No movie header: the file holds media but nothing that describes it")
        #expect(issue?.evidence.count == 1)
    }

    @Test("any other header failure: broken, quoting ffprobe's words without its prefix or the path")
    func cannotBeRead() {
        let run = P.run(stderr: IssuesShapes.otherStderr)
        #expect(run.worst == .broken && run.issueCount == 1)
        #expect(run.issues.first?.kind == "structure.unreadable")
        #expect(run.issues.first?.sentence == "Could not be read: error reading header (code 1094995529)")
    }

    @Test("when ffprobe's only line starts with the path, the words after it are quoted")
    func cannotBeReadPathFirst() {
        let run = P.run(stderr: "\n/Volumes/Synthetic Disk/a: b/clip two.avi: Invalid data found when processing input\n")
        #expect(run.issues.first?.sentence == "Could not be read: Invalid data found when processing input")
    }

    @Test("RED 11/30: a non-zero exit with no words is FAILED, not 'broken' (a silent tool is not evidence)",
          arguments: ["", "  \n\n", "/Volumes/Synthetic/x.mov"])
    func noWordsIsFailedNotBroken(stderr: String) {
        let run = P.run(stderr: stderr, status: 1)
        #expect(run.outcome == .failed(reason: "ffprobe exited 1 and gave no reason"))
        #expect(run.issues.isEmpty && run.worst == nil)
    }

    @Test("RED 11/30: 'unreadable' with a zero exit status is not a refusal: FAILED, whatever the words")
    func zeroStatusIsNotARefusal() {
        for stderr in [IssuesShapes.otherStderr, IssuesShapes.noHeaderStderr, "could not start ffprobe"] {
            let run = P.run(stderr: stderr, status: 0, fork: 3_742)
            #expect(run.outcome == .failed(reason: "the probe did not refuse the file: nothing to judge"))
            #expect(run.issues.isEmpty && run.worst == nil)
        }
    }

    @Test("an unreadable Avid media half is not applicable (the app has its own reader), never an issue")
    func avidHalfIsNotApplicable() {
        for stderr in [IssuesShapes.otherStderr, IssuesShapes.noHeaderStderr] {
            let run = P.run(stderr: stderr, avid: true)
            #expect(run.outcome == .notApplicable(reason: "an Avid media half: read by the app's own reader"))
            #expect(run.issues.isEmpty && run.worst == nil)
        }
    }

    @Test("an Avid half ffprobe CAN read is judged like any other file")
    func readableAvidHalfIsJudged() throws {
        let run = StructureDetector.run(try P.input(IssuesShapes.endApart, avid: true), now: P.now)
        #expect(run.outcome == .looked && run.worst == .significant)
    }

    // MARK: Recording cut short

    @Test("recording cut short: the timecode track describes far more than the media holds — broken")
    func cutShort() throws {
        let run = try P.run(IssuesShapes.cutShort)
        let issue = try #require(run.issue("structure.cutShort"))
        #expect(issue.severity == .broken && run.worst == .broken)
        #expect(issue.sentence == "Recording cut short: ends at 19:27; its timecode track describes 50:12")
        #expect(issue.whereSeconds == [1_167.2])
    }

    @Test("cut short needs MORE than 5 % and MORE than 2 s beyond the media", arguments: [
        (100.0, 105.0, false), (100.0, 105.1, true),     // the 5 % side
        (10.0, 12.0, false), (10.0, 12.1, true),         // the 2 s side
        (100.0, 100.0, false), (100.0, 60.0, false),     // equal, shorter
    ])
    func cutShortBoundary(media: Double, track: Double, fires: Bool) throws {
        let run = try P.run(P.json(duration: String(media), streams: [
            P.video(duration: String(media)), P.timecode(duration: String(track)),
        ]))
        #expect((run.issue("structure.cutShort") != nil) == fires)
    }

    @Test("a longer data stream that is not a timecode track (no timecode tag) is not a cut recording")
    func cutShortNeedsATimecodeTrack() throws {
        let run = try P.run(P.json(duration: "100.0", streams: [
            P.video(duration: "100.0"), P.timecode(duration: "900.0", tag: nil),
        ]))
        #expect(run.faults.isEmpty)
    }

    // MARK: Unfinished header

    @Test("unfinished header: 150 frames described in a file that states 19:27 — significant")
    func unfinishedHeader() throws {
        let issue = try #require(try P.run(IssuesShapes.cutShort).issue("structure.unfinishedHeader"))
        #expect(issue.severity == .significant)
        #expect(issue.sentence == "The header was never finished (it describes 150 frames; the file runs 19:27): "
            + "the recording was interrupted")
    }

    @Test("unfinished needs the frames to cover UNDER half the stated length, and a stated length of 10 s or more",
          arguments: [
              (1_250, "100.0", false), (1_249, "100.0", true),   // 25 fps: 50.0 s vs 49.96 s of 100
              (10, "9.9", false), (10, "10.0", true),            // too short to judge / just long enough
          ])
    func unfinishedBoundary(frames: Int, stated: String, fires: Bool) throws {
        let run = try P.run(P.json(duration: stated, streams: [P.video(frames: frames, r: "25/1", duration: stated)]))
        #expect((run.issue("structure.unfinishedHeader") != nil) == fires)
    }

    @Test("a junk stated rate falls back to the average rate; no usable rate, no frame count: no judgement")
    func unfinishedRateFallback() throws {
        func run(r: String, avg: String, frames: Int?) throws -> Bool {
            let json = P.json(duration: "100.0", streams: [P.video(frames: frames, r: r, avg: avg, duration: "100.0")])
            return try P.run(json).issue("structure.unfinishedHeader") != nil
        }
        #expect(try run(r: "90000/1", avg: "25/1", frames: 100))          // 4 s of 100 by the average rate
        #expect(try run(r: "90000/1", avg: "25/1", frames: 2_400) == false)
        #expect(try run(r: "0/0", avg: "0/0", frames: 100) == false)
        #expect(try run(r: "25/1", avg: "25/1", frames: nil) == false)
    }

    // MARK: Picture and sound end apart

    @Test("picture ends 42 s before the sound: significant, and it says which ends first")
    func endApartPictureFirst() throws {
        let run = try P.run(IssuesShapes.endApart)
        let issue = try #require(run.issue("structure.endApart"))
        #expect(issue.severity == .significant && run.worst == .significant && run.issueCount == 1)
        #expect(issue.sentence == "The picture ends 42 s before the sound")
        #expect(issue.whereSeconds == [60])
    }

    @Test("sound ends first: the sentence turns round; 5 s or less is minor")
    func endApartSoundFirst() throws {
        let issue = try #require(try P.run(lengths(63, 60)).issue("structure.endApart"))
        #expect(issue.severity == .minor)
        #expect(issue.sentence == "The sound ends 3 s before the picture")
    }

    @Test("a long gap reads as a clock time")
    func endApartLongGap() throws {
        let issue = try #require(try P.run(lengths(3_000, 3_725)).issue("structure.endApart"))
        #expect(issue.sentence == "The picture ends 12:05 before the sound")
    }

    @Test("apart means MORE than max(0.5 s, 1 % of the longer); significant means MORE than 5 s", arguments: [
        (8.0, 8.5, nil), (8.0, 8.6, IssueSeverity.minor),            // the 0.5 s side
        (1_000.0, 1_010.0, nil), (1_000.0, 1_012.0, .significant),   // the 1 % side
        (60.0, 65.0, .minor), (60.0, 65.1, .significant),            // the severity step
        (6.0, 6.1, nil),                                             // a 0.1 s clock difference
    ] as [(Double, Double, IssueSeverity?)])
    func endApartBoundary(picture: Double, sound: Double, severity: IssueSeverity?) throws {
        #expect(try P.run(lengths(picture, sound)).issue("structure.endApart")?.severity == severity)
        #expect(try P.run(lengths(sound, picture)).issue("structure.endApart")?.severity == severity)
    }

    @Test("a length that is not stated (or is zero) is not compared")
    func endApartNeedsBothStated() throws {
        let noSound = P.json(duration: "60.0", streams: [P.video(duration: "60.0"), P.audio(duration: nil)])
        let zero = P.json(duration: "60.0", streams: [P.video(duration: "60.0"), P.audio(duration: "0.000000")])
        #expect(try P.run(noSound).faults.isEmpty)
        #expect(try P.run(zero).faults.isEmpty)
    }

    // Codex #417 finding 5: a stream's LENGTH is not where it ENDS. The ends are compared on the file's one
    // timeline: start_time + stated length per stream; when that cannot be known, nothing is claimed.

    @Test("RED #417-5: picture 0–60 s, sound 10–60 s (starts late, ends WITH the picture) is not 'ending apart'")
    func lateStartEndingTogetherIsNotApart() throws {
        let run = try P.run(P.json(duration: "60.000000", streams: [
            P.video(duration: "60.000000", start: "0.000000"), P.audio(duration: "50.000000", start: "10.000000"),
        ]))
        #expect(run.issue("structure.endApart") == nil, "\(run.issues.map(\.sentence))")
        #expect(run.issue("structure.soundStartsLate") != nil, "the late start is still a note")
    }

    @Test("RED #417-5: sound that truly ends early is still apart — measured from where each stream starts")
    func endsComparedOnOneTimeline() throws {
        // Sound 5–45 s (ends 45), picture 0–60 s: the sound ends 15 s early, although the lengths differ by 20.
        let run = try P.run(P.json(duration: "60.000000", streams: [
            P.video(duration: "60.000000", start: "0.000000"), P.audio(duration: "40.000000", start: "5.000000"),
        ]))
        let issue = try #require(run.issue("structure.endApart"))
        #expect(issue.sentence == "The sound ends 15 s before the picture")
        #expect(issue.whereSeconds == [45])
        #expect(issue.evidence.contains(IssueEvidence(label: "Sound ends at", value: "0:45 (45.00 s)")))
        #expect(issue.evidence.contains(IssueEvidence(label: "Picture ends at", value: "1:00 (60.00 s)")))
    }

    @Test("RED #417-5: a transport stream's start offset is shared: ends compared on its timeline, 'where' from its start")
    func transportStreamOffset() throws {
        // AVCHD shape: picture 1.4667 + 20 = 21.4667; sound 1.4453 + 11.8613 = 13.3067 → ends 8.16 s early.
        let run = try P.run(P.json(format: "mpegts", duration: "20.021334", streams: [
            P.video(duration: "20.000000", start: "1.466667"), P.audio(duration: "11.861333", start: "1.445333"),
        ]))
        let issue = try #require(run.issue("structure.endApart"))
        #expect(issue.sentence == "The sound ends 8.2 s before the picture")
        let at = try #require(issue.whereSeconds?.first)
        #expect(abs(at - 11.8613) < 0.001, "where = the sound's end less the clock's start (1.4453): \(at)")
    }

    @Test("RED #417-5: when a stream's start is not stated, where it ends is unknown: no claim", arguments: [
        (nil, "0.000000"), ("0.000000", nil), ("nan", "0.000000"),
    ] as [(String?, String?)])
    func unknownStartMakesNoClaim(pictureStart: String?, soundStart: String?) throws {
        let run = try P.run(P.json(duration: "60.000000", streams: [
            P.video(duration: "60.000000", start: pictureStart), P.audio(duration: "40.000000", start: soundStart),
        ]))
        #expect(run.issue("structure.endApart") == nil, "\(run.issues.map(\.sentence))")
    }

    @Test("RED #417-5: Matroska's DURATION tag on a stream that does not start at 0 is ambiguous (end or length): no claim")
    func matroskaTagWithLateStartMakesNoClaim() throws {
        // ffmpeg writes the stream's END there (sound from 5 s: DURATION 20.021); other writers its length.
        func tagged(_ tag: String, start: String) -> String {
            #"{"codec_type": "audio", "codec_name": "aac", "start_time": "\#(start)", "tags": {"DURATION": "\#(tag)"}}"#
        }
        let video = #"{"codec_type": "video", "codec_name": "ffv1", "start_time": "0.000000", "tags": {"DURATION": "00:00:20.000000000"}}"#
        let late = try P.run(P.json(format: "matroska,webm", duration: "20.021", streams: [video, tagged("00:00:20.021000000", start: "5.000000")]))
        #expect(late.issue("structure.endApart") == nil)
        let lateShort = try P.run(P.json(format: "matroska,webm", duration: "20.0", streams: [video, tagged("00:00:12.000000000", start: "5.000000")]))
        #expect(lateShort.issue("structure.endApart") == nil, "8 s or 3 s apart cannot be told: say nothing")
        // From 0 both readings agree: 12 s of sound under 20 s of picture is apart.
        let early = try P.run(P.json(format: "matroska,webm", duration: "20.0", streams: [video, tagged("00:00:12.000000000", start: "0.000000")]))
        #expect(early.issue("structure.endApart")?.sentence == "The sound ends 8 s before the picture")
    }

    @Test("an unfinished header whose picture and sound STATE the same length is not also 'ending apart'")
    func unfinishedIsNotAlsoApart() throws {
        let run = try P.run(IssuesShapes.cutShort)
        #expect(run.issue("structure.endApart") == nil)
        #expect(run.faults.map(\.kind) == ["structure.cutShort", "structure.unfinishedHeader"])
    }

    // MARK: Impossible timing

    @Test("60,000 frames a second from count ÷ length: broken")
    func impossibleFrameRate() throws {
        let run = try P.run(IssuesShapes.impossible)
        let issue = try #require(run.issue("structure.impossibleTiming"))
        #expect(issue.severity == .broken)
        #expect(issue.sentence == "Broken timing: 60,000 frames a second")
    }

    @Test("impossible means count ÷ length OVER 240", arguments: [(2_400, false), (2_401, true)])
    func impossibleFrameRateBoundary(frames: Int, fires: Bool) throws {
        let run = try P.run(P.json(duration: "10.0", streams: [P.video(frames: frames, r: "240/1", duration: "10.0")]))
        #expect((run.issue("structure.impossibleTiming") != nil) == fires)
    }

    @Test("never from the stated rate text alone: 90000/1 with no frame count is not an issue")
    func impossibleNeverFromRateText() throws {
        let run = try P.run(P.json(duration: "10.0", streams: [P.video(r: "90000/1", avg: "90000/1", duration: "10.0")]))
        #expect(run.faults.isEmpty)
    }

    @Test("a bit rate over 2 Gb/s, on the container or a stream: broken", arguments: [
        ("2000000000", nil, false), ("2000000001", nil, true), (nil, "2000000000", false), (nil, "3200000000", true),
    ] as [(String?, String?, Bool)])
    func impossibleBitRate(container: String?, stream: String?, fires: Bool) throws {
        let run = try P.run(P.json(duration: "10.0", bitRate: container, streams: [
            P.video(frames: 300, duration: "10.0", bitRate: stream),
        ]))
        #expect((run.issue("structure.impossibleTiming") != nil) == fires)
        #expect(run.worst == (fires ? .broken : nil))
    }

    @Test("RED 11/30: a bit rate over a stated length under 1 s is not a bit rate (1,948.8 Gb/s from 11 µs)", arguments: [
        ("0.000011", false), ("0.999", false), ("1.0", true),
    ])
    func impossibleBitRateNeedsALength(seconds: String, fires: Bool) throws {
        // The container's rate is judged against the container's length, a stream's against the stream's.
        let container = try P.run(P.json(duration: seconds, bitRate: "1948790545454", streams: [
            P.video(duration: "60.0"), P.audio(duration: "60.0"),
        ]))
        let stream = try P.run(P.json(duration: "60.0", streams: [
            P.video(duration: seconds, bitRate: "1948790545454"), P.audio(duration: seconds),
        ]))
        #expect((container.issue("structure.impossibleTiming") != nil) == fires)
        #expect((stream.issue("structure.impossibleTiming") != nil) == fires)
    }

    @Test("RED 11/30: a file with no picture and no sound stream is NOT APPLICABLE — an outcome, never an issue")
    func noPictureOrSoundIsNotApplicable() throws {
        // The survey's case: a project file ffprobe takes for MPEG, one 'unknown' stream, 11 µs, 1,948.8 Gb/s.
        let unknown = #"{"codec_type": "video", "codec_name": "unknown", "duration": "0.000011", "disposition": {"attached_pic": 1}}"#
        let data = #"{"codec_type": "data", "duration": "0.000011"}"#
        for streams in [[], [data], [unknown], [P.timecode(duration: "600.0")]] {
            let run = try P.run(P.json(format: "mpeg", duration: "0.000011", bitRate: "1948790545454", streams: streams))
            #expect(run.outcome == .notApplicable(reason: "no picture or sound"))
            #expect(run.issues.isEmpty && run.worst == nil)
        }
    }

    @Test("RED 11/30 (second run): a lone stream whose codec ffprobe cannot name is not a picture or a sound")
    func unnamedCodecIsNotMedia() throws {
        // The project file as ffprobe really reports it: one 'video' stream, codec unknown, NOT an attached picture.
        for codec in ["unknown", "none", nil] as [String?] {
            let name = codec.map { #", "codec_name": "\#($0)""# } ?? ""
            let stream = #"{"codec_type": "video"\#(name), "duration": "0.000011"}"#
            let run = try P.run(P.json(format: "mpeg", duration: "0.000011", bitRate: "1948790545454", streams: [stream]))
            #expect(run.outcome == .notApplicable(reason: "no picture or sound"))
            #expect(run.issues.isEmpty)
        }
        // A named stream beside an unnamed one is still a recording.
        let unnamed = #"{"codec_type": "video", "codec_name": "unknown", "duration": "60.0"}"#
        #expect(try P.run(P.json(duration: "60.0", streams: [unnamed, P.audio(duration: "60.0")])).outcome == .looked)
    }

    @Test("sound alone, or picture alone, IS applicable")
    func onePictureOrSoundIsEnough() throws {
        #expect(try P.run(P.json(duration: "60.0", streams: [P.audio(duration: "60.0")])).outcome == .looked)
        #expect(try P.run(P.json(duration: "60.0", streams: [P.video(duration: "60.0")])).outcome == .looked)
    }

    @Test("the bit-rate sentence gives the rate")
    func impossibleBitRateSentence() throws {
        let issue = try #require(try P.run(IssuesShapes.impossibleBitRate).issue("structure.impossibleTiming"))
        #expect(issue.sentence == "Broken timing: a bit rate of 3.2 gigabits a second")
    }

    // MARK: Order and robustness

    @Test("issues are ordered worst first, then in the design's table order; notes last")
    func order() throws {
        // Sound 3 s short (minor), timecode track far longer (broken), impossible bit rate (broken), 2 sound tracks (note).
        let run = try P.run(P.json(duration: "63.0", bitRate: "3200000000", streams: [
            P.video(frames: 1_890, r: "30/1", duration: "63.0"), P.audio(duration: "60.0"), P.audio(duration: "60.0"),
            P.timecode(duration: "600.0"),
        ]))
        #expect(run.issues.map(\.kind) == ["structure.cutShort", "structure.impossibleTiming", "structure.endApart",
                                           "structure.soundTracks"])
        #expect(run.worst == .broken && run.issueCount == 3)
    }

    @Test("numbers that are not numbers (nan, inf, negative, absurd) never trap and never make an issue",
          arguments: ["nan", "inf", "-inf", "-5.0", "1e300"])
    func nonFinite(value: String) throws {
        let run = try P.run(P.json(duration: value, bitRate: "nan", streams: [
            P.video(frames: 300, r: "\(value)/1", avg: "0/0", duration: value, start: value),
            P.audio(duration: value, start: value), P.timecode(duration: value),
        ]))
        #expect(run.outcome == .looked)
        for issue in run.issues { #expect(!issue.sentence.contains("nan") && !issue.sentence.contains("inf")) }
    }
}

struct IssuesStructureNotesTests {

    @Test("a reference movie: a QuickTime file under 1 MB that states a minute or more — a note, not an issue")
    func referenceMovie() throws {
        let run = try P.run(P.plain(seconds: "300.0", frames: nil), size: 4_096)
        #expect(run.worst == nil && run.issueCount == 0)
        #expect(run.notes.map(\.sentence) == ["A reference movie: its media is in another file"])
        #expect(run.notes.first?.kind == "structure.referenceMovie")
    }

    @Test("a reference movie's header DOES describe megabits it does not hold (its sample tables are all there): still a note")
    func referenceMovieStatesItsMedia() throws {
        // Survey 11/30: all 49 reference movies state far more than 10× their size — 166 KB describing
        // 212 MB (6 Mb/s for 283 s) is the ordinary shape, and ffprobe's trace shows an alias data
        // reference to another file. Size against stated media cannot tell "elsewhere" from "missing".
        let run = try P.run(P.json(duration: "283.513333", bitRate: "4684", streams: [
            P.audio(duration: "283.440000", bitRate: "128522"), P.video(duration: "283.513333", bitRate: "5962884"),
        ]), size: 165_999)
        #expect(run.faults.isEmpty && run.worst == nil)
        #expect(run.notes.map(\.kind) == ["structure.referenceMovie"])
    }

    @Test("reference movie boundaries: size, stated length, container", arguments: [
        (P.mov, Int64(999_999), "60.0", true), (P.mov, 1_000_000, "60.0", false),
        (P.mov, 999_999, "59.9", false), ("avi", 4_096, "300.0", false), ("matroska,webm", 4_096, "300.0", false),
    ])
    func referenceBoundary(format: String, size: Int64, seconds: String, fires: Bool) throws {
        let json = P.json(format: format, duration: seconds, streams: [P.video(duration: seconds)])
        #expect((try P.run(json, size: size).issue("structure.referenceMovie") != nil) == fires)
    }

    @Test("RED 11/30: no variable-frame-rate note at all (it fired on 1,401 of 5,050 files: noise)", arguments: [
        (P.mov, "30/1", "293/10"), (P.mov, "60000/1001", "2903/100"), ("dv", "30/1", "25/1"), ("matroska,webm", "60/1", "24/1"),
    ])
    func noVariableFrameRateNote(format: String, r: String, avg: String) throws {
        let run = try P.run(P.json(format: format, duration: "60.0", streams: [P.video(r: r, avg: avg, duration: "60.0")]))
        #expect(run.issues.isEmpty)
    }

    @Test("sound starts 0.25 s after the picture: a note with the offset")
    func soundStartsLate() throws {
        let run = try P.run(P.json(duration: "60.0", streams: [
            P.video(duration: "60.0"), P.audio(duration: "60.0", start: "0.250000"),
        ]))
        #expect(run.notes.map(\.sentence) == ["Sound starts 0.25 s after the picture"])
        #expect(run.notes.first?.kind == "structure.soundStartsLate" && run.worst == nil)
    }

    @Test("late means MORE than 45 ms after the picture; early, unstated or MPEG-TS is no note", arguments: [
        (P.mov, "0.000000", "0.045000", false), (P.mov, "0.000000", "0.046000", true),
        (P.mov, "1.000000", "1.040000", false), (P.mov, "1.000000", "1.250000", true),
        (P.mov, "0.250000", "0.000000", false), ("mpegts", "1.033367", "1.400000", false),
        (P.mov, nil, "0.250000", false), (P.mov, "0.000000", nil, false),
    ] as [(String, String?, String?, Bool)])
    func soundStartsLateBoundary(format: String, picture: String?, sound: String?, fires: Bool) throws {
        let run = try P.run(P.json(format: format, duration: "60.0", streams: [
            P.video(duration: "60.0", start: picture), P.audio(duration: "60.0", start: sound),
        ]))
        #expect((run.issue("structure.soundStartsLate") != nil) == fires)
    }

    @Test("more than one sound track: a note that only the first is checked", arguments: [1, 2, 17])
    func soundTracks(count: Int) throws {
        let streams = [P.video(duration: "60.0")] + (0..<count).map { _ in P.audio(duration: "60.0") }
        let run = try P.run(P.json(duration: "60.0", streams: streams))
        #expect(run.notes.map(\.sentence) == (count > 1 ? ["\(count) sound tracks: only the first is checked"] : []))
        #expect(run.worst == nil)
    }

    @Test("a slideshow (under one frame a second on average) is a note that says how often the still changes")
    func slideshow() throws {
        let run = try P.run(IssuesShapes.slideshow)
        #expect(run.faults.isEmpty)
        #expect(run.notes.map(\.sentence) == ["Slideshow: a still every 4 s"])
        #expect(run.notes.first?.kind == "structure.slideshow")
    }

    @Test("slideshow means an average rate UNDER 1", arguments: [("1/1", false), ("99/100", true), ("0/0", false)])
    func slideshowBoundary(avg: String, fires: Bool) throws {
        let run = try P.run(P.json(duration: "60.0", streams: [P.video(r: avg, avg: avg, duration: "60.0")]))
        #expect((run.issue("structure.slideshow") != nil) == fires)
    }
}

/// The header survey's false alarms (design §5, "learned the hard way"):
/// shapes that two crude passes flagged and a hand check cleared.
struct IssuesStructureFalseAlarmTests {

    @Test("raw DV with a junk stated frame rate: nothing at all")
    func rawDV() throws {
        #expect(try P.run(IssuesShapes.rawDV).issues.isEmpty)
    }

    @Test("AVCHD .MTS: a 1.1 s start offset and field rate vs frame rate: nothing at all")
    func avchd() throws {
        #expect(try P.run(IssuesShapes.avchd).issues.isEmpty)
    }

    @Test("a Live Photo style clip (stated 59.94, average 29.03): nothing at all")
    func livePhoto() throws {
        #expect(try P.run(IssuesShapes.livePhoto).issues.isEmpty)
    }

    @Test("the same Live Photo shape at length: frames cover the file by the average rate, so not unfinished")
    func longVariableRateClip() throws {
        // 20 s at an average 29.03 fps = 580 frames; by the stated 59.94 they would cover 9.7 s — under half.
        let run = try P.run(P.json(duration: "20.0", streams: [
            P.video(frames: 580, r: "60000/1001", avg: "2903/100", duration: "20.0"), P.audio(duration: "20.0"),
        ]))
        #expect(run.faults.isEmpty)
    }

    @Test("a 0.1 s length difference on a short clip: nothing at all")
    func shortClip() throws {
        #expect(try P.run(IssuesShapes.shortClip).issues.isEmpty)
    }

    @Test("a slideshow (220 frames, 874 s, 0.25 fps average): the count and the length agree, so not unfinished")
    func slideshow() throws {
        let run = try P.run(IssuesShapes.slideshow)
        #expect(run.faults.isEmpty && run.worst == nil)
    }

    @Test("a stray thumbnail stream (3 JPEG frames in 33 µs, so a 60 Gb/s 'bit rate') is not the movie's timing")
    func thumbnailStreamBitRate() throws {
        // Survey, 2026-11-30: a second, non-default MJPEG picture stream that is NOT flagged attached_pic.
        let thumbnails = #"{"codec_type": "video", "codec_name": "mjpeg", "r_frame_rate": "90000/1", "#
            + #""avg_frame_rate": "90000/1", "nb_frames": "3", "duration": "0.000033", "bit_rate": "60773760000"}"#
        let run = try P.run(P.json(duration: "26.452", bitRate: "1256635", streams: [
            P.video(frames: 791, duration: "26.405", bitRate: "1013738"), thumbnails,
            P.audio(duration: "26.452", bitRate: "129329"),
        ]))
        #expect(run.issues.isEmpty)
    }

    @Test("an impossible bit rate on the first SOUND stream still counts")
    func soundStreamBitRate() throws {
        let run = try P.run(P.json(duration: "60.0", streams: [
            P.video(duration: "60.0"), P.audio(duration: "60.0", bitRate: "2000000001"),
        ]))
        #expect(run.issue("structure.impossibleTiming")?.severity == .broken)
    }

    @Test("cover art is not a picture track: an mp3 with album art has no picture to compare or judge")
    func coverArt() throws {
        let art = #"{"codec_type": "video", "codec_name": "mjpeg", "r_frame_rate": "90000/1", "avg_frame_rate": "0/0", "#
            + #""nb_frames": "1", "duration": "0.040000", "disposition": {"attached_pic": 1}}"#
        let run = try P.run(P.json(format: "mp3", duration: "215.0", streams: [P.audio(duration: "215.0", codec: "mp3"), art]))
        #expect(run.issues.isEmpty)
    }
}

struct IssuesStructurePolicyTests {

    @Test("version 2 IS these defaults: change one, or add a field, and bump the version")
    func defaultsArePinned() {
        let p = StructurePolicy.default
        #expect(StructurePolicy.currentVersion == 2 && p.version == 2 && p.identity == "v2")
        let values = StructurePolicy.fields.map { "\($0.name)=\(p[keyPath: $0.path])" }
        #expect(values == [
            "cutShortMinSeconds=2.0", "cutShortMinFraction=0.05", "unfinishedMaxFraction=0.5",
            "unfinishedMinStatedSeconds=10.0", "endApartMinSeconds=0.5", "endApartMinFraction=0.01",
            "endApartSignificantSeconds=5.0", "impossibleFramesPerSecond=240.0",
            "impossibleBitsPerSecond=2000000000.0", "bitRateMinStatedSeconds=1.0", "referenceMaxBytes=1000000.0",
            "referenceMinSeconds=60.0", "soundLateMinSeconds=0.045", "slideshowMaxFramesPerSecond=1.0",
        ])
    }

    @Test("every threshold is in the fields table (a field left out would be missing from the identity)")
    func everyFieldIsListed() {
        let doubles = Mirror(reflecting: StructurePolicy.default).children.filter { $0.value is Double }
        #expect(Set(doubles.compactMap(\.label)) == Set(StructurePolicy.fields.map(\.name)))
        #expect(doubles.count == StructurePolicy.fields.count)
    }

    @Test("a changed policy has its own identity, and the run carries it")
    func identity() throws {
        var p = StructurePolicy.default
        p.endApartSignificantSeconds = 60
        #expect(p.identity != "v2" && p.identity.hasPrefix("v2[") && p.identity.contains("endApartSignificantSeconds=60.0"))
        let run = StructureDetector.run(try P.input(IssuesShapes.endApart), policy: p, now: P.now)
        #expect(run.policy == p.identity)
        #expect(run.worst == .minor, "42 s apart is minor under a 60 s bar: the policy is what judges")
    }
}
