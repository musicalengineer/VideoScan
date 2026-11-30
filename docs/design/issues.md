# Issues: every problem any analyzer finds in a file, in one list

*Design, 2026-11-30. Ruling: DECISIONS 2026-11-29 ("Issues"). Status: APPROVED 2026-11-30 (the table, §6). Everything the detectors say is PRELIMINARY until Rick declares a version checked.*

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
| Picture and sound end apart by more than max(0.5 s, 1 %) | significant over 5 s, else minor | "The picture ends 42 s before the sound" | 12 |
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
3. **Catalog table**: an "Issues" column — coloured dot and count, sortable by worst then count (key on `issue_runs`, O(1) per row from a store, never from a view body). **Built (stage 4):** the last column of the linear and the folder table; grey dot = a detector looked and found none, a dash = nothing could look (the tooltip says why), blank = not checked; blank with "stored results could not be read" while the store is not known. Always shown (the table has no column hiding). The sort key is one Int a checked content (`IssueSortKeyBoard`), rewritten only for the contents a commit touched.
4. **A corpus view** (later): every file with issues, grouped by kind — the list Rick works through, and what Hallie answers from.
5. **Right-click ▸ Analyze ▸ Check for Issues** (replaces "Check Sound Quality"): always runs again, all detectors, as one MFO job.

## 9. Stages

1. Core `Issues/` types + the `structure` detector's rules, test-first (pure; no storage). Sound and Check Media adapters.
2. The verb and the Inspector / Get Info section from session memory, marked preliminary. The M4 corpus lane `sound`/`issues` with pinned hand-picked cases.
3. `issue_runs` + `IssueStore` (after approval): catalog-writer test set, Codex pass.
4. The column; the background cycler (`AnalyzeCycler.issues`, the backfill "need" rule). **Built 2026-11-30:** `IssuesBackgroundJob` — the Analyze panel's "Issues" row, by hand like Full Hashes and Sound Prints (not in the Catalog Status band's "stale" count, so Update never starts it). The verb's own engine (`IssuesProbe.check`, `asked: .inBackground`); headers for every due content first, then the sound, smallest file first; one reader a volume under its gate, at most 4 decodes at once; every connected volume including the Master Archive (read-only), as the other cyclers do; runs stored 25 files or 30 s a batch. Not an attempt, nothing stored: a drive not connected, a file missing or changed, and a volume whose first three header probes all time out ("the volume did not answer (macOS may be waiting for permission to read it)"). Open: the folder view's Issues order is as of its last join; the row shows no "N to go" (the pass counts when it starts).
5. The corpus view; Hallie reads.

## 10. Settled (Rick 2026-11-30, DECISIONS)

- §6: the table is approved.
- A sound track that is silent throughout is the issue "No sound", yellow (`minor`), the Archive tab's words and colour; no sound track at all is "Video only", not an issue.
- Audio-only files get the structure check only; the sound detector reports `notApplicable("audio-only: structure check only")` in the background. The verb, asked for by hand, still grades them.
