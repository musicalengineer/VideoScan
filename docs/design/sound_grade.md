# Sound Grade — design (Sound Quality A/B/C and Sound Sync, per file, no original needed)

Status: design — 2026-11-29. Stage 1 in progress. §7's tables approved by Rick 2026-11-29 (DECISIONS).

*Rick said "design it" 2026-11-29: "a machine estimate on the audio quality and how likely it is in sync with the
video", from the right-click verb and in background analysis, kept per file, versioned so an improved analyzer re-runs.
Research behind the sync half: `.scratch/reports/Reference free AV sync detection.md` (2026-11-29). Deleted when all
stages are built (CLAUDE.md); git keeps it.*

## 1. What it answers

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

## 2. What already exists, and what is new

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
3. **The grader** — pure: measurements + policy → report (§4).
4. **Storage, the column, the background pass** (§6–§8).
5. **Sound Sync without an original** (§5).

## 3. Modules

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
check later (§9) is one tracker + one rule + its tests; the report, the table and the UI do not change. That is
the "placeholder for more advanced tech".

## 4. Sound Quality: the rules — policy v3 (2026-11-30), from the first corpus survey and its regrade checked by hand; preliminary

Grade = the worst finding: no finding **A**; any minor **B**; any major **C**.

Policy v1 was first values. The first corpus survey (2026-11-29/30: the real engine over 4,241 graded family
files, read-only, report file only) gave A 1,287 · B 2,130 · C 824 — far too many marked down, because several
rules fired on ordinary home-video sound. v2 retunes those rules from the surveyed numbers; the same stored
measurements graded again under v2 give A 3,807 · B 352 · C 82. v3 is v2 plus three rule changes found by
checking that regrade by hand (below the table). **Still preliminary:** no grade has been checked against a file
Rick knows to be bad (§10).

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
container was looked at — it is stale and due a re-measure (§6).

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

## 5. Sound Sync without an original

Evidence, strongest first; the state is set by the strongest evidence available, and the report says which:

1. **A reference result** — when the catalog knows the file's original (lineage), the existing differential
   measurement (phase 1) is the judge: in sync → **Good**; offset or drift → **Bad**; jump or local shift →
   **Intermittent**; windows disagree → **Suspicious**. (Needs the pair results table, approved 2026-11-28.)
2. **Structure proofs** (ffprobe, seconds per file; research §4):
   - a timestamp gap in the sound with none in the picture, or the reverse → **Intermittent** (material is missing
     from one stream at a known time);
   - sound length vs picture length differing at a known clock ratio (48000/48048 and family) → **Bad** (drift,
     3.6 s per hour);
   - a declared offset that players apply differently (probe with and without edit lists) over 45 ms →
     **Suspicious** (in sync in one player, off in another).
3. **Structure hints** — streams starting > 45 ms apart with no edit list, variable frame rate in a derived file,
   a stream-copy cut signature → **Suspicious**.
4. **A lip-sync measurement** (later stage; research §1, §7): a SyncNet-class network on segments with a visible
   speaker, several per file, robust line fit. Measured within the band → **Good**; constant offset ≥ 80 ms →
   **Bad**; a step or drift → **Intermittent**; too few or disagreeing segments → **Suspicious**.

Until stage 6 exists, a file with clean structure and no known original is **Not Enough Evidence**, not Good:
clean structure does not measure sync. The report says what was missing ("no original known; no lip-sync
measurement yet"). Thresholds for flags here are the ITU-R BT.1359 detectability limits (sound early 45 ms, late
125 ms), not phase 1's tighter 30/60 band: this instrument is coarser (research: "find what a viewer would notice").

## 6. The verb and the background pass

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

## 7. Storage (approved by Rick 2026-11-29: hard rule 6)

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

## 8. What Rick sees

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

## 9. Later checks the structure leaves room for

Wow and flutter (pitch wobble of a steady tone — VHS linear tracks), AGC pumping, wind noise, codec pre-echo and
"birdies" from low-bit-rate transcodes, speech intelligibility (a no-reference speech-quality model such as DNSMOS
or NISQA, run locally), sample-rate mislabel (pitch/speed wrong), and stage 6's lip-sync network. Each is a new
finding kind; none changes the table or the column.

## 10. Stages, each test-first

| Stage | Builds | Tests (red first) | Needs |
|---|---|---|---|
| 1 | Core: policy, measurements, spectrum trackers, grader | logic (each rule, each boundary); synthetic PCM (hum, hiss, clipped, garbage, clean speech-like, music-like) — no ffmpeg | — |
| 2 | Engine: trackers on the one decode; `SoundGradeProbe` | `SoundFaultMatrix` extended across the 5-container matrix — the pinned "hum: missed" cells turn to caught; Check Media output unchanged (characterization); time budget per hour of sound | — |
| 3 | Migration, `SoundGradeStore`, backfill planner | migration (opens 17 → 18, refused by an older build, production-shape on a `.backup` copy); writer set (debounce, write hold, role flip, relaunch); scale 100k rows; poisoned rows | **§7 approved** |
| 4 | `SoundGradeJob`, the verb, the cycler, column and detail | job (progress, Pause/Stop, gates, log), truth (a shown grade equals a fresh measurement), sensor, UI flow | **§8 seen** |
| 5 | Sync: structure pass, reference mapping, pair results persisted | ffprobe-made fixtures for each proof and hint; mapping table; #540–#542 folded in where they touch | stage 3 |
| 6 | Lip-sync network (CoreML), injection experiment | parity with the Python reference; injected offsets on known-good files per source class; phase-1 pairs as the real-footage check | research verdict; Rick's go |

**Calibration on real files (stage 2, read-only):** the thresholds in §4 are policy v2 — retuned once from a
corpus-wide survey of what the rules fired on (2026-11-30), which shows what is ORDINARY, not what is BAD. Before
the background pass grades the corpus, the engine still runs over a sample Rick names — files he knows are
screechy, crackly, hummy or fine — and the table of what it measured decides the numbers. A grade nobody checked
against a known-bad file is not trusted.

## 11. Performance

The cost is reading the file: the sound decode is hundreds of times faster than real time; the spectrum trackers
add an FFT per 4096 samples (vDSP, negligible). So: one pass per file, no temporary files, O(channels) memory; files
on different drives run together and a spinning disk gets one reader (the existing volume gates); on SSD several
files at once, bounded by cores. No large RAM block is needed — nothing is buffered. Where Check Media Full has
already run on this content with the current engine, its measurements are reused and the file is not read again.
Budget to hold in a test: one hour of 48 kHz stereo graded in under 20 s on the M4 from SSD.
