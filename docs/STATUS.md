# Status — rewritten, never appended

*Updated 2026-12-29 (evening). **Main is local; GitHub is at `a6a391d5f`, behind by one tests-only merge (`5463d06d1`) and STATUS commits (not pushed): 94 open** (the count that decides version 7.0: fewer than 10, DECISIONS 2026-12-04). **Demo given 12/27** on Release `096a59f6a`. **Power loss 12/28 15:57.** Nothing was damaged: the checkout was clean, the catalog passed `quick_check` (38,011 rows), the lip-sync pass resumed from its 25th file. The M4 and the SanDisk (`.trash`) needed Rick at the hardware; both are back. `git fsck` complains only of a Finder `.DS_Store` in `.git/refs` (harmless; agents do not touch `.git`). **Tests on `main`.** M4 full testbed 12/28 22:55 on `a6a391d5f` — the first since 12/14, after the push and one `git pull` on the M4: suite GREEN, app 15,521 passed, 0 failed, 68 skipped; Core 3,350 passed, 0 failed, 9 skipped (StateRootLock passed); gauntlet AMBER, 17 known issues (unit 10, regression 7), the same count as 12/14, UI not run; script tests RED, 3,220 passed, 1 failed — a teardown race in `tests/test_m4_host.py` (the fake HOME removed under a host side the stand-in launchctl had started detached; Errno 66), fixed in merge `5463d06d1` (tests only; reviewer agent round 1 FIX then MERGE, closed in `ef41bb840`; on the merged tree: that file 26 passed 10 runs of 10, Python lane 3,223 passed 0 failed 6 skipped, sensor lane GREEN 1,028 tests). **The M4 has not run `5463d06d1`** (needs the push; its push watcher then runs the suite by itself). An earlier M4 run the same evening (17:55) is NOT a verdict: Claude kicked the nightly by hand two minutes after the M4's push watcher (`m4_watch.py`) had started its own suite for the new commit, so two full suites shared the machine minutes after a boot; each read one different app failure (keystroke budget #536; a catalog rescue-apply test that found its log empty), the gauntlet was skipped on the testbed lock, and `test_corpus_run.py` failed once on `hdiutil could not make a disk image`. None of the three repeated in the clean run. **Do not kick the M4 nightly by hand right after a push: the watcher already runs the suite.** Ultra nightly 12/28 02:00 on `08e91f89c`: app 15,523 passed, 0 failed; Core 1 failed (sound-spectrum memory bound), fixed in merge `9fcfc13ab`. Ultra nightly 12/29 02:00 on `72d157c2e` (the first full Ultra run on this `main`): app 15,522 passed, 1 failed, 66 skipped; Core 3,350 passed, 0 failed, 9 skipped; Hallie replay strict 56 of 56; coverage 79.976 %. The failure is `PeopleRosterReloadTests.theMainActorIsNotBlockedWhileThreeHundredPeopleAreRead()`: one main-actor stall of 34.5 ms against the 16 ms budget (strict), its hard ratio check passed, 2.2 ms the night before, first failure in two months of Ultra logs: #578, test not changed. The M4's 14:00 testbed of 12/29 skipped itself: the 12/28 21:47 rerun's rows are dated 12/29 UTC, so the guard read today as done for `a6a391d5f`. **M4 sanitizers:** the 12/26 (address) and 12/27 (thread) builds failed in 8 s because the M4's Xcode 27.3 had no Metal Toolchain (`xcodebuild -showComponent MetalToolchain`: uninstalled); installed 12/28 with `xcodebuild -downloadComponent MetalToolchain`, now the same toolchain as the Ultra. Both re-run by hand 12/29 on Rick's word (address 17:28–19:32, then thread 19:33–21:55; `a6a391d5f`; 15,421 tests each; 0 host restarts), the first complete runs since 12/13. **Address + UB: 0 reports**; row `tests-failed`, 7 failed, the same 7 as 12/12 (four raw wall-clock limits #480, two CatalogRescueApply #537, SoundGradeReview2RealStop). **Thread: `findings`, 3 races, all inside mlx's C++ core** (scheduler.h:117, scheduler.h:123, allocator.h:25; our frames are only the SigLIP callers), the same reports as every run since 11/22; there is no `tsan.supp`, so the row is red weekly for a reason nobody acts on: #579. 9 tests failed there, the same kinds. The lane has no Metal Toolchain check: #575. **M4 Hallie replay** reads 'incomplete, 0 of 56' every run this month: the M4's viewer-catalog copy is from 11/28 and its schema is behind the build (the refusal is right; the input is stale): #576. **Branches, 12/28:** local branches are `main` and `metrics` only. `main` (to `a6a391d5f`) and 13 `archive/<branch>` tags are on GitHub; the four stale remote branches are deleted, each after its archive tag on GitHub was confirmed at the same commit (`archive/feat/m4-gh-runner` was added for the one that had no tag). Restore a parked branch: `git branch <name> archive/<name>`. Three stashes from November remain. **A/V sync, 12/28.** E3 (stock SyncNet, 50 clips, injected offsets, local; `.scratch/av-sync-e3/out/report.md`) FAILS both rules set 12/04: 14 of 270 passages confident at 3 (5 %) against a 20 % stop rule; ±160 ms flagged in 1 of 12 DV clips against 80 %. What it reads is right (untouched originals at 0 or −1 frame; no confident reading on controls at confidence 2 or 3). Codex consult on GPT-6.3 Astra (`out/codex-astra-consult-2026-12-28.md`): no defensible threshold for this footage; untried leads SyncReward and Premisa; before any family clip goes to a cloud model, a 150-trial test on public data, then the rule 13 discussion. **Lip-sync pass over the 191 important files — done** (`.scratch/av-sync-e3/sweep.py report`, `out-sweep/verdicts.json`; confidence 2; a frame is 40 ms; a negative reading is sound late): 163 of 1,382 passages with a face are confident (12 %); 0 confident on the control (sound from 7 s away). 34 files judged: 26 read in sync, 7 read off, 1 moves along the file; 20 have one confident passage (not judged); 126 no reading; 11 no face. The eight flagged files are six recordings (names stay out of git: `out-sweep/verdicts.json`): one reads +3 on 9 of 12 passages (sound about 120 ms early; the strongest); one moves from −1 at 21 min to −4 at 42 min on 10 of 18 (and is 'ends apart' in the census); one reads −3 (2 of 4); three read −2, one frame beyond normal and weak. Unjudged single readings of +5 to +13 near the end of three long tape captures are what drift would look like. Against the 12/04 census: 54 of the 191 carry a timestamp flag and lip-sync gave no reading on 38 of them, so it cannot work through the timestamp queue. Claude's recommendation: supporting evidence only where it reads; build nothing more until Rick has looked at the two strong files by eye. Filed 12/27–12/28: #572, #573, #574, #575, #576, #577 (four other M4-run test classes with the same teardown shape, failing path only). From the 12/22 year review (conversation only): the two big misses of 2026 (recognising family members; A/V sync) both lacked a small labelled set and a stop rule before machinery was built; the first question for 2027 is how much media is actually promoted into the archive.*

**Next (Rick's rulings):** push `main` (one tests-only merge and STATUS commits ahead of GitHub); look by eye at the two files lip-sync reads strongly off (the first two rows of 'Files to look at' in `sweep.py report`) — the first real labels; where the M4's Hallie replay catalog comes from (#576); A/V sync after E3 — (a) lip-sync shown only as supporting evidence where it reads (SG-5 stage 6), or dropped; (b) the public-data test of a cloud model (needs an OpenAI API key and a spend limit; no family media); whether the outside A/V brief stays in `docs/archive/research/` or leaves git; the 7 untracked `docs/reviews/codex/*2026-11-23.md` files in his checkout (they count against the live-docs ceiling when tests run there); #569 (the catalog's video-only 'no sound' shortcut: A — one proof, B — label it 'the header lists no sound'; Claude recommends A); #536 keystroke budget (band on a busy host, or revisit 50 ms); #559 wording; which downloaded models to keep and whether to uninstall exo's network daemon (stale exo engine and an idle Ollama on 11500 on the Ultra were left running, not killed without his word); #553 on tag `archive/fix/night-l` (his look); #371; #551; #552; #541; #479; #263 item 3; #444 item 2; #452; #325 and #329 on their `archive/` tags; the 12 NEEDS-RICK rows in `.scratch/issue-triage-2026-12-04.md`. **Next (Claude):** the M4's run of `5463d06d1` after the push; #578 (roster stall budget); #579 (mlx races: bump mlx-swift or suppress with the issue number); StateRootLock (passed on the M4 12/28, still intermittent); #575; #577; #565 items 1, 2, 4-6; #567; #547 redo with strict streams; the held #555 deleter redesign; #561–#563; the #533 store rebuild; file the lane gap (FindSimilarFootageJobTests is `blocked` in the manifest, so no pre-merge lane runs it); `timing_strict` is published but shown nowhere. **Carried (Issues):** Rick's second pass (structure v3) and the Angel spot test; wording for the 111 'decode stopped early' files; #545; stage 5; calibration by ear; #544; #543; #538; the shared-values P1; StateRootLock (red since 11/22); the Ultra Gauntlet UI rerun.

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
