# Status — rewritten, never appended

*Updated 2026-12-07 (night). **Main `707dddca2` (code): 86 open** (the count that decides version 7.0: fewer than 10, DECISIONS 2026-12-04). **Merged 12/07, each worker-written, independently reviewed, sensor lane GREEN:** `8fea0ccb3` five script items of #555 (--gedcom before the model loads; a failed launchctl bootstrap is reported; read-only SQLite URIs percent-encoded in four tools; a failing xcrun is RED; the hallie live suite kept off the real Ollama) — lane 998; `adb179216` #555's two Swift items (Resume true only when a hold was released; a relaunched person refresh writes its own OUTCOME) and `467d9310a` #556 (the catalog crash helper exits when its parent is gone and stops at 600 s / 20,000 commits) — lane 998; `707dddca2` #557, closed (the cloud gate's base64 backstop sees wrapped, JSON-escaped and url-safe base64 and judges text as sent) — lane 1018. Filed: #556 #557 #558 #559. **Held, not merged:** `fix/night-555-scripts` (worktree `VideoScan-wt/night-555`: the m4_run watchdog group kill, the sealed-home sweeper, corpus `home_device`) — Codex cycle #432 BLOCK, 5 findings (`.scratch/review-555/` in that worktree): removal must be descriptor-pinned and the watchdog must not reap the leader before signalling ends; a redesign under the safety-critical skill, not a small fix. **M4 disk: 18 GB → 329 GB free (12/06);** the cause was an orphaned `catalog-crash-helper commit-loop` writing a 220 GB scratch catalog since 11/25 (#556; the post-lane orphan check is still owed). **Local model hosts:** exo 1.0.71 parked — its root LaunchDaemon `io.exo.networksetup` re-takes every Thunderbolt-named port every 30 min with no opt-out (it wiped the manual address on the 10 GbE link 10.77.0.1 Ultra ↔ 10.77.0.2 M4); the daemon and the `exo` network location are still installed on both Studios. **Qwen 3.5 122B (A10B, 4-bit MLX) runs on the Ultra alone under `mlx_lm.server`** (needs the big apps closed: 74 GB free before load, 7–14 GB left) and is not a usable reviewer: on the 30 historical fixes it named 0; thinking on, 43 of 60 answers were empty (16,000 tokens spent thinking) and 23 of 32 findings false; thinking off, all 60 answers were 'NO FINDINGS'; thinking off with a written analysis first, 57 of 74 findings false (`.scratch/qwen4-eval-2026-12-04/grades-qwen35-122b-summary.md`). The 12/05 night's logout was a Metal out-of-memory: an eval model loaded beside the uncapped Qwen 4; model loads now go through a memory guard, one model at a time. State before: the 12/04 bug night (20 closed), main `62b13ab18`. **Not merged:** `fix/night-f` (#371 People picks, #533 new-media notice) — three Codex rounds each found another ordering that loses an unanswered notice; #533's store is to be rebuilt to derive the notice from state (one persisted 'answered' set), #371 waits on one ruling; `fix/events-merge-fold-329` and `fix/compare-media-bands-325` wait on rulings. Worktrees under `VideoScan-wt/` (night-f, night-f-329, night-d-325, night-l). **Audio sync (census of 4,617 video contents, read-only, `.scratch/av-sync-e2/census.md`):** not too hard, mis-scoped. The #544 timestamp shape is in 28 contents, all ffmpeg-written (14 of the 31 person compilations), and in 0 of 3,273 camera originals; #543 in one file; 4 of the 5 end-gaps over 10 s are written files (one archive MOV's sound ends 2,929 s early); 492 files depend on their edit list. Order of work proposed: a packet-timestamp audit as an Issues check, writers prove output timing against the source, then the same-footage comparison; lip-sync stays research. **Qwen 4 (35B-A3B, GGUF and MLX builds, on a separate Ollama at port 11500):** Hallie strict 55 of 56 for both builds against 56 of 56 for qwen3.8:27b — no reason to switch; as a code reviewer on 30 historical fixes neither build named any of the 30 fixed bugs; GGUF: 26 findings, 12 real, 9 false, 6 unusable answers; MLX: 46 findings, 19 real, 18 unconfirmable, 9 false, 1 unusable answer (a blind Fable run on the same excerpts: 2 named, 13 of 15 findings real; results in `.scratch/qwen4-eval-2026-12-04/`) — usable as a background second reader whose findings are triaged, not as a gate. The refactoring and bug-fix tests need an agent loop (not built). State before tonight: Issues stages 1–4 on main (`dde1315f5`, 12/01), everything the detectors say PRELIMINARY until Rick declares a version checked.*

**Next (Rick's rulings, each an A/B on its issue):** which downloaded models to keep (Qwen 3.5 122B 65 GB on each Studio, Qwen 4 MLX 30 GB on the SanDisk, the 72 GB Qwen 4 builds) and whether to uninstall exo's network daemon; #371 (a collapsed People row acts on every version, or only on proven-same bytes); #551 (keep a retired correction's undo history: a stored-format change); #552 (an unprobed catalog 'no sound' against a card that measured sound; two new sentences); #541 (minimum windows; drift on the measured span); #479; #263 item 3; #444 item 2; #452 (should a long prepare survive leaving the pane); #325 and #329 on their branches; the 12 NEEDS-RICK rows in `.scratch/issue-triage-2026-12-04.md`. Which Qwen 4 build to keep (72 GB new on disk). The old `ollama serve` (0.40.16 in memory, 0.40.21 on disk) still needs a restart. **#553 (the gate):** reproduced and fixed on `fix/night-l` (worktree `VideoScan-wt/night-l`), reviewed twice, lane GREEN — NOT merged, it waits for Rick's look (three questions on the issue; it changes `run_sensors.sh` and the M4 testbed's lane). **Next (Claude):** the held #555 deleter/watchdog redesign; #558 (cancel during a person-refresh Apply logs 'nothing was changed', then writes — FamilyTree writer, Codex pass); #559 (wording is Rick's); #547; #554 (the orphan-runner script can report a clean unload after a failed `ps`; it is the nightly's kill path, so with Rick awake); the #533 store rebuild; the packet-timestamp audit design (after Rick says 'design it'); #548; #549. **Carried (Issues):** Rick's second pass (structure v3) and the Angel spot test; wording for the 111 'decode stopped early' files; #545; stage 5; calibration by ear; #544; #543; #538; the shared-values P1; StateRootLock (red since 11/22); the Ultra Gauntlet UI rerun.

## Read first (five minutes)
0. **How work moves (PROCESS §2 item 1, Rick 2026-11-06).** Rick works on and spot-tests `main` only. A feature merges
   to `main` without waiting to be asked once its checklist, its own tests, the touched suites and the sensor lane are
   green — as ONE `--no-ff` merge commit (undo: `git revert -m 1 <merge>`) — then its branch, worktree and DerivedData
   are removed. Data-risk code (CLAUDE.md rule 10) still gets its Codex pass first. Run testbed scripts from an
   up-to-date worktree of `main`, never from Rick's checkout.
1. **The testbed schedule (DECISIONS 2026-11-05).** M5 Ultra 02:00 nightly suite; M4 14:00 the FULL testbed (app suite,
   deep gauntlet, the testbed's own Python tests, all published, then one "done" line in
   `~/Library/Logs/VideoScan/testbed_latest.txt` on the M4). M4 04:00 coverage, 04:30 Swift 6 analysis lane, 05:30
   adversarial confirm. Weekly sanitizers on the M4: address Sat 07:00, thread Sun 05:00. Kick a full M4 run by hand:
   `ssh ricksm4.local 'launchctl kickstart gui/$(id -u)/com.videoscan.nightly-tests'` (about 2 h 10 min). The 14:00
   guard skips only when today's green run was for the commit `main` is at.
2. **Sound, #470 — merged 11/12 (`3434eceff`); on the testbed and GREEN: M5 Ultra nightly 11/13 02:00 on `79a973aa8` (both fault matrices in) 13,697 passed, 0 failed, 65 skipped, Core 2,577 passed, Hallie replay strict 56 of 56; M4 full testbed 11/12 23:51 on `a129cd991` suite 13,687 passed, 0 failed, gauntlet AMBER (the same 7 known regression issues), script tests 2,110 passed.** A sound decode that ends early (ffmpeg
   exits 0 on a file whose tail is missing) now reads "not checked" with its numbers — "the sound decode stopped
   early — N s of the M s the file's header states did not decode". Verify Audio stores nothing for it; the Promote
   sound gate refuses it whether or not "Archive anyway" is ticked (DECISIONS 2026-11-11). Short = more than 1 s
   AND more than 2 % missing. Each ffmpeg levels pass now names its filter with a fresh random tag and reads only
   that filter's lines, so nothing a file prints can stand in for the measurement (closes #471). Codex: #286 fix
   (3), #287 fix (2), #288 merge (0). Proof in the merge commit: 5 tests red unfixed, 622 audio tests and the
   sensor lane (744) green, and 158 real catalogued files read-only — 0 wrongly called short (largest real gap
   0.17 s). **What it does not catch, by design:** raw dv states no sound length (AVI was closed 11/12, Next item 2);
   a Matroska track that starts late reads "not checked" (refused, the safe side); a decode that stops in
   the last 2 % or last second. First testbed run on it: the M5 Ultra's 02:00 nightly of 11/13.
3. **State of `main` on the testbed BEFORE #470, after the night's ten merges (all on `29a0495e5`, the docs commit on top of
   the last merge `a6d957a5d`).** M4 full testbed, kicked by hand 23:05, done 01:15: suite **GREEN** (13,664
   passed, 0 failed, 67 skipped of 13,731; Core 2,577 passed, 0 failed), gauntlet **AMBER** (34 min: 7 known
   issues, all in regression, the same 7 as the afternoon run; 907 unadapted suites; ui not run — the expected
   state), script tests **GREEN** (2,110 passed). M5 Ultra deep gauntlet (`m4_run.sh deep --host ultra`, 23:05,
   32 min): **AMBER**, 0 failures (unit 4,584, regression 917, hallie 1,116, performance 83 passed); 8 known
   issues — the M4's 7 plus one timing miss, catalog search '1990s' at 100k rows 56.5 ms against a 50 ms budget
   (GH #208's band; 'donna' and 'mark dan grampa' sat at 47.9 and 49.7 ms, so that budget has no margin on the
   Ultra; no merge of the night touches search). M5 Ultra 02:00 nightly of 11/12 on `a9e613015` (the same code,
   one STATUS commit later): **GREEN**, 13,667 passed, 0 failed, 65 skipped of 13,732; Core 2,577 passed, 0
   failed; Hallie replay strict 56 of 56. Before the night, for comparison: M4
   11/11 16:12 on `343bdd7b9` suite GREEN 13,586 passed; every merge of the night also passed the sensor lane on
   its exact tree (744 tests: 719 app, 25 Core).
4. **The night of 11/11: the workspace cleanup (Rick's theme).** Ten branches from 11/08 brought current with
   `main` (each was 107+ commits behind), reviewed, proven and merged one at a time, each as one `--no-ff` merge;
   every branch, worktree and DerivedData removed after its merge. Nothing here changes what Rick sees except the
   words noted. Each merge commit carries its own table and counts.
   - **Codex fixes (the 11/09 sweep), each re-proven by mutating the fix back on the merged tree:**
     `ff25f8c73` gauntlet retention removes only the runner's own summarized runs, history appends are locked and
     rolled back on failure (9 tests red unfixed; 157 passed). `2f3de98fd` an Analyze / Transcribe / Captions row
     ends on what THIS run wrote (one test added in the merge: an older stamp on the asked-for channel is not this
     run's work). `71863733d` the Background quit marker is unlinked as one file, never a tree, and a failed clear
     is said (the log line now says "press Start"; the checkbox is gone). `b069c21f3` a future-dated check is no
     proof; Update waits for checks and writers it did not start, saves before its check, claims a check only on
     evidence (228 app + 110 Core).
   - **Refactors, behaviour unchanged, each proven by its characterization suite run against main's OLD function
     and against the split, plus one mutation seen red:** `6bd7de3b1` `floorFires` (CCN 33 → 6), `511509086`
     `Sweep.perform` (39 → 5), `eba4b3ab7` `selectFromEvidence` (39 → 7), `c6f2179fb`
     `ArchiveVolumeProtection.make` (31 → 6; data-risk: the 11/08 Codex pass, 0 findings, covers it — the merged
     file is byte-identical to the one reviewed), `4320de57a` `prepare` (37 → 9), `a6d957a5d`
     `Promoter.promote` (35 → 10; data-risk: a new Codex pass on the merged result, cycle #285, merge, 0
     findings). CCN-15 excess 1605 → 1481; debt entries 360 → 354. Verdicts: `docs/reviews/codex.md`.
   - **Two things the merges turned up, fixed in them:** the `prepare` golden's "already verified" scenario was
     stale on `main` itself (its injected diagnosis has no measurement, which since #467/#468 stores nothing) —
     the fixture now runs the real sound check and the golden was re-recorded on main's unsplit code; and no test
     pinned that the access copy is cut from the BALANCED companion ("cut it from the original" passed all 617
     Angel tests) — a test now does.
   - **Also:** `docs/design/hallie-full-audio.md` committed, parked (Rick's brief of 11/08); the two cloud briefs
     BACKLOG scheduled for retirement after 11/05 removed to stay under the 30-doc ceiling (tag
     `pre-prune-2026-11-11`); `archive-grades-combined` (a trial merge of the six refactors, no code of its own;
     tip `8a9463811`) and `codex-sweep` worktrees removed; three already-merged local branches deleted.
     Evidence logs of the night and of the retired worktrees: `.scratch/night-2026-11-11/`.
   - **Left alone:** `fix/469-sanitizer-host-crash` (local, 1 commit, superseded by what merged on 11/11 — Rick
     deletes it or says keep); the `ultra-testbed` worktree (`m4_run.sh --host ultra` uses it).
5. **Sanitizer triage, #469 (merged 11/11):** a relaunched test host is explained only by the report printed
   immediately before it, else it is red "host crashed" with the running test named. **Saturday 11/14's address run
   (on `79a973aa8`) was the first complete one:** 13,594 tests, 0 host restarts, 0 memory errors. It read red for
   one UBSan report, the known #463 one frame down (`NSObject.hpp:112`), and listed none of its three failed
   tests. Both gaps are fixed (merged 11/14): #463 is matched by function (`get_kernel_`, narrower than the file
   pattern), and failed tests are named. The three failures are filed: #472 (a 1 s budget under a sanitizer),
   #473 (Archive Angel: wrong refusal words mid-removal, nothing written), #474 (the real
   `audio-fingerprints.sqlite-shm` changed during the suite on the M4; cause not established). **Owed:** one
   targeted address run on the M4 to prove its UBSan runtime honours the function pattern (if it does not, the
   lane reads red, never hidden). **#423 fixed (merged 11/14, Codex #291 merge, 0 findings):** catalog close
   stops admitting reads, drains, then closes; `tsan.supp` is retired, so **Sunday 11/15's 05:00 thread run has
   no suppression — read it: any race at close is a real red.**
6. **P0/P1:** open P0 — none (Rick closed #327 and #332 on 11/13; #332 was closed on his own use, not re-tested).
   Still bugs — #474, #473, #472, #413, #412, #357, #356, #351, #344, #339,
   #338. Look fixed in the code, close after Rick's check — #354, #353, #342, #345 (one real-data check). Not
   bugs as filed — #360, #343, #337. Notes: `.scratch/p0-p1-triage-2026-11-10.md`.

## Next (in order)
0. **Machine era estimate as a help (Rick 11/13; DECISIONS 2026-11-13) — merged 11/13, waiting on Rick's use.** (a) The
   File Journey has a line per content with a machine era: "Estimated era: 1980–1995 — the 8B model's guess from the
   pictures alone, not confirmed." (b) Catalog ▸ Show ▸ **Folders by Machine Estimate**: the folder table filled with
   the era job's guesses — a decade folder by the range's midpoint, or a year folder when the range is at most a year
   wide (an on-screen date) — read-only, nothing stored, off restores Rick's folders. 4,471 contents have an era today;
   by midpoint: 1980s 211, 1990s 641, 2000s 1,202, 2010s 2,173; about 125 have a year. Most ranges are 10–20 years
   wide, so the decade is coarse; whether it helps is what Rick is finding out. Codex #290: fix, 4 × P2, three fixed,
   one declined and pinned (a version made from an estimated recording folds under it). Not spot-tested by an agent.
   Rick rules: the menu name; keep or remove. Parked: machine-estimated EVENT folders (BACKLOG). Found on the way: the
   File Journey's "Estimated: original capture of a VHS tape…" line (DECISIONS 11/10) shows nothing because Archive ▸
   Estimate Provenance… has never been run on the live catalog (0 role / carrier rows) — it is a job Rick starts.
1. **Observations (hardened 11/17, merged `3c7d46449`):** logic coverage measured on the Ultra with the module's suites went 76.7 % → 97.8 % (133 tests in 22 suites); the nightly said 53.7 % on 11/15, which looks like that lane skipping the real-weights suite — not checked on the M4, so read the next nightly coverage row before believing the page. By the page's own formula the module was already an overall A (the C was the coverage sub-grade); bug density moves A → B because the night's fixes are honest `fix` commits. Left: the `mockup:` parameter stays in the production views (Rick's call; the offscreen renderer cannot draw a text field); `SigLIPTinyModelTests` is blocked in the gauntlet until one deep run, and none of the new suites has run under the gauntlet Runner yet.
2. **Sound: the fault matrix — RESTED by Rick 11/13 ("let this issue rest a while, exposing it to real world use"); the open questions below wait for what real files show. (Rick 11/12: "create a matrix with test cases to demonstrate all the reasonable
   cases … backed up by evidence and testing").** `SoundFaultMatrixTests` generates 19 kinds of wrong sound in
   5 containers (mov, mp4, mkv, mxf, avi; tones, no family media) and takes each file through the real Promote
   sound gate and Check Media's sound rows. Each of the 94 cells is pinned to one class, and the totals here are
   pinned by `theTableAddsUp`: **26 refused at the gate, 57 promoted with a Check Media Warning or Problem,
   11 promoted with nothing said** (it was 24 before the three changes below). A healthy file is clean in all 5.
   This is a count of fault KINDS, each weighted the same — not a probability about the collection.
   **Refused:** no sound track; silent or under −60 dBFS all through; file cut at 60 % (all 5 containers);
   sound half as long as the picture (mov, mp4); 10 % of the bytes zeroed (mp4, mkv, mxf, avi).
   **Flagged in Check Media, still promotes:** one channel dead all through, or dying halfway, or out 12 s;
   both channels dying halfway or out 12 s; a 50 ms dropout; clipping; DC offset; an inverted channel; very quiet;
   hiss only; sound half as long as the picture in mkv and avi.
   **The 11 not caught:** mains hum only, 5 cells (level is present; telling hum from programme needs a spectrum
   measure — BACKLOG); one channel out for 5 s, 5 cells (under the 10 s rule, by design); zeroed bytes in a PCM
   mov, 1 cell (decodes as 3 s of digital silence: longer than a dropout's 2 s, shorter than a 10 s stop).
   **Built for it 11/12:** (a) every channel quiet for 10 s or more, in a track that has sound, is a Warning on
   the continuity row ("The sound stops on every channel for 15 s from 00:00:15") — it was evidence only. On 88
   real files with sound, 8 have such a stretch (3 mid-file, 6 to the end), so about 1 real file in 11 will show
   it; the constant and the words are Rick's. (b) AVI: the header's PCM sample count is the stated sound length,
   so a cut-short AVI reads "not checked" and is refused like the other containers (all 38 catalogued AVI files
   decoded in full: 0 called short). (c) Check Media compares picture and sound lengths in mkv (DURATION tags)
   and avi; every catalogued mkv and avi header read: one real mkv is flagged, 61 min of sound on a 96 min picture.
   Codex #289 on the commit: fix (2, both P2, both in Check Media rows, none at the gate) — a cut AVI read
   "the sound runs 16 s longer" (counts are now compared with counts) and a track with under 1 s of sound was
   treated as wholly quiet; each closed by its red test.
   **Shelved, not merged:** AVFoundation as a second decoder at the gate. Over 73 real mov/mp4 files and 46
   generated fault cells it never disagreed with ffmpeg once, so there is no example of "two decoders disagree"
   to show; the work is a patch in `.scratch/470-sound-slice2-2026-11-12/second-decoder-shelved.patch`.
   **For Rick to rule:** should "sound shorter than the picture" in mkv/avi also be a stored Damaged verdict and
   a Promote refusal, as it is for mov/mp4 (one real file affected)? Should a 10 s stop on every channel, or one
   dead side, be more than a Warning?
   **Cannot be caught from the file alone:** a raw DV, MPEG or transport-stream file cut short before it was
   catalogued; a file re-wrapped after it lost sound (its header is consistent); wrong speed or pitch from a
   mislabelled rate outside the known ratios; sound out of step with the picture. Still open from #470: rows
   stored damaged before #468's fix; full cards saved before `78c90ac37`; the production-shape sound-gate test
   on a `.backup` of the live catalog has not run.
2a. **Picture: the same matrix (overnight 11/12–13, test only, no production change).** `PictureFaultMatrixTests`
   takes 20 kinds of wrong picture in the 5 containers through Check Media's quick and full tiers; 86 cells, totals
   pinned by its `theTableAddsUp`: **50 flagged, 2 unopenable, 4 "not checked" (no picture track), 30 not caught.**
   Promote has no picture gate, so nothing is "refused". **The 30 not caught, by cause:** a freeze that lasts to
   the end of the file is never counted (the probe reads only `freeze_duration`, which ffmpeg prints when the
   picture moves again), 5 cells — a measurement fix; black for exactly the second half reads 49.9 %, one frame
   under the 50 % rule, 5 cells — a measurement fix; black or frozen for 40 % of the file is under the 50 % rule
   by design, 10 cells — Rick's rule; an 18 s freeze in mp4 is counted from the next keyframe (47 %), 1 cell; an
   AVI cut at 60 % or with 10 % zeroed has every picture row OK ("The file is whole", "Every frame decoded
   cleanly"), 2 cells — nothing holds the packets present against the header's frame count; a 1:1 shape flag on a
   4:3 picture, 4 cells, and a picture starved of bits, 3 cells — no rule. **Also found:** the cut AVI's Frame rate
   row reads "41.67 frames per second, as a camera records" for a 25 fps file (header frames over the seconds
   left) — a wrong shown fact; a cut mkv or mxf is flagged only as "1 decode error (minor glitches)", no row says
   it is 40 % short; the interlace row trusts ffmpeg's idet outright (a generated test pattern with one-pixel
   lines read "interlaced"). None of these is fixed yet; the first three are the next picture work.
3. **Second-opinion tools on both Macs:** `sox_ng`, `mediaconch`, `qcli`, `gpac` (MP4Box), `bento4`, `libebur128`;
   Rick's bmx clone at `~/dev/bmx` is reference code for reading MXF. None is in a test yet.
4. **Sanitizers:** read Sunday 11/15's thread run (first with no suppression; the M4 checkout was fast-forwarded
   to main on 11/14 so the run has the fix) and close #423 if it is clean. The targeted address check on the M4
   is DONE (11/14, `9ffb0fefd`: MLXSafetyTests 5 tests, 0 reports — the function-keyed #463 suppression is
   honoured; 8.2 GB of its build output sits in `~/san463` on the M4, Rick to say if it moves to `.trash`). Then
   #472–#475. Not established: what marked the archive rows "removed (purged)" in bulk on 10/22 (546) and 11/05
   (647) — 647 of 676 archive paths have more than one row. Dropping the #463 suppression altogether needs the
   mlx-swift bump to 0.33.0 (#463). A script test leaves `sleep 300` processes behind (which one: unknown).
5. **Testbed, carried (BACKLOG 11/10 lines):** the M4 adversarial review has been off since 11/07 (`claude` exits 1
   there); Core tests fail inside the M4's 04:00 coverage build (timing); the Ultra's nightly builds Rick's checkout
   instead of a clean clone of `main`; the warning ratchet cannot see a warning behind a warm build; the M4's catalog
   copy is still schema 14.
6. **#434** rescans throw away known whole-file hashes and re-hash unchanged files (TB per rescan). Catalog writer →
   rule 8 writer tests + production-shape test on a `.backup` + Codex pass before merge.
7. **Open P1s that need more than a fix:** #344 (needs a schema change — Rick approves), #338 (data-risk, Codex pass).
8. **`tools/claude_review.py`**: a fresh-context reviewer on the Console key, twin of `tools/codex_review.py`, code and
   diffs only (rule 13), per-review cost cap. Parked until Rick says to spend the credit.
9. Carried: #263 items 2 and 3; #435, #436, #439, #418, #408, #463; the worker records its exit signal;
   `CaptionRunnerError` on Avid MXF.

## Waiting on Rick
- **Open Codex findings the 11/09 sweep left for you** (unchanged by the merges; detail in each merge commit):
  gauntlet N1/N2 — the retention ownership proof can be forged by someone already inside
  `~/Library/Logs/VideoScan/gauntlet`: is that threat in scope? (also N5, N6, F4, F6, F7). Analyze #272 #2 — an
  Analyze that banked captions but no transcript ends as success with "no transcript" said: success or failure?
  Background — when the quit marker cannot be cleared the log says so but the Settings heading stops saying
  "quit"; F1 Quit does not drain an in-flight journal batch; F4 the activity poll still launches the quit helper.
  Catalog check — C1, C6 (both about a BACKWARD clock step), C7, #272 #4.
- **`fix/469-sanitizer-host-crash`:** delete the superseded local branch?
- **`run_catalog_tests.sh` prints RED with 0 failures** (Core: 5 known-issue tests and 1 env-gated skip are not
  counted toward its floor of 433). Already carried below as "the AMBER rule" question; seen again 11/11.
- **Spot test of item 3.** By eye only: the Frames Search button greys while a search runs and comes back; the sound
  gate's refusals on real files (now including a file cut short: "the sound decode stopped early"); the wording where sound was not checked.
- **The archive sound check's findings:** the unplayable `Mark's-Bday-1984…` file; the silent CapeCodAndMuseum1991
  files, and whether to check the July recapture `CapeCod_1991-06-21_NV12`; the one-sided files.
- **#263:** rewrite git history to remove the old fixture date, or leave it? (Advice: leave it.)
- **Triage:** close #327, #354, #353, #342, #345 after a look; #332; #415; #161.
- **Realtime viewer questions:** (1) should Stop confirm first? (2) helper counts: today, last 24 h, or since start?
- **"Gone" tile wording/icon** (Realtime Catalog Scan).
- **Notifications:** allow Script Editor notifications on the Ultra, or pick another route for the 14:00 done line.
- Carried: the "Does it settle?" checklist line; M4 `OLLAMA_HOST`; whether `run_catalog_tests.sh` follows the AMBER
  rule; #327's two rulings.

## Ideas parked (BACKLOG)
- A stable installed home for the app and its background helper (Rick 11/09).
- Make Public and Show in Photos; Publish adds an optional linked Apple Photos import (Rick 11/09).
- Mutation testing, incremental (Rick 11/08).
- Layer 3's north star (Rick 2026-11-06): the family's story told by evidence, answerable by plain questions.

## Dates
- Mid-November: grade B or better in every module (People at C, left alone for now, Rick 11/10; Observations hardened 11/17 — confirm on
  the page after the next nightly). 2026-12 soft / 2027-01 target: Public view link for family (Charter §5).
