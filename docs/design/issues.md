# Issues: every problem any analyzer finds in a file, in one list

Status: in flight — 2026-11-30. Stages 1–3 built (verb, Inspector section, `issue_runs` / schema 18); stage 4 (column, background pass) in review; stage 5 not built. Parts SG (Sound Grade) and AV (A/V sync against an original) are folded in below (one doc per subsystem).

*Design, 2026-11-30. Ruling: DECISIONS 2026-11-29 ("Issues"), 2026-11-30 (the table, §6). Everything the detectors say is PRELIMINARY until Rick declares a version checked.*

## 1. What it is

An archivist tells you what is wrong with an item before you share it. For each content (whole-file SHA-256), Issues is one list of every problem any detector found, each in words with its numbers, coloured by how bad it is, plus a line saying which checks have run. Its uses: do not share a flawed file; find the clean copy; decide what to re-digitize.

It is not a gate and not a probability. It never changes a file. It does not replace Check Media's report card (a deep, on-demand look at one file); it is the cheap standing answer for every file, and Check Media's problems are one of its sources.

## 2. Words and colours

| Severity | Colour | Means | Examples |
|---|---|---|---|
| `broken` | red | The file cannot be used as it is. | No movie header; cannot be read; recording cut short. |
| `significant` | orange | Usable, clearly flawed. | Many dropouts or timing jumps; picture ends 42 s before the sound; sound grade C. |
| `minor` | yellow | Usable; you should know. | One side only (Balance Audio fixes it); hum; sound grade B findings. |
| `note` | secondary text | A fact, not a fault. | Mono; quiet (−44 LUFS); trimmed by an edit list; one 33 ms dropout at 12:03; slideshow. |

Notes are shown under the issues, never counted, never coloured. The Sound Quality letter (A/B/C) stays as it is and is shown on the sound group's header; Sound Sync stays separate (DECISIONS 2026-11-29).

## 3. Shape (pure, in VideoScanCore/Issues)

```swift
public struct MediaIssue: Codable, Sendable, Equatable {
    public var kind: String            // open: "sound.dropouts", "structure.cutShort" — unknown kinds still display
    public var severity: IssueSeverity // note | minor | significant | broken (open enum, decodes unknown as note)
    public var sentence: String        // "Recording cut short: ends at 19:27; its timecode track describes 50:12"
    public var evidence: [IssueEvidence] // label + value pairs: the numbers behind the sentence
    public var whereSeconds: [Double]? // places to jump to
    public var fix: String?            // the verb that repairs it, when there is one ("Balance Audio")
}

public struct DetectorRun: Codable, Sendable, Equatable {
    public var detector: String        // "sound", "structure", "checkMedia", later "sync", "picture"
    public var version: Int            // the detector's own version
    public var policy: String          // its policy identity ("v2")
    public var outcome: Outcome        // looked | notApplicable(reason) | failed(reason)
    public var summary: String?        // short sortable value: sound "B"
    public var issues: [MediaIssue]
    public var analyzedAt: Date
}
```

(For Rick: `DetectorRun` ≈ a struct with a vector of findings and the detector's version stamp; the "list" for a file is the concatenation of its runs.)

A detector is a pure function from measurements to a `DetectorRun`. The measuring (ffprobe, the sound decode) stays where it is today.

**"Which checks ran"** is the list of runs: "Checked: sound (v2), structure (v1). Not checked: picture." A file nothing has looked at reads "Not checked yet", never "No issues".

## 4. Detectors (first three)

| Detector | Input | Cost | Finds |
|---|---|---|---|
| `structure` v1 | the header probe (`MediaFacts`, one ffprobe, ~0.1 s) + a stat of the resource fork | none | rules in §5 |
| `sound` v2 | Sound Grade's one decode (`SoundGradeReport`) | ~1 s per minute of sound | every Sound Grade finding (minor → yellow, major → orange), facts → notes; silent throughout → "No sound", yellow |
| `checkMedia` v1 | a stored report card, when one exists | none (already measured) | each `problem` → orange/red, each `warning` → yellow (repeated frames, freeze, decode stops…) |

Later: `sync` (Sound Sync structure evidence, then the lip-sync network), `picture` (repeated frames and freezes measured in the background rather than only on demand).

## 5. Structure rules v1 (from the header survey of 6,029 files, 11/29–30)

Two crude passes produced 3,400 hits, nearly all false; these are what survived a hand check. Each is a RED test on a synthetic file first.

| Rule | Severity | Sentence | Seen in the corpus |
|---|---|---|---|
| No movie header (`moov atom not found`) | broken | "No movie header: the file holds media but nothing that describes it" + "its Mac resource fork is still present (3,742 bytes): the header may be recoverable" when it is | 6 files; three are 1998 classic-Mac QuickTime movies, one still has its fork |
| Cannot be read (ffprobe ran, exited non-zero and said why; not an Avid half, which has its own reader) | broken | "Could not be read: <ffprobe's words>" | 1 |
| Recording cut short: timecode track at least 5 % and 2 s longer than the media | broken | "Recording cut short: ends at 19:27; its timecode track describes 50:12" | 3 |
| Unfinished header: frame count × frame length under half the stated length | significant | "The header was never finished (it describes 150 frames; the file runs 19:27): the recording was interrupted" | the same 3 |
| Picture and sound END apart (start_time + stated length, on the container's clock; unknown start = no claim; Codex #417-5, structure v3) by more than max(0.5 s, 1 %) | significant over 5 s, else minor | "The picture ends 42 s before the sound" | 12 |
| Impossible timing: frame rate from count ÷ length over 240 fps, or bit rate over 2 Gb/s on the container, first picture or first sound stream, each only when it states a length of 1 s or more | broken | "Broken timing: 60,000 frames a second" (#543) | 1 |
| Reference movie (a QuickTime file under 1 MB that states a minute or more) | note | "A reference movie: its media is in another file" | 49 |
| Protected (DRM) | note | "Protected: cannot be read without its licence" | 13 |
| Notes only | note | sound starts 0.25 s after the picture; 17 sound tracks (only the first is checked); slideshow. (Not built: trimmed by an edit list, Protected — the header probe does not report either.) | 84 |

Not issues, learned the hard way: variable frame rate on Live Photos, AVCHD and raw DV; the junk frame rate ffprobe reports for raw DV; AVCHD's fixed start offset; a 0.1 s clock difference on a short clip; low frame rates.

Structure v2 (2026-11-30, after the first run on all 6,029 files):
- **A tool failure is never a verdict.** A probe that could not start, timed out, was killed, or exited non-zero without a word is the outcome `failed` with its reason — no issue. (The first run called 341 ordinary files "broken" because the survey driver leaked two file descriptors a probe and ran out at file 5,109.)
- **No picture and no sound stream** (a project file, a sidecar, cover art alone) is the outcome `notApplicable: no picture or sound`, not an issue. One such file read "1,948.8 gigabits a second" from 2.7 MB over a stated 11 µs.
- **No variable-frame-rate note**: it fired on 1,401 of 5,050 files.
- **Size against described media cannot tell a reference movie from a truncated file.** A reference movie's header holds its whole sample table, so its streams state megabits the file does not hold: all 49 in the corpus describe more than 10× their size, and ffprobe's trace shows an alias data reference to another file in every one (a 166 KB file describing 212 MB is the ordinary shape). A "most of it is missing" rule on that ratio would be wrong 49 times out of 49; it needs the data reference itself (`dref`), which the header probe does not report.

## 6. Storage — APPROVED 2026-11-30, built (replaces `sound_grades`; schema 18 in one bump with `av_sync_results`, already approved)

```sql
-- One row per content per detector: what that detector found, and with which version.
CREATE TABLE issue_runs (
  digest            TEXT NOT NULL REFERENCES content(digest) ON DELETE RESTRICT,
  detector          TEXT NOT NULL,                        -- 'sound', 'structure', 'checkMedia', …
  detector_version  INTEGER NOT NULL CHECK (detector_version >= 1),
  policy            TEXT NOT NULL,                        -- the detector's policy identity
  outcome           TEXT NOT NULL CHECK (outcome IN ('looked','notApplicable','failed')),
  worst             TEXT CHECK (worst IN ('minor','significant','broken')),  -- NULL: no issue
  issue_count       INTEGER NOT NULL DEFAULT 0 CHECK (issue_count >= 0),     -- notes are not counted
  summary           TEXT,                                 -- sound: 'A' / 'B' / 'C'
  attempts          INTEGER NOT NULL DEFAULT 1 CHECK (attempts >= 1),
  report            TEXT NOT NULL,                        -- DetectorRun JSON (issues, evidence, the detector's numbers)
  analyzed_at       INTEGER NOT NULL,
  PRIMARY KEY (digest, detector)
) STRICT;
CREATE INDEX issue_runs_worst ON issue_runs(worst) WHERE worst IS NOT NULL;
```

Why one row per (content, detector) and not one per content: each detector re-runs on its own when its version changes, and a slow detector never blocks a fast one. Why `worst`, `issue_count`, `summary` as columns: the table column sorts and filters, and Hallie can count ("how many files are cut short?") without parsing JSON. Rows are replaced, never deleted (a newer version's run overwrites the older one for the same key). Identity is the digest, so a second copy shares the result and is never re-analyzed. Writes go through `commitSideTables` (a new `.issues` side table) from one `IssueStore`; no new `VideoRecord` field. Data-risk class: it writes only its own table, but it is a catalog writer, so it ships the catalog-writer test set (rule 8) and gets a Codex pass.

Needs re-analysis when: no row; or the row's `detector_version` is lower than the build's; or `failed` with fewer than 3 attempts at this version (the `AudioFingerprintBackfill.need` pattern).

## 7. Preliminary until checked

Each detector has `version` (bumped on any change to what it measures or how it judges) and the build holds one small table, `IssueDetectors.checkedThrough: [detector: version]`, empty today. A run is **checked** when its version is at or under the declared one; otherwise the UI says **preliminary** beside it. Rick declaring "sound is right" is a DECISIONS line plus that constant; that version is "1.0" in his words. A change after that bumps the version, and results go back to preliminary until he says so again.

## 8. Where it shows

1. **Inspector**: an "Issues" section first, above Dossier. Header: the worst colour as a dot, the count, and "preliminary" while it is. Rows: one per issue, coloured, with its fix verb as a button where there is one; notes under a "Notes" disclosure; last line "Checked: …".
2. **Get Info**: the same list above the report card.
3. **Catalog table**: an "Issues" column — coloured dot and count, sortable by worst then count (key on `issue_runs`, O(1) per row from a store, never from a view body). **Built (stage 4):** the last column of the linear and the folder table; grey dot = every detector that ran looked and found none; a HOLLOW grey dot = none found but a detector could not check (Rick 2026-11-30; the tooltip names it, and it sorts after the clean files); a dash = nothing could look (the tooltip says why); blank = not checked; blank with "stored results could not be read" while the store is not known — the Inspector and Get Info say the same for the same digest (one rule, `IssueRunStore.knows`). The cell is the Inspector's list (stored runs with the record's current report card); the sort order follows the stored runs. Always shown (the table has no column hiding). The sort key is one Int a checked content (`IssueSortKeyBoard`), rewritten only for the contents a commit touched.
4. **A corpus view** (later): every file with issues, grouped by kind — the list Rick works through, and what Hallie answers from.
5. **Right-click ▸ Analyze ▸ Check for Issues** (replaces "Check Sound Quality"): always runs again, all detectors, as one MFO job.

## 9. Stages

1. Core `Issues/` types + the `structure` detector's rules, test-first (pure; no storage). Sound and Check Media adapters.
2. The verb and the Inspector / Get Info section from session memory, marked preliminary. The M4 corpus lane `sound`/`issues` with pinned hand-picked cases.
3. `issue_runs` + `IssueStore` (after approval): catalog-writer test set, Codex pass.
4. The column; the background cycler (`AnalyzeCycler.issues`, the backfill "need" rule). **Built 2026-11-30:** `IssuesBackgroundJob` — the Analyze panel's "Issues" row, by hand like Full Hashes and Sound Prints (not in the Catalog Status band's "stale" count, so Update never starts it). The verb's own engine (`IssuesProbe.check`, `asked: .inBackground`); headers for every due content first, then the sound, smallest file first; one reader a volume under its gate, at most 4 decodes at once; every connected volume including the Master Archive (read-only), as the other cyclers do; runs stored 25 files or 30 s a batch. A content is read at any copy that can be read (the next copy when one is missing, changed, or the tool cannot read its header). Not an attempt, nothing stored: a drive not connected, a file missing or changed, and a volume whose first three header probes all time out ("the volume did not answer (macOS may be waiting for permission to read it)"). Open: the folder view's Issues order is as of its last join; the row shows no "N to go" (the pass counts when it starts).
5. The corpus view; Hallie reads.
6. **Every path to the archive applies the same standard** (DECISIONS 2026-11-30). **Built 2026-11-30 (`feat/angel-issues`):** one door, `ArchiveReadiness.issuesStanding` (Archive/ArchiveReadiness+Issues.swift) over the Inspector's own list; the Archive Angel (rules v17: the cleanest copy of a recording — byte-duplicate or Likely+ footage group — wins it, decided by the copy chooser on final scores, not a floor; the `issues` evidence line; flawed → Worth a look at any grade; Prepare checks unchecked picks with the verb's job, `asked: .inBackground`) and the Promote sheet (the Inspector's rows; a flawed file waits for "Archive anyway (I know this file)"; the job unchanged). Unknown is not broken. User reference: docs/guides/media-archive.md, *Rules v17*.

## 10. Settled (Rick 2026-11-30, DECISIONS)

- §6: the table is approved.
- A sound track that is silent throughout is the issue "No sound", yellow (`minor`), the Archive tab's words and colour; no sound track at all is "Video only", not an issue.
- Audio-only files get the structure check only; the sound detector reports `notApplicable("audio-only: structure check only")` in the background. The verb, asked for by hand, still grades them.

---

## SG. Sound Grade — design (Sound Quality A/B/C and Sound Sync, per file, no original needed)

Part status: design — 2026-11-29. Stage 1 in progress. §SG-7's tables approved by Rick 2026-11-29 (DECISIONS).

*Rick said "design it" 2026-11-29: "a machine estimate on the audio quality and how likely it is in sync with the
video", from the right-click verb and in background analysis, kept per file, versioned so an improved analyzer re-runs.
Research behind the sync half: `.scratch/reports/Reference free AV sync detection.md` (2026-11-29). Deleted when all
stages are built (CLAUDE.md); git keeps it.*

### SG-1. What it answers

For one media file with sound, two machine estimates, each with its reasons in words:

| | Values | Empty ("—") when |
|---|---|---|
| **Sound Quality** | **A** nothing found · **B** a fault a listener would notice · **C** a fault that spoils the sound | no sound track, digital silence, the sound could not be decoded, not analyzed yet |
| **Sound Sync** | **Good** · **Suspicious** · **Intermittent** · **Bad** · **Not Enough Evidence** | not analyzed yet |

Rulings (Rick 2026-11-29, DECISIONS): the two are separate; sync is never folded into the letter. A file with no
sound is not analyzed at all (both cells empty; no "N/A" state). A file with sound that gives nothing to judge sync
by — too little sound, or plenty of sound and nothing on screen to tie it to (nobody speaking on camera, music over
a slideshow) — reads **Not Enough Evidence** (Rick's "Not Enough Sound", widened; the wording is his to settle):
hard rule 1, a file nobody could judge is not "Good".

**First sound track only.** One decode reads the file's first sound track (`-map 0:a:0`). When a file holds more,
the report carries the fact "Sound track 1 of N graded; the others were not listened to" and every one-line form of
the grade ends "· track 1 of N" — a letter for one track never reads as a letter for the file.

Not a probability (DECISIONS 2026-11-21/27, BACKLOG "facts at the gate"): the grade is a **ranking aid derived from
measured facts**. Every grade lists the findings that produced it; a finding carries its numbers. Nothing gates on the
grade — Promote keeps its own sound gate, which measures at that moment.

### SG-2. What already exists, and what is new

One streamed decode of the sound already runs in Check Media's Full tier (`CheckMediaProbe+SoundContinuity`,
`SoundContinuity.swift`, `SoundLevels.swift`): dropouts, clicks, repeated blocks, timing jumps, clipping runs, DC
offset, channel relation (identical / inverted / correlation), EBU R128 loudness and true peak. Verify Audio's astats
pass gives per-channel RMS and peak and the channel class (left only, right only, dual mono…).

**Hard rule 4 (one engine):** Sound Grade does not decode a second way. It is that same decode with more trackers
riding it, plus a grader over the result. Check Media Full and Sound Grade call the one engine; what Check Media shows
does not change.

New:

1. **Spectrum trackers** on the same decode (Accelerate vDSP FFT, 4096-point frames, mono mix and per channel):
   - **Hum** — energy at 50/60 Hz and harmonics (to the 6th) against the neighbouring bins; the known gap pinned in
     `SoundFaultMatrixTests` ("mains hum only … needs a spectrum measure").
   - **Noise floor** — level of the quietest 10 % of frames against the loudest 10 % (a signal-to-noise estimate
     needing no reference), and spectral flatness of the quiet frames (hiss is flat; room tone is not).
   - **Garbage / "screechy"** — sustained frames that are loud AND spectrally flat or dominated by energy above
     8 kHz: what wrongly decoded or bit-shifted PCM, a wrong sample format, or a broken transcode sounds like.
     Programme (speech, music) is neither flat nor top-heavy for seconds at a time.
   - **Crackle** — click rate per minute from the existing ClickTracker (a count exists; the rate and the grade do not).
   - **Bandwidth** — the frequency above which there is no energy (a 4 kHz ceiling in a 48 kHz file: a low-bit-rate
     or twice-converted source). A finding, never worse than B.
2. **Balance in dB** — the existing per-channel RMS, as a number: mono centred; stereo within 6 dB.
3. **The grader** — pure: measurements + policy → report (§SG-4).
4. **Storage, the column, the background pass** (§SG-6–§SG-8).
5. **Sound Sync without an original** (§SG-5).

### SG-3. Modules

```
VideoScanCore/SoundGrade/                     (pure, no ffmpeg, no catalog)
  SoundGradePolicy        every threshold, versioned (the AVSyncPolicy pattern: version + identity)
  SoundMeasurements       Codable value: all numbers from one decode (existing + spectrum)
  SoundSpectrum           the vDSP trackers: feed PCM frames, read hum / floor / flatness / bandwidth
  SoundQualityGrader      measurements + policy → SoundQualityReport { grade?, findings[], notGraded? }
  SoundSyncJudge          structure facts + any reference result (+ later: lip-sync windows) → SoundSyncReport
  SoundGradeReport        { analyzerVersion, policyIdentity, quality, sync, analyzedAt } — what is stored

VideoScan/MediaOps/SoundGrade/                (app)
  SoundGradeProbe         runs the ONE decode (the continuity pass + spectrum trackers) and ffprobe structure
  SoundGradeJob           MFO job: progress, Pause/Stop, volume gates, START/OUTCOME
  SoundGradeStore         feature store behind a seam (rule 12): read, write through commitSideTables
  SoundGradeBackfill      planner: digests with no row, or a row from an older analyzer
```

A finding is `{ kind, severity (.minor | .major), sentence, evidence[label: value], where[seconds]? }`. Adding a
check later (§SG-9) is one tracker + one rule + its tests; the report, the table and the UI do not change. That is
the "placeholder for more advanced tech".

### SG-4. Sound Quality: the rules — policy v3 (2026-11-30), from the first corpus survey and its regrade checked by hand; preliminary

Grade = the worst finding: no finding **A**; any minor **B**; any major **C**.

Policy v1 was first values. The first corpus survey (2026-11-29/30: the real engine over 4,241 graded family
files, read-only, report file only) gave A 1,287 · B 2,130 · C 824 — far too many marked down, because several
rules fired on ordinary home-video sound. v2 retunes those rules from the surveyed numbers; the same stored
measurements graded again under v2 give A 3,807 · B 352 · C 82. v3 is v2 plus three rule changes found by
checking that regrade by hand (below the table). **Still preliminary:** no grade has been checked against a file
Rick knows to be bad (§SG-10).

| Finding | Minor (B) | Major (C) | Observed, said, not marked down (a shown fact) |
|---|---|---|---|
| Clipping | clipped runs in > 0.1 % of sounding seconds (v1: 0.01 %) | > 1 % | — |
| Hum | hum line ≥ 20 dB over neighbours and within 30 dB of programme; **not judged on under 10 s of analysed sound** | within 12 dB of programme | — |
| Noise floor | signal-to-noise estimate (loud tenth − quiet tenth) < 20 dB and ≥ 10 dB, the quiet frames noise-like and the loud ones not (v1: < 30 dB). **Not judged** on under 30 s of sound, or when the quiet tenth is under the programme floor | — (v1: < 15 dB; no example of sound spoiled by hiss has been heard yet) | estimate < 10 dB: "Steady sound throughout: no quiet parts to judge the background noise by" (`steadySound`) |
| Garbage / screech | — | ≥ 2 s loud and flat/top-heavy, or > 5 % of sounding time | — |
| Crackle | > 5 clicks / minute | > 60 / minute | — |
| Dropouts, repeated blocks, timing jumps (each on its own count) | two or more AND > 0.2 per minute, or one ≥ 0.5 s (v1: any) | **five or more AND** > 1 per minute (v2: any count), or one ≥ 2 s; timing jumps also: **≥ 1 s in all** (v3) | anything less — one 33 ms dropout, the 5 ms jump of a camera pause point: the same sentence plus where, "1 dropout to silence, the longest 33 ms, at 12:03" (`fewDropouts` / `fewRepeatedBlocks` / `fewTimingJumps`). Timing jumps where the container's timestamps are inexact by design (ASF / WMV, RealMedia) are **not judged** (v3): "Timing not judged: this format's timestamps are not exact" (`timingNotJudged`) |
| The sound stops | every channel quiet for stretches ≥ 10 s (the continuity pass's; not re-detected) totalling > 2 % of the file | totalling > 50 % | totalling ≤ 2 % (`quietStretches`) |
| One side stops | one channel quiet ≥ 10 s while another carries on, totalling > 2 % of the file | totalling > 50 % | totalling ≤ 2 % (`oneSideQuietStretches`) |
| Balance | stereo sides differ 6–12 dB; one side dead ("Left channel only: … Balance Audio can fix this" — minor: nothing is lost and one verb repairs it, Rick 2026-11-29) | sides more than 12 dB apart, neither dead | — |
| Inverted channel | — | inverted (cancels in mono) | — |
| DC offset | > 1 % of full scale | > 5 % | — |
| Very quiet | integrated < −50 LUFS AND 30 s of sound or more (v1: < −36 LUFS) | — (v1: < −50 LUFS) | integrated < −36 LUFS: "Quiet: −44.1 LUFS" (`quiet`). Loudness alone is not a fault |
| Over full scale | true peak > +1 dBTP (v1: > 0) | — | — |
| Narrow bandwidth | nothing above 5 kHz | — | — |

A rate is per minute of the file, with the file counted as at least one minute. A thing is a finding or a fact,
never both. Facts are shown in the tooltip's "Also noted" and do not change the letter.

Why each v1 rule moved (survey, 4,241 graded files):

- **Very quiet** fired on 1,756 files: the corpus median is −33 LUFS, its 10th percentile −51, and the median
  clip is 15 s. Under v2 the finding fires on 1 file and the `quiet` fact is said on 1,755.
- **Over full scale** fired on 649: the 90th percentile of true peak is +0.1 dBTP, the 99th +1.4 — overs under
  1 dB are ordinary decoder overshoot.
- **Clipping** fired on 258 ("for 0.0 s in all"): the 99th percentile share is 0.05 %. The words now give a short
  time in milliseconds.
- **Noise floor** ("Steady hiss") fired on 1,022, mostly clips under 30 s (too little material for a quiet tenth
  and a loud tenth) or steady sound with no quiet parts (range under 10 dB: ambience or a tone, not hiss under a
  programme). The sentence is now "Background noise: the quiet parts are only 16 dB under the loud parts".
- **Hum** fired on 71 clips under 5 s — too short to resolve a mains line.
- **Breaks:** one 33 ms dropout or one 5 ms timing jump made a B.

What v3 changed (2026-11-30; v2's regrade checked by hand):

- **Timing jumps are not judged where timestamps are inexact by design.** ASF / WMV and RealMedia packet
  timestamps jitter by more than the continuity pass's 2 ms slack: one real .wmv read "2,934 jumps in the sound's
  timing". The probe reads the container (`MediaFacts.formatName` holds `asf` or `rm`) and sets
  `SoundMeasurements.timingJudged` false; the grader then makes no timing-jump finding and no count, and says one
  fact, jumps or none: "Timing not judged: this format's timestamps are not exact". Dropouts and replayed
  stretches are read from the samples and are judged all the same.
- **The jumps' total.** A verified real defect: a file assembled by stream-copy concat carries about 43 ms of
  extra sound at every join (the decoded frames' timestamps step back about 1,023 samples, twice); over a file
  that is seconds of drift against the picture, and no single jump shows it. The continuity pass now keeps the sum
  of the jumps' sizes (`SoundContinuityReport.totalTimingJumpSeconds` → `SoundMeasurements.timingJumpTotalSeconds`,
  absent in a row stored before it). When there is one, the sentence ends with it — "4 jumps in the sound's
  timing, the longest 21 ms, 85 ms in all" — in the finding and in the fact, with an "In all" evidence row; a
  total of **1 s or more is major whatever the count** (`timingJumpTotalMajorSeconds`).
- **A floor under "more than one a minute".** A file counts as at least one minute, so a 3-second clip with two
  89 ms dropouts read major. The rate tier of major now needs **five events** (`breakMajorMinCount`); two to four
  in a short clip fall to the minor rule. "One of 2 s or longer" and the total are unaffected.

The measurements changed, so the analyzer version is 2: a version 1 row kept no total and was graded before the
container was looked at — it is stale and due a re-measure (§SG-6).

Three tiers for the two "stops" rows (Rick 2026-11-29: "silence for brief periods, maybe 15–20 or even 30
seconds in a video that is 1 hour long" is tolerated): stretches totalling **≤ 2 %** of the file are not a
finding — a shown fact, same sentence, in the tooltip's "Also noted" and the log line, grade unaffected;
**> 2 % and ≤ 50 %** minor; **> 50 %** major. The shares are `SoundGradePolicy` fields.

Dual mono and mono-in-stereo are **facts, not faults** (most VHS and DV family tape is mono); they are shown and
do not lower the grade. Every number above lives in `SoundGradePolicy`; a test pins defaults to the version
(`currentVersion` 3, identity "v3").

Not graded: no sound track; digital silence throughout; decode stopped early (#470's "not checked" — reported with
its numbers, grade empty); under a second of sound; the spectrum trackers did not run.

Trying a policy change on the corpus needs no second decode: `SoundGradeRegradeDriver` (Core tests, off unless
`VS_SOUND_REGRADE_IN` names a survey file) grades the survey's stored measurements again in seconds.

### SG-5. Sound Sync without an original

Evidence, strongest first; the state is set by the strongest evidence available, and the report says which:

1. **A reference result** — when the catalog knows the file's original (lineage), the existing differential
   measurement (phase 1) is the judge: in sync → **Good**; offset or drift → **Bad**; jump or local shift →
   **Intermittent**; windows disagree → **Suspicious**. (Needs the pair results table, approved 2026-11-28.)
2. **Structure proofs** (ffprobe, seconds per file; research §SG-4):
   - a timestamp gap in the sound with none in the picture, or the reverse → **Intermittent** (material is missing
     from one stream at a known time);
   - sound length vs picture length differing at a known clock ratio (48000/48048 and family) → **Bad** (drift,
     3.6 s per hour);
   - a declared offset that players apply differently (probe with and without edit lists) over 45 ms →
     **Suspicious** (in sync in one player, off in another).
3. **Structure hints** — streams starting > 45 ms apart with no edit list, variable frame rate in a derived file,
   a stream-copy cut signature → **Suspicious**.
4. **A lip-sync measurement** (later stage; research §SG-1, §SG-7): a SyncNet-class network on segments with a visible
   speaker, several per file, robust line fit. Measured within the band → **Good**; constant offset ≥ 80 ms →
   **Bad**; a step or drift → **Intermittent**; too few or disagreeing segments → **Suspicious**.

Until stage 6 exists, a file with clean structure and no known original is **Not Enough Evidence**, not Good:
clean structure does not measure sync. The report says what was missing ("no original known; no lip-sync
measurement yet"). Thresholds for flags here are the ITU-R BT.1359 detectability limits (sound early 45 ms, late
125 ms), not phase 1's tighter 30/60 band: this instrument is coarser (research: "find what a viewer would notice").

### SG-6. The verb and the background pass

- **Right-click ▸ Analyze ▸ Check A/V Sync…** (name revisited when built — "Check A/V Quality…"): runs Sound Grade
  on the selection, always fresh, as one MFO job. The existing sheet for choosing an original stays, as the way to
  add a reference result to a file that has no lineage.
- **Background:** a new in-app Analyze cycler (`soundGrade`) fed by `SoundGradeBackfill`: every live file with sound
  and no stored report, or a report from an older `analyzerVersion` (DECISIONS 2026-11-24: "re-measured in the
  background, never patched"). Newest analyzer wins; a fresh right-click result replaces the stored one.
- **Versioning:** `SoundGradeReport.analyzerVersion` (the code: trackers + grader + judge) and
  `SoundGradePolicy.identity` (the numbers). Either changing makes a stored row stale. A stale row is still shown,
  marked "from an earlier analyzer", until re-measured.
- A file that fails to analyze records the attempt (the `sound_attempts` pattern: capped at 3 per analyzer version)
  so the background does not retry it forever.

### SG-7. Storage (approved by Rick 2026-11-29: hard rule 6)

One additive migration (schema 18), two tables, so the schema version bumps once (#538 shows each bump's cost):

```sql
-- One row per content: the stored Sound Grade.
CREATE TABLE sound_grades (
  digest            TEXT PRIMARY KEY REFERENCES content(digest),
  analyzer_version  INTEGER NOT NULL,
  policy            TEXT NOT NULL,                       -- SoundGradePolicy.identity
  quality           TEXT CHECK (quality IN ('A','B','C')),            -- NULL: not graded
  sync              TEXT CHECK (sync IN ('good','suspicious','intermittent','bad','notEnoughEvidence')),
  outcome           TEXT NOT NULL CHECK (outcome IN ('graded','failed')),
  attempts          INTEGER NOT NULL DEFAULT 1,
  report            TEXT NOT NULL,                       -- SoundGradeReport JSON: findings, numbers, reasons
  analyzed_at       TEXT NOT NULL
) STRICT;

-- The pair results approved 2026-11-28 (DECISIONS): one row per (processed, original, policy).
CREATE TABLE av_sync_results (
  processed_digest  TEXT NOT NULL REFERENCES content(digest),
  original_digest   TEXT NOT NULL REFERENCES content(digest),
  policy            TEXT NOT NULL,
  analyzer_version  INTEGER NOT NULL,
  report            TEXT NOT NULL,                       -- AVSyncReport JSON
  measured_at       TEXT NOT NULL,
  PRIMARY KEY (processed_digest, original_digest, policy)
) STRICT;
```

Identity is the whole-file SHA-256 (rule 6): a second copy of the same content shares the grade and is never
re-analyzed. Writes go through `commitSideTables` from `SoundGradeStore` (the `PublicMarkStore` pattern); no new
`VideoRecord` field. `quality` and `sync` are columns (not only JSON) so the table column sorts and filters and
Hallie can count them without parsing.

### SG-8. What Rick sees

Colours (Rick 2026-11-29): **A green, B yellow, C orange**; red is kept for sound that is damaged, broken or could not be read.

- **One catalog column, "Sound":** the letter and the sync word — `A · Good`, `B · Not Enough Evidence` (shown short: `B · ?`), `C · Bad`; empty
  when not analyzed or the file has no sound. Sortable (C first), tooltip = the top finding in words. (One column, not two: the table is at its
  column-group limit and the pair reads as one fact about the sound.)
- **Detail (Media Info sheet and Inspector):** "Sound Quality: B — machine estimate" then each finding as a
  sentence with its numbers ("Mains hum at 60 Hz, 24 dB under the programme, through the whole file"), and "Sound
  Sync: Suspicious — the sound starts 80 ms after the picture and the file has no edit list". Wording follows the
  existing machine-estimate lines (blue source, "unconfirmed").
- Log: one START and one OUTCOME per job through the one sink; one line per file with grade, sync and analyzer
  version.

Rick's to change: the column's name and layout, the words for each finding, where the detail sits.

### SG-9. Later checks the structure leaves room for

Wow and flutter (pitch wobble of a steady tone — VHS linear tracks), AGC pumping, wind noise, codec pre-echo and
"birdies" from low-bit-rate transcodes, speech intelligibility (a no-reference speech-quality model such as DNSMOS
or NISQA, run locally), sample-rate mislabel (pitch/speed wrong), and stage 6's lip-sync network. Each is a new
finding kind; none changes the table or the column.

### SG-10. Stages, each test-first

| Stage | Builds | Tests (red first) | Needs |
|---|---|---|---|
| 1 | Core: policy, measurements, spectrum trackers, grader | logic (each rule, each boundary); synthetic PCM (hum, hiss, clipped, garbage, clean speech-like, music-like) — no ffmpeg | — |
| 2 | Engine: trackers on the one decode; `SoundGradeProbe` | `SoundFaultMatrix` extended across the 5-container matrix — the pinned "hum: missed" cells turn to caught; Check Media output unchanged (characterization); time budget per hour of sound | — |
| 3 | Migration, `SoundGradeStore`, backfill planner | migration (opens 17 → 18, refused by an older build, production-shape on a `.backup` copy); writer set (debounce, write hold, role flip, relaunch); scale 100k rows; poisoned rows | **§SG-7 approved** |
| 4 | `SoundGradeJob`, the verb, the cycler, column and detail | job (progress, Pause/Stop, gates, log), truth (a shown grade equals a fresh measurement), sensor, UI flow | **§SG-8 seen** |
| 5 | Sync: structure pass, reference mapping, pair results persisted | ffprobe-made fixtures for each proof and hint; mapping table; #540–#542 folded in where they touch | stage 3 |
| 6 | Lip-sync network (CoreML), injection experiment | parity with the Python reference; injected offsets on known-good files per source class; phase-1 pairs as the real-footage check | research verdict; Rick's go |

**Calibration on real files (stage 2, read-only):** the thresholds in §SG-4 are policy v2 — retuned once from a
corpus-wide survey of what the rules fired on (2026-11-30), which shows what is ORDINARY, not what is BAD. Before
the background pass grades the corpus, the engine still runs over a sample Rick names — files he knows are
screechy, crackly, hummy or fine — and the table of what it measured decides the numbers. A grade nobody checked
against a known-bad file is not trusted.

### SG-11. Performance

The cost is reading the file: the sound decode is hundreds of times faster than real time; the spectrum trackers
add an FFT per 4096 samples (vDSP, negligible). So: one pass per file, no temporary files, O(channels) memory; files
on different drives run together and a spinning disk gets one reader (the existing volume gates); on SSD several
files at once, bounded by cores. No large RAM block is needed — nothing is buffered. Where Check Media Full has
already run on this content with the current engine, its measurements are reused and the file is not read again.
Budget to hold in a test: one hour of 48 kHz stereo graded in under 20 s on the M4 from SSD.


---

## AV. AV Sync Analysis — design (phase 1: a processed file against its original)

Part status: built (phase 1) — 2026-11-27, merge ea94e7f1e. Results table approved 2026-11-28 (DECISIONS), not yet built (results in memory and the log meanwhile); phase 2 (no original) and phase 3 (repair) not built.

*Rick said "design it" 2026-11-27, from his notes (lip_sync.md, retired 2026-11-28: superseded by this doc). Kept from those notes and not yet built: run it
in the background cycler (§AV-6), a file with no original (phase 2), repair (§AV-8). Deliberate departures: ffmpeg, not AVFoundation (§AV-3); facts in words, not a
probability (§AV-1); asymmetric thresholds, not a symmetric 15/30 ms (§AV-4). Deleted when all phases are built (CLAUDE.md); git keeps it.*

### AV-1. What it answers

"Did processing (Topaz upscale, repair, re-encode) move the sound against the picture?" — for a processed file whose
**original is known** (a `derivedFrom` lineage link, a confirmed pair, or chosen by Rick in the verb's sheet). It reports
measured facts in plain words, per CLAUDE.md rule 1 and DECISIONS ("facts at the gate, never a probability"):

- **In sync** — every measured window within the thresholds (§AV-4): "in sync: sound within 12 ms of the picture across 41 of 44
  windows (3 could not be measured: no movement)".
- **Offset** — a constant shift: "sound 80 ms late against the picture, the same through the whole file".
- **Drift** — the shift changes steadily: "sound drifts from 0 to 160 ms late over 58 minutes". The two numbers are the fitted
  line at the first and last measured windows' centres, each clamped to the range the windows read, over the time between
  those centres — not the line carried on to the ends of the file (GH #541, analyzer v4). A fit, not a reading: no single
  window need have read either number. Open on #541: the drift *decision* (§AV-4) still uses the line over the whole
  shared stretch, so a drift can quote a change under 20 ms.
- **Jump** — a step change: "sound jumps 200 ms late at 23:41 (frames dropped or added there)".
- **Could not measure** — no usable evidence: silence, a static picture, or the two files share too little. Never "in sync".

A ranking number (worst |offset|) may order a review list; it is never the verdict.

Phase 2 (not here): a file with **no** original — needs a face/mouth model (SyncNet-style, local only, rule 13), works only on
footage of people talking; research first (BACKLOG). Phase 3: repair (§AV-8).

### AV-2. The method: differential, not lip reading

For each window *i* of the processed file's timeline:

- **audio lag** Δa = the time offset that best aligns the processed file's sound to the original's sound;
- **picture lag** Δv = the time offset that best aligns the processed file's picture-motion signal to the original's;
- **net sync shift** sᵢ = Δa − Δv.

A trim that removes the same span from both sound and picture moves Δa and Δv equally: s = 0, harmless. Only a shift of the
sound *relative to* the picture survives. This needs no faces and no speech — any sound with structure and any picture with
movement will do — and the signals are tiny.

**Sign convention:** s > 0 means the sound comes **early** relative to the picture; s < 0 means **late**. Every word shown says
"early" or "late", never a signed number alone.

### AV-3. Signals and how they are made

**Decode through the existing ffmpeg pipeline**, not AVFoundation: much of the archive (DV in AVI, MXF, Matroska, old codecs)
does not open in AVFoundation, and VideoScan already decodes everything through ffmpeg with an authenticated log
(`AudioPCMDecoder`, the Verify Audio / Check Media passes). One decode per file produces both signals:

- **Sound:** mono 8 kHz float PCM (`AudioPCMDecoder`, existing), then an **onset envelope**: |PCM| → 5 ms frames → log energy →
  first difference, half-wave rectified. Correlating envelopes, not raw samples, survives Topaz-style re-encoding, sample-rate
  changes, gain changes and mono/stereo folds. 1 h ≈ 720k envelope samples (2.9 MB).
- **Picture:** ffmpeg scales each frame to 32×18 grey **inside the decoder** (`scale=32:18,format=gray`), output as raw frames
  with their PTS; the signal is the mean absolute frame-to-frame difference (motion energy), plus a **cut detector** (large
  spikes). Resampled onto the same 5 ms grid by PTS (handles VFR and frame-rate changes such as 24→60 interpolation: the
  processed file's interpolated frames add small values between the original's peaks; cuts and motion onsets still align).
  1 h at 60 fps: 216k frames × 576 B = 124 MB streamed, never held whole.

Memory per file pair: a few tens of MB. Cost: decode-bound (scaling inside the decoder keeps it far faster than real time on
the M4/Ultra). No GPU, MLX or ANE needed for phase 1 — `Accelerate` (vDSP FFT) for correlation.

### AV-4. Thresholds (asymmetric, tunable)

People notice sound that arrives **early** much sooner than sound that arrives **late**. ITU-R BT.1359 gives detectability at
about **+45 ms** (sound early) and **−125 ms** (sound late), acceptability at about +90 / −185 ms; broadcast chains aim tighter
(EBU R37 about +40 / −60 ms). Home video starting point, both adjustable in Settings:

| verdict | rule (the measured windows, after outlier rejection) |
|---|---|
| in sync | −60 ms ≤ s ≤ +30 ms in every kept window — or all but a bounded scatter (GH #539: at most 1 window below 10, else 10 %; each within 20 ms of the in-band level; never two in a row; said in a note) — drift < 20 ms over the file — and the windows beyond the band, scatter and set aside together wherever they sit, no more than that one share of all the windows that gave a shift (GH #540, analyzer v5). A level in band whose windows fail that reads "the windows disagree"; a run beyond the band reads as a local shift |
| offset / drift / jump (flag for review) | outside that band — said in words, with the time and size |
| could not measure | fewer than 3 measured windows, or < 30 % of the file measurable |

The numbers live in one `AVSyncPolicy` struct (like `AudioMatchPolicy`), versioned, so a re-measure (DECISIONS 2026-11-25) can
run when the policy changes.

### AV-5. Windows, correlation, confidence

1. **Coarse alignment first:** `AudioFingerprintMatcher` (existing) gives the whole-file sound offset at 64 ms resolution and
   whether the processed file is the same recording at all. No match → "could not measure: these two files do not share the
   same sound" (never a guess).
2. **Windows:** 20 s every 10 s across the overlap (an hour → ~360 windows; a 3-minute clip → 17).
3. **Per window:** normalised FFT cross-correlation of the envelopes within ±250 ms of the coarse offset → Δa; same for motion →
   Δv; parabolic peak interpolation → ~1 ms resolution on a 5 ms grid.
4. **Confidence per window:** peak height and peak-to-second-peak ratio for each signal. A window is **measured** only when both
   are confident; otherwise "not measured" with the reason (silent, static picture, ambiguous — e.g. a periodic beat).
5. **Across windows:** median offset; robust line fit of sᵢ against time → drift; change-point test on sᵢ → jumps (step
   larger than 2× the window jitter, held for ≥ 3 windows).

### AV-6. Where it lives (architecture)

- **Core:** `AVSyncAnalyzer` (pure: signals in → `AVSyncReport` out), `AVSyncSignals` (envelope, motion, resampling),
  `AVSyncPolicy`. Pure functions, unit-testable without media.
- **App:** one MFO job **"Check A/V Sync"** (progress, Pause/Stop, START/OUTCOME through the one sink), launched from the
  Catalog row menu (Analyze ▸ Check A/V Sync…) for one or more selected processed files; the sheet shows the original it will
  compare against (from lineage) and lets Rick choose one when none is known. Later: the background cycler, for files with a
  known original that were never checked.
- **Storage:** the result as an observation/evidence row keyed by **both** whole-file digests (processed, original) and the
  policy version — no schema change if the existing analysis-results/observation table fits; if a new table is needed, STOP
  and ask Rick (rule 6). Shown in Media Info and the Inspector as a "Sound & picture timing" line.
- **One engine** (rule 4): the menu verb and the background cycler call the same job.
- **Speed** (Rick 2026-11-28): the two files of a pair are read at the same time (drive-bound: a 47-min 30 GB ProRes file
  reads in ~50 s; hardware decode measured slower, not used), and each file's signals are kept in memory for the app
  session (`AVSyncEvidenceCache`, owned by the MFO Center, 512 MB, keyed by SHA-256 + size + date + reader identity), so
  an original compared against several processed versions is read once. Keeping them across relaunches rides with the
  results table.

### AV-7. Tests (CLAUDE.md rules 7–8)

- **Synthetic truth (TDD):** generate pairs with ffmpeg from one source — `-itsoffset` for constant offsets of −200…+200 ms,
  `atempo`/`asetrate` for drift, a cut-and-splice for a jump, `minterpolate`/fps change for interpolation, a re-encode for
  codec change. The analyzer must recover each within ±5 ms (offset), ±10 ms/min (drift), ±1 window (jump time), and say
  "in sync" for an unchanged re-encode.
- **Honest negatives:** silence, a static slide, a tone, a periodic metronome → "could not measure", never "in sync".
- **Media matrix:** mp4/h264, mov/prores, mkv/ffv1+pcm, mxf, avi/dv.
- **Scale:** a 2-hour pair inside a time budget on the M4; memory bounded (streaming).
- **Real data:** then 3–5 of Rick's Topaz pairs (local only), compared with what Rick hears — the only manual step, a spot check.

**Measured precision** (`AVSyncSensitivityTests`, synthetic H.264 pairs through the real reader, 2026-11-28):

| case | put in | measured | verdict |
|---|---|---|---|
| clean offset ladder, −125 … +45 ms (13 steps) | each step | within 0.25 ms | flips exactly at +30 / −60 (±2 ms straddles: +28 in sync, +32 early; −58 in sync, −62 late) |
| Topaz-like chain (2× upscale, 30→60 fps interpolation, H.264, AAC 44.1 kHz) | 0, +25, +35, −55, −65, −100 ms | 1.4–1.8 ms later than put in at every step (a steady bias of the chain) | correct at ±5 ms of each limit; −55 reads in sync with "1 more read 71 ms late, within the scatter" (one window half a frame off — GH #539, fixed: analyzer v2) |
| drift over 3 min | 6, 15, 30, 60 ms | 30 → "drifts from 2 to 28 ms late"; 60 → "3 to 57 ms" (the fitted line at the first and last windows' centres, 0:10 and 2:50 — GH #541; re-measured 2026-12-04) | under 20 ms in sync, above it drift |
| picture frames dropped at 1:00 | 1, 2, 3 frames (33, 67, 100 ms) | 34, 66, 100 ms | a jump at 1:05 (±1 window) |

A single dropped frame is seen. On interpolated footage the picture lag scatters up to about ±16 ms per window; since
analyzer v2 (#539) that scatter is reported as a note and the verdict judges the agreed level.

### AV-8. Repair (phase 3, not built now)

A constant offset → a lossless remux with the sound shifted (no re-encode). Drift → resample the sound (re-encode the sound
only). Always a new file through the existing Repair engine; the original is never touched; the result is re-checked with this
same analyzer before it is offered.

### AV-9. Build order (phase 1)

1. Core signals + analyzer + policy, with synthetic-pair tests (pure Swift + ffmpeg fixtures).
2. The MFO job and the verb, the sheet, Media Info / Inspector line; storage (or stop for Rick if a table is needed).
3. Media matrix, scale, honest negatives; then a spot check on real Topaz pairs.

