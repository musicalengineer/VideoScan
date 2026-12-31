# Status — rewritten, never appended

*Updated 2026-12-30 (evening). **Main is local, one merge and this STATUS commit ahead of GitHub (`6953f7109`): 97 open** (the count that decides version 7.0: fewer than 10, DECISIONS 2026-12-04). **Demo given 12/27** on Release `096a59f6a`. **The demo's failure (Rick, 12/30): a family member asked for videos of himself as a boy with the family dog; typing the dog's name found nothing usable.** The catalog had the answer (checked 12/30, all local): the name is spoken in 33 transcripts, 'white dog' is in the captions of 53 videos, and the SigLIP 2 frame index ranks one of the same clips first for 'a boy with a white dog'; name spoken AND a dog captioned gives 9 distinct pieces of footage, three in the archive. The search buried it: one word returns 832 unranked rows (638 iMovie cache / thumbnail / Photos-library rows; 577 where a caption uses the same word about the weather), with no reason and no time shown; words, captions and frames are three searches in three places; captions sample 3–5 frames a video and the frame index 8; a pet is not a subject anywhere: #582. The candidate list with paths and times is in `.scratch/demo-1227-pet-search/candidates.md` (not in git); no frame was looked at by a cloud model (rule 13), so Rick's eye is the first check. **Hallie on the Ultra, 12/30 18:47:** 'trouble reaching my language helper' — her host list is the M4 then the laptop, never this Mac. The M4's Ollama listens on loopback only since its 12/28 reboot (`OLLAMA_HOST` unset), the laptop lacks `qwen3.8:27b-mlx`, and the Ultra has the model and a running Ollama but is not in the list: #581. Until fixed: add `localhost` to Hallie's hosts in Settings on the Ultra (not tested). **Testbed status page — merged 12/30, running on the Ultra: `http://ricksultra.local:8791/`** (#580; DECISIONS 2026-12-30). Each Studio's running test lane, since when, and about how long is left, read from launchd; four states (running, idle, cannot tell, not reachable), 'idle' only for a Mac that was read; estimate = median of that lane's last 7 runs on that Mac. `scripts/testbed_status.py`, config `scripts/testbed_status.json`, `scripts/testbed_status_install.sh plan|install|uninstall`; text: `testbed_status.py show`. Reviewer agent, two rounds, both FIX then MERGE, all closed. On the merged tree: its file 109 passed (30 runs of 30 at 6 in parallel; also with 256 open files and under 3.9.6), Python lane 3,332 passed 0 failed 6 skipped, sensor lane GREEN 1,028, manifest 0 errors. **The M4 does not have it yet** (push, `git pull --ff-only` there, then the installer); until then the page reads 'M4 not reachable'. Limits: a run started by hand outside launchd is not seen; a job waiting on a lock reads as running; the kind of an `m4_run.sh` run (suite / corpus / testbed, read from its arguments) has not been seen on a real run. `docs/PROCESS.md` §8 gained one sentence for it: Rick's to review. **Tests on `main`.** M4 14:00 testbed 12/30 on `a6a391d5f` (before the push): app 15,521 passed, 0 failed, 68 skipped; Core 3,349 passed, 1 failed (`StateRootLockTests`, #537); gauntlet AMBER, 17 known issues; script tests GREEN, 3,221 passed; Hallie replay 'incomplete' 0 of 56 (#576). M4 watcher suite on `6953f7109` (17:00–17:24, after the push): RED on the same one Core test, app 15,521 passed, 0 failed. StateRootLock failed 2 of 2 on the M4 on 12/30 and is the only thing keeping its suite red. The `test_m4_host.py` teardown fix (`5463d06d1`) first runs in the M4's 12/31 14:00 script tests. Ultra nightly 12/29 02:00 on `72d157c2e`: app 15,522 passed, 1 failed (#578, a 34.5 ms main-actor stall against 16 ms; test not changed), Core 3,350 passed, 0 failed; Hallie replay strict 56 of 56; coverage 79.976 %. **M4 sanitizers 12/29** (by hand, on `a6a391d5f`, 15,421 tests each, 0 host restarts; the first complete runs since 12/13, after the Metal Toolchain was installed on the M4, #575): address + UB 0 reports, 7 tests failed (the same 7 as 12/12: four wall-clock limits #480, two CatalogRescueApply, SoundGradeReview2RealStop); thread 3 races, all inside mlx's C++ core, the same since 11/22, no `tsan.supp`: #579. **Do not kick the M4 nightly by hand right after a push: its watcher already runs the suite** (12/28: two suites shared the machine; the status page now shows it). **Power loss 12/28:** nothing damaged (catalog `quick_check` clean, 38,011 rows). **Branches:** local `main` and `metrics`; 13 `archive/<branch>` tags on GitHub (restore: `git branch <name> archive/<name>`); three November stashes remain. **A/V sync.** E3 (stock SyncNet, injected offsets, local) failed both 12/04 rules (5 % of passages confident against 20 %; ±160 ms flagged in 1 of 12 DV clips against 80 %). The lip-sync pass over the 191 important files is done (`.scratch/av-sync-e3/sweep.py report`): 34 judged (26 in sync, 7 off, 1 moves), 20 with one confident passage, 126 no reading, 11 no face; it gave no reading on 38 of the 54 files that carry a timestamp flag. It is a script, not in the app. Claude's recommendation: supporting evidence only where it reads; build nothing more until Rick has looked at the two strong files by eye. From the 12/22 year review: the two big misses of 2026 (recognising family members; A/V sync) both lacked a small labelled set and a stop rule before machinery was built — the 12/27 demo failure is the same shape from the user's side: the facts were in the catalog and no one question reached them.*

**Next (Rick's rulings):** push `main` (the status-page merge; the M4 gets the page after it); look at the candidates in `.scratch/demo-1227-pet-search/candidates.md` and say what 'find a person with a pet' should look like (#582: design and UI are his); Hallie's host order and the M4's `OLLAMA_HOST` (#581; carried since November); the PROCESS §8 sentence; look by eye at the two files lip-sync reads strongly off (the first two rows of 'Files to look at' in `sweep.py report`); where the M4's Hallie replay catalog comes from (#576); A/V sync after E3 — (a) lip-sync as supporting evidence only (SG-5 stage 6), or dropped; (b) the public-data test of a cloud model (an API key and a spend limit; no family media); whether the outside A/V brief stays in `docs/archive/research/` or leaves git; the 7 untracked `docs/reviews/codex/*2026-11-23.md` files in his checkout; #569 (Claude recommends A); #536; #559 wording; which downloaded models to keep and whether to uninstall exo's network daemon; #553 on tag `archive/fix/night-l`; #371; #551; #552; #541; #479; #263 item 3; #444 item 2; #452; #325 and #329 on their `archive/` tags; the 12 NEEDS-RICK rows in `.scratch/issue-triage-2026-12-04.md`. **Next (Claude):** after the push, pull and install the page on the M4 and check a real watcher run reads 'Suite for a push'; StateRootLock (#537; 2 of 2 red on the M4 12/30); #581 (this Mac first in Hallie's hosts when it holds the model); #578; #579; the two CatalogRescueApply sanitizer failures (not diagnosed); #575; #577; #565 items 1, 2, 4-6; #567; #547 redo with strict streams; the held #555 deleter redesign; #561–#563; the #533 store rebuild; file the lane gap (FindSimilarFootageJobTests is `blocked` in the manifest, so no pre-merge lane runs it); `timing_strict` is published but shown nowhere. **Carried (Issues):** Rick's second pass (structure v3) and the Angel spot test; wording for the 111 'decode stopped early' files; #545; stage 5; calibration by ear; #544; #543; #538; the shared-values P1; the Ultra Gauntlet UI rerun.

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
