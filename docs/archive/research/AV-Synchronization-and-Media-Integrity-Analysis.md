# AV Synchronization and Media Integrity Analysis

**VideoScan engineering research brief**  
**Prepared for:** Rick, Claude, and Codex  
**Date:** 2026-12-27 | **Revision:** 0.1 — research proposal, not implementation  
**Scope:** Local-only, read-only analysis of legacy family recordings; no changes to the VideoScan repository.

## Executive summary

Build a batch-oriented media integrity analyzer that identifies recordings likely to have perceptible audio/video synchronization problems. The goal is triage, not perfect lip reading, restoration, or automatic modification of archival masters.

**Recommendation:** Start with FFprobe structural diagnostics and the pretrained SyncNet speech-to-mouth synchronization model. Estimate signed content offsets at multiple positions in each recording; fit constant offset, linear drift, and, where justified, piecewise models. Escalate only suspicious or poorly covered files to denser analysis. Evaluate general-event synchronization models (Synchformer and StreamSync) later for scenes with no visible speakers.

Present separate measures of **sync quality**, **assessment confidence**, and **coverage**, plus actionable timestamps and a signed offset estimate. A score of 95 must not merely mean that the container is well formed; a silent landscape or a distant speaker should be marked insufficient evidence, not passed or failed.

The project is realistic as an empirical research effort. Detecting a quarter-second drift in an hour of footage with several clear visible speakers is appreciably easier than proving every moment of that recording is synchronized. The critical unknown is model generalization to noisy, interlaced, low-resolution home videos, especially children and multiple speakers.

### Evidence legend

- **Verified (documentation):** Supported by the linked primary papers, code repositories or tool documentation reviewed for this brief.
- **Proposed:** Design decision or initial threshold for VideoScan; not an established standard.
- **Unverified:** Requires an experiment, license review, or inspection of the actual VideoScan repository. No model has been installed or benchmarked on Rick's Mac or recordings for this brief.

## 1. Requirements and non-goals

### Functional requirements

1. Iterate over cataloged media, including long Video8/MiniDV acquisitions, OBS FFV1/PCM MKV masters, ProRes editing copies, and H.264/AAC MP4 derivatives.
2. Detect fixed content offset, progressive relative clock drift, abrupt changes, and structural corruption as separate phenomena.
3. Produce a sortable 0–100 heuristic quality score when sufficient content evidence exists; support NULL (unknown), confidence, measured coverage, and explicit reason codes.
4. Retain evidence per time window, enabling one-click manual review in the Catalog tab.
5. Run fully on Rick's Apple Silicon Mac Studio; no account, cloud API, subscription, telemetry, or external media transfer required at runtime.
6. Preserve original files and metadata; caches and reports are disposable derivatives.
7. Support resumable batch processing, bounded resources, model-version provenance, and reproducibility.
8. Make media integrity extensible to audio clipping, silence, black frames, decode errors, frame duplication, tape dropout, and interlace issues without confusing these with semantic A/V sync.

### Non-goals for the initial release

- Continuous dense inference on every frame of every recording.
- Training a custom foundation model or performing face identification.
- Automatically fixing the source library or rewriting metadata.
- Treating generic speech transcription, duration equality, or a multimodal LLM's opinion as numerical timing ground truth.
- Certifying synchronization in unobservable scenes or proving that original tape content was synchronized.

## 2. Problem model

Use a common presentation timeline in seconds. Define the signed content offset throughout the system as

`delta(t) = t_audio(event) - t_video(event)`.

Positive offset means **audio is late**: a mouth closes or a clap is visible before its corresponding sound. Negative means audio leads. All model adapters must normalize their own shift signs to this convention, proven with known test data. Do not infer sign from a backend's undocumented output.

| Condition | Offset signature | Likely diagnostic implication |
|---|---|---|
| Fixed delay | Approximately horizontal, nonzero | Capture buffering, mux/trim offset, conversion |
| Clock drift | Smooth slope | Relative audio/video clock or rate mismatch |
| Step | Persistent jump near a boundary | Capture disruption, dropped material, edit or splice |
| Nonlinear / variable | Irregular but reproducible | Multiple effects; segment-level review |
| Unknown | Few usable observations or competing peaks | Need additional evidence; cannot conclude |

These signatures suggest mechanisms but do not establish causation. Tape splices, off-screen speakers, dubbed sound, post-production edits, sound travel time (~3 ms/m in air), and deliberate music overlays can create genuine content differences that should not be blindly corrected.

**Structural vs. content synchronization:** PTS/DTS, packet gaps, declared durations, stream start offsets and sample clocks are useful diagnostics, but the container can be perfectly compliant while the actual sound is a second late. Conversely, reordered video DTS, codec priming, edit lists and sparse streams may appear unusual without a perceptible problem.

## 3. Research and model selection

| Method | Verified capability / source | VideoScan use | Main limitation |
|---|---|---|---|
| FFprobe / FFmpeg [1–3] | Stream/packet/frame inspection, filtering, decoding | Baseline structural scan and deterministic preprocessing | Cannot establish lip sync from timestamps alone |
| SyncNet [4–6] | Learned correspondence of visible mouth motion and speech; estimates offset and feature similarity | Primary initial detector | Needs visible speech, appropriate crop and signal; bounded search |
| SyncNet packaging variant [7] | Third-party pip wrapper providing face tracks and sync measures | Potential easier runtime setup | Audit dependencies, checkpoint provenance and compatibility before adopting |
| TalkNet [8] | Detects active speakers using audio and visual features | Optional candidate selection / disambiguation | Not an offset estimator; large existing offsets can fool it |
| Synchformer [9] | General audiovisual synchronization with pretrained checkpoints and sparse-event benchmarks | Secondary backend for claps, music performance, impacts, etc. | Offset classes, training domain, checkpoint constraints; validate on VHS/Video8 |
| StreamSync [10] | Offset estimation across temporally streaming real-world video | Later comparison for sparse/intermittent evidence | Research implementation; runtime and resolution must be measured |
| AV-HuBERT [11] | Joint audio-visual speech representations | Future research feature extractor | Not a ready-made signed-offset detector; upstream archived |
| Classical event matching | Correlate localized motion transients against audio onset envelope | Cheap supplementary evidence for claps or impacts | Coincidental correlation, periodicity and occlusion |
| Apple Vision [12] | Native face detection, landmarks, tracking | Reuse/augment VideoScan candidate generation | Face detection alone says nothing about speech or sync |

### 3.1 SyncNet first

**Verified:** Chung and Zisserman's 2016 workshop work learns a two-stream embedding from speech and mouth images [4]. The reference Python repository offers pretrained weights, a CPU path and a CUDA path, face-track preprocessing, and offset estimation [5]. The source exposes a shift-search parameter (default 15 frames in the runner) [6]. At a model-input rate of 25 fps this corresponds to roughly ±600 ms with a nominal 40 ms shift grid; confirm the actual preprocessing and backend behavior at the chosen commit. Larger offsets require a larger supported search or coarse-to-fine search, with explicit boundary detection. The grid is not guaranteed measurement accuracy.

Conceptually, for each time index i and candidate audio shift k, compare embeddings:

```text
D(k) = robust_aggregate_i || video_embedding(i) - audio_embedding(i+k) ||₂
k*   = argmin_k D(k)
```

An informative segment has a reasonably distinctive minimum. The original model's confidence is based on the contrast between the minimum distance and typical distances across shifts; it is not a probability, and LSE-C/LSE-D names and conventions vary by wrapper. Persist the raw distances, minimum, margin, candidate offsets and quality indicators when available. Verify exact raw score definition for the pinned backend [6].

Use 6–12 seconds of continuous speech initially, reject very short tracks, profile/occluded mouths, cuts, and cases where too little valid overlap remains. If the best shift sits at a search boundary, flag **OUT_OF_RANGE** rather than accepting that value. Search across ±1–2 seconds if the backend supports it or by pre-shifting audio on a common timeline, then refine near the best hypothesis. Account for additional padding and exclude edge-only matches.

Multiple speakers: retain per-track candidate results; favor a unique convincing peak, not the nearest or largest face. If two credible tracks disagree, retain ambiguity. Never use a zero-offset active-speaker model as a hard gate before checking wider offsets: that would preferentially reject bad-sync files.

### 3.2 General event models

**Verified:** Synchformer includes pretrained synchronization models and datasets designed around intermittent or sparse audiovisual cues [9]. StreamSync explicitly addresses temporal streaming estimation [10]. Neither source establishes accuracy on Rick's library.

**Proposed:** Test general-event models only after establishing the speech baseline. Target scenes with visible percussive actions (hand claps, doors, instruments, candle blowing), not background music with unrelated motion. Capture the full class distribution or distance curve and account for model offset bin widths and search limits. Do not average raw SyncNet confidence with unrelated model logits; normalize separately using held-out data. Conflicting strong evidence should trigger review rather than averaging away an error.

## 4. Architecture and data flow

```mermaid
flowchart TD
    C[VideoScan catalog / standalone manifest] --> P[Probe source streams and presentation timeline]
    P --> S[Stratified candidate windows]
    S --> V[Local speech activity and visual face tracks]
    V --> A[SyncNet offset curve per usable track]
    S --> G[Optional general event backend]
    A --> E[Evidence gating and sign normalization]
    G --> E
    E --> F[Robust temporal fit and change detection]
    P --> Q[Structural integrity findings]
    F --> R[Quality / confidence / coverage report]
    Q --> R
    R --> D[JSON/JSONL results; catalog importer later]
    D --> U[Catalog triage and manual playback]
```

**Process boundaries:** Python owns media preparation, detector adapters, estimation and reporting; Swift owns user workflow, catalog scheduling/import and playback. Keep the prototype independent of Swift and GRDB until the benchmark demonstrates usefulness.

Input to a backend: source identifier, stream indices, common timeline origin, candidate range and decoded aligned media. Output: typed evidence, not a decision about the entire recording. Implement a deterministic null/mock backend to test the pipeline without ML weights.

### 4.1 Structural scan

- Enumerate video and audio streams, disposition, language, time bases, start times, durations, codecs, nominal/average FPS, field order, sample rate and channels.
- Select the intended program pair explicitly. Multiple audio tracks may need independent analyses; do not silently select commentary or a dubbed track.
- Inspect sampled packets/decoded frame presentation timestamps first; full streaming audit only when indicated. Evaluate gaps and timestamp resets in context of cadence, B-frame reordering, edits, encoder delay and time base.
- Record decoder errors, missing tracks, truncated output, differing endpoints and abnormal cadence. No audio => NOT_APPLICABLE for content sync; decode failure => ERROR, not low sync.
- Preserve the original integer timestamps and rational time bases in diagnostics where useful. Convert to a common reference, not separate per-stream normalized timelines.

Representative read-only commands (choose streams explicitly in code):

```bash
ffprobe -v error -show_format -show_streams -of json "$INPUT"
ffprobe -v error -select_streams v:0 -read_intervals 0%+30 \
  -show_packets -show_entries packet=pts,dts,pts_time,dts_time,duration_time,flags \
  -of json "$INPUT"
ffmpeg -nostdin -v error -xerror -i "$INPUT" \
  -map 0:v:0 -map 0:a:0 -f null -
```

The last command is an optional full decode audit, not a required step for every file. Interval seeking may begin at nearby keyframes, so actual timestamps, not requested seek times, define window membership.

### 4.2 Window selection and sampling

**Proposed defaults:** sparse initial scan of 24–40 windows (for a 60–90 minute recording), 8–12 seconds each, distributed across equal timeline bins with candidate retries within bins. Sample near the beginning and end, and on both sides of source discontinuities. Small clips can use most of their duration. Search windows may need additional guard time for the maximum shift and model context.

- Run inexpensive speech detection and face/landmark/track detection before heavier model inference.
- Select speech-active face tracks that remain visible and sufficiently large throughout a contiguous span; retain metrics on speech duration, crop size, face angle, blur and confidence.
- Avoid face-track IDs that identify family members; track IDs are local ephemeral indices.
- Choose disjoint evidence units for file-level confidence; overlapping windows on the same speech event should not inflate confidence.
- If suspect or near a decision boundary, refine around transitions and add early/late anchors. If nothing is visible, retry a bounded number of candidates, then report insufficient evidence.
- Set a deterministic seed and a hard limit on seconds decoded per asset. Distinguish scanned fraction from temporal spread and number of supported bins.

### 4.3 FFmpeg preprocessing without concealing the error

Use a read-only source decoder or FFmpeg subprocess. Model-specific analysis copies may be 25 fps progressive face tracks and 16 kHz mono PCM (confirm exact backend requirements). Never change a master.

Legacy pitfalls:
- Preserve NTSC rational rates (30000/1001, 24000/1001) and PAL rates. Do not relabel 29.97 fps as 30; this alone is roughly 1000 ppm, or 3.6 s/hour.
- Detect interlaced content and field order from metadata plus sampled analysis; only deinterlace when appropriate. Test bwdif/yadif at frame cadence versus field cadence and measure any group delay. Do not double-deinterlace already progressive OBS captures.
- Keep a shared time origin; don't use separate STARTPTS resets on extracted audio and video. Don't use asynchronous resampling, independent trimming to first event, or timestamp regeneration that could erase a real offset. Never use metadata equality to align content by assumption.
- CFR conversion for the ML input must respect source presentation time (drop/duplicate or interpolate with explicit frame-index mapping as needed). Log original and derived PTS; model offset is in derived-frame units.
- Convert audio to expected rate through ordinary rate conversion, not drift correction. Audit stereo downmix (phase cancellation can hide speech); allow selectable channel. Preserve missing leading/trailing intervals as masked gaps or faithful padding.
- Preserve original stream starts and audio codec delay handling; use a shared-clock clip format or explicit audio/video arrays and validity masks. Use keyframe seek + decode/discard to exact boundaries. Validate post-extraction timeline against the original using synthetic fixtures.
- Cache only necessary proxies, with a storage budget and cleanup policy. Pass filenames as argv (not shell interpolation); never execute code embedded in media or load arbitrary untrusted checkpoint objects.

A naive command such as extracting separate WAV and MP4 files from a window and independently rebasing timestamps can hide precisely the offset under investigation. Implement and test a shared-clock extraction contract before optimizing FFmpeg invocation.

## 5. Apple Silicon and offline execution

**Verified:** PyTorch has a Metal Performance Shaders (MPS) device backend [13]; the upstream SyncNet repository documents CPU and CUDA fallback [5]. This does **not** verify MPS support of SyncNet, face detectors, or dependencies. Apple Vision has documented tracking APIs [12].

### Recommended compatibility experiment

1. On the Mac Studio Ultra, use a clean arm64 Python environment and pin exact Python, PyTorch, torchvision, NumPy, SciPy, OpenCV and FFmpeg versions. Follow the pinned backend's compatible dependency list; do not blindly install latest.
2. Execute the official SyncNet demo on CPU (reference values may vary); establish reproducible CPU scores on our fixtures.
3. Audit hardcoded `.cuda()`, CUDA tensor types, device-specific weights, operations, precision and dependencies. Route all tensors and model weights through a device abstraction.
4. Test MPS against CPU on identical normalized inputs. Use float32 as baseline; keep robust regression in CPU double precision. Unsupported ops should cause explicit fallback or a recorded error; avoid silent mixing of results.
5. Benchmark CPU vs MPS end-to-end: cold startup, decode/seek, detection/tracking, embedding inference, regression, memory peak and sustained throughput. Synchronize accelerator timing; GPU speed alone may not matter if face detection or disk I/O dominates.
6. Consider Swift Vision/VideoToolbox preprocessing or Core ML export only if profiling justifies the maintenance cost. Validate numerical equivalence; hardware codecs may not accelerate FFV1 decoding.

Example local tooling setup (illustrative, not tested on Rick's machine):

```bash
uname -m
python3 -m venv .venv
source .venv/bin/activate
python -c 'import platform; print(platform.machine())'
ffmpeg -version
python -c 'import torch; print(torch.__version__, torch.backends.mps.is_available())'
```

### Local-only guarantee

Initial installation and checkpoint acquisition may require internet; no registration should be needed for public sources, subject to license/access checks. After deliberate offline installation, runtime must make zero outbound requests. Provision weights explicitly with checksums, model/weights license review, dependency lockfile and cached package wheels. Disable auto-download/download-on-first-use and telemetry. Run a smoke test with network disabled; a missing model produces a clear error, not a hidden download. Use only trusted pinned checkpoints (legacy pickle-containing weights may execute code when loaded). Do not transmit face crops, speech transcripts, embeddings, filenames or media. Store artifacts on user-controlled volumes; no need to use a generative audio or video service.

### Scheduling and provisional throughput

Treat these as planning scenarios, not measurements. Thirty 10-second analyzed windows per 90-minute recording = 300 s model input or 5.6% sampled duration (before retry/context overhead). With effective end-to-end processing at 0.5x, 2x or 5x selected-video real time, this amounts to ~10, 2.5 or 1 minute per file, plus seek/initial scanning costs. Measure actual wall time on masters vs proxies; 1000 files could take hours or days.

Start with one model worker, one or two decoder processes, adjustable CPU threads, bounded queues, and an I/O budget for the LaCie archive drive. Pause/resume overnight jobs, cache by source fingerprint and analysis version, keep model loaded across windows, and avoid simultaneous heavyweight VideoScan tasks until measured. Report throughput in both file-hours processed/wall-hour and selected-video seconds/wall-second; state setup and retries.

## 6. Offset, drift and discontinuity mathematics

For reliable window centers t_i in source-relative seconds, store estimates d_i in milliseconds and raw evidence. Use a calibrated uncertainty s_i and fit via robust weighting (e.g. Huber regression with inverse-variance weights capped to prevent domination; if uncertainties uncalibrated, use equal weights after gating).

```text
d_i = b + m (t_i - t_ref) + epsilon_i
b: offset at reference time t_ref (ms)
m: slope (ms/s)
relative_drift_ppm = 1000 * m
delta_end - delta_start = m * duration_s
```

Use a reference near the weighted middle of the observation times for numerical conditioning. Store t_ref and b together, plus the derived t=0 intercept if the extrapolation is meaningful. A positive slope means sound becomes increasingly late. At 100 ppm, m=0.1 ms/s; after 90 minutes, accumulated drift = 540 ms (about 16.2 NTSC frames). At 25 fps the detector's nominal 40 ms grid can still yield a slope estimate over widely spaced observations, but precision depends on noise and coverage.

Fit candidates:
- M0: zero or negligible offset.
- M1: fixed offset (robust weighted median).
- M2: linear drift (Huber or Theil–Sen baseline).
- M3: one or more piecewise constant/linear sections with change-point penalty.

Compare robust residuals, penalize complexity, and require minimum support on both sides of every proposed change point. A discontinuity is localized only between the last pre-step and first post-step samples, not at a made-up exact frame. Refine sample density around suspected jumps. Separate repeated evidence on independent scenes from repeated overlapping crops. Bootstrap by scene/bin (not individual correlated frames) to estimate uncertainty; with too few clusters report unavailable. Flag conflict and nonstationarity rather than forcing a line. Do not extrapolate through unobserved regions as though measured.

### Example (simulated, not actual library measurements)

| Time (min) | Measured audio lag (ms) | Predicted lag (ms) |
|---:|---:|---:|
| 0 | 20 | 20 |
| 15 | 120 | 110 |
| 30 | 180 | 200 |
| 45 | 290 | 290 |
| 60 | 400 | 380 |
| 75 | 440 | 470 |
| 90 | 560 | 560 |

An illustrative fit of 20 ms intercept and 100 ppm drift explains the trend. Actual fitting should compute coefficients and uncertainty from the observations.

## 7. Quality, confidence, and coverage

### 7.1 Operational definition (proposed v0, calibrate before shipping)

Quality means the severity of **measured synchronization**; confidence means how trustworthy and representative the measurements are. Neither is initially a statistical probability. Structural problems are a separate outcome. A quality score of 90 is not a 90% probability of correct sync.

For each accepted evidence cluster compute absolute lag e_i=abs(d_i). Store signed offset independently. A prototype loss mapping using linear interpolation between anchors:

| Absolute lag (ms) | 0–40 | 80 | 120 | 200 | 350 | 500+ |
|---|---:|---:|---:|---:|---:|---:|
| Window quality q(e) | 100 | 90 | 80 | 65 | 35 | 0 |

Symmetric tolerance is a pragmatic starting choice, not an industry perceptual standard; audio-leading and audio-lagging can have different perceived tolerances. Later calibrate separate anchors if justified.

For independent usable clusters, calculate representative error E50 (median), E90 (90th percentile), and a corroborated sustained high-error value Ebad, if present. Compute proposed score:

```text
Q = round(min(0.4*q(E50) + 0.6*q(E90), q(Ebad) if corroborated else 100))
```

Ebad is the median absolute offset of a sustained suspected section (>=2 independent windows with coherent signed lag, or clear bracketing plus reviewed evidence). This prevents a mostly good recording with a verified bad region from escaping triage. Weight bins/sections fairly, not number of model frames. Calibration may replace these anchors or aggregation; record scoring_version. Report E50/E90, peak sustained offset and measured drift separately.

- 90–100: good within observed evidence.
- 80–89: minor deviation.
- 70–79: review candidate.
- 0–69: suspected significant problem.
- NULL: unavailable or insufficient evidence.

### 7.2 Evidence and confidence

Gate each observation on valid alignment, sufficient speech/event, usable visible track, unambiguous distance/class peak, plausible search range and signal quality. A low raw SyncNet confidence does not mean a synchronization failure. Learn backend-specific gating against known fixtures, including large offsets. Initially require at least three independent windows across at least two distinct timeline bins for a provisional file score; a very short clip can qualify with one high-quality continuous segment under a documented short-clip rule.

One deliberately simple heuristic, scaled 0–1:

```text
C = 100 * (0.40*R + 0.30*B + 0.20*N + 0.10*A)
R = average calibrated reliability of accepted independent clusters
B = number of supported temporal bins / number of intended bins
N = min(1, independent_cluster_count / target_count)
A = evidence consistency / fit-support score (after allowing plausible jumps)
```

Inputs are bounded [0,1]. Until calibrated, R is a heuristic (or unavailable), not a probability. Flag weak coverage separately even if C is high; for example, require C>=75 AND B>=0.6 to display a green file-level PASS, subject to benchmark adjustment. Lack of early/late evidence blocks a full-duration drift claim. If no adequate observations, return Q=NULL and confidence low or unavailable; do not report Q=100.

Persist:
- Number of attempted/accepted/rejected windows and unique supported bins.
- Fraction of actual duration analyzed (union of intervals), earliest/latest evidence and evidence span.
- Offset uncertainty, fit residual, boundary flags, candidate reason codes.
- Evidence locations for the worst sections and for representative good windows.

### 7.3 Review states

| State | Meaning |
|---|---|
| PASS | Quality >=90, adequate confidence and coverage; structural warnings surfaced separately |
| REVIEW | Borderline quality, partial coverage, conflicting evidence, or isolated severe observation |
| SUSPECT | Quality <70 with sufficiently reliable corroboration |
| INSUFFICIENT | Content cannot be assessed reliably; optionally show provisional local findings |
| NOT_APPLICABLE | No selected audio/video pair |
| ERROR | Probe, decode, inference, permissions or cancellation issue (cancellation recorded separately) |

A convincing bad segment may warrant REVIEW/SUSPECT even if coverage of the rest of the file is inadequate. Never give a broad PASS for sparse evidence.

## 8. Python prototype interface

**Proposed**, not existing VideoScan commands. Begin in a standalone research directory and export JSON; no writes to catalog.

```bash
python -m avsync probe "/archive/sample.mkv" --json probe.json
python -m avsync analyze "/archive/sample.mkv" --video-stream 0 --audio-stream 1 \
  --backend syncnet --device cpu --model-dir ./models --offline \
  --windows 32 --window-sec 10 --max-shift-ms 1500 --output result.json
python -m avsync batch --manifest media.jsonl --output-dir results \
  --resume --jobs 1 --device auto --offline
python -m avsync benchmark --manifest fixtures.jsonl --output-dir benchmark \
  --backend syncnet --device cpu --offline
```

Specify stream selectors as absolute FFprobe stream indices; test selected pair validation. `auto` selects a tested device (MPS only if capability/calibration known); log actual backend and fallback. CLI exit codes: 0 report completed (including SUSPECT/INSUFFICIENT), 2 bad arguments/config, 3 read/decode error on single file, 4 unavailable backend, 5 partial batch processing failure; use 130 for interrupt. Stdout for JSON when requested; progress and diagnostics stderr. Atomic temp-file write + rename, checkpoint each asset, no source mutation. Log a structured run ID, elapsed times, cache hit and reason counts. A manifest uses one JSON object per file with asset_id/path and optional stream selectors.

Suggested module split:

```text
avsync/
  cli.py          # arguments, progress, cancellation
  media.py        # ffprobe, source timing, extraction contract
  candidates.py   # stratification, VAD, face/event screening
  backends/       # protocol, syncnet, mock, later general events
  estimate.py     # robust temporal models
  scoring.py      # versioned calibration and state machine
  report.py       # versioned JSON, provenance, atomic outputs
  bench.py        # deterministic fixtures and evaluation
  tests/
```

Backend interface (pseudocode/type contract):

```python
class SyncBackend(Protocol):
    def measure(self, clip: AlignedClip,
                max_shift_ms: int) -> list[WindowEvidence]: ...
```

Use typed dataclasses and validation; timestamps in integer microseconds at persistence boundaries, offsets and slopes as floats internally. JSON should use null rather than NaN. Attach detector ID, version/commit, model SHA-256, native offset sign, normalized sign, preprocessing version, config hash and evidence-rejection reasons.

Example result payload (invented values):

```json
{
  "schema_version": 1,
  "asset_id": "example-42",
  "source_fingerprint": "example-only",
  "selected_streams": {"video": 0, "audio": 1},
  "backend": {"name": "syncnet", "device": "cpu", "version": "pinned-at-install"},
  "scoring_version": "prototype-v0",
  "duration_us": 5400000000,
  "state": "SUSPECT",
  "quality": 20,
  "confidence": 83,
  "coverage": {"attempted": 32, "accepted": 24, "bins_supported": 18,
               "bins_total": 24, "analyzed_fraction": 0.044},
  "fit": {"kind": "linear", "reference_us": 0, "offset_ms": 20,
          "drift_ppm": 100, "residual_mad_ms": 30},
  "findings": [{"code": "PROGRESSIVE_DRIFT", "start_us": 3600000000,
                "end_us": 5400000000, "note": "Review near end"}],
  "windows": [{"center_us": 4500000000, "offset_ms": 470,
               "accepted": true, "raw_confidence": 8.1}]
}
```

Illustrative payload omits full provenance/uncertainty fields and other windows for readability. Use a schema validator and retain raw evidence for recalculating and comparing scoring versions.

## 9. GRDB and Catalog integration proposal

**Unverified:** Existing table names, ID type, catalog migration chain, Swift target boundaries and job scheduler have not been inspected. The following SQL is a conceptual SQLite schema for a subsequent GRDB migration, not an instruction to run it on production. Match the existing asset primary key type and lifecycle, replace placeholder references, and test on a disposable catalog snapshot first.

```sql
CREATE TABLE media_integrity_run (
    id TEXT PRIMARY KEY,
    asset_id TEXT NOT NULL,            -- adapt to actual catalog FK and type
    source_fingerprint TEXT NOT NULL,
    video_stream INTEGER,              -- NULL if no applicable stream
    audio_stream INTEGER,
    analyzer_version TEXT NOT NULL,
    config_hash TEXT NOT NULL,
    model_id TEXT NOT NULL,
    model_sha256 TEXT,
    preprocess_version TEXT NOT NULL,
    scoring_version TEXT NOT NULL,
    device TEXT NOT NULL,
    created_at TEXT NOT NULL,          -- UTC ISO-8601
    job_status TEXT NOT NULL CHECK(job_status IN
        ('queued','running','completed','failed','cancelled')),
    result_state TEXT CHECK(result_state IN
        ('PASS','REVIEW','SUSPECT','INSUFFICIENT','NOT_APPLICABLE','ERROR')),
    quality INTEGER CHECK(quality BETWEEN 0 AND 100),
    confidence INTEGER CHECK(confidence BETWEEN 0 AND 100),
    duration_us INTEGER,
    attempted_windows INTEGER NOT NULL DEFAULT 0,
    accepted_windows INTEGER NOT NULL DEFAULT 0,
    supported_bins INTEGER,
    total_bins INTEGER,
    analyzed_fraction REAL CHECK(analyzed_fraction BETWEEN 0 AND 1),
    fit_kind TEXT,
    fit_reference_us INTEGER,
    offset_ms REAL,
    drift_ppm REAL,
    residual_mad_ms REAL,
    fit_json TEXT,
    structural_json TEXT,
    error_text TEXT,
    finished_at TEXT
);
CREATE INDEX media_integrity_asset_idx
    ON media_integrity_run(asset_id, created_at DESC);
CREATE INDEX media_integrity_review_idx
    ON media_integrity_run(result_state, quality, confidence);
CREATE INDEX media_integrity_reuse_idx
    ON media_integrity_run(asset_id, source_fingerprint, video_stream,
                           audio_stream, analyzer_version, config_hash,
                           model_id, scoring_version, job_status);

CREATE TABLE media_sync_window (
    id INTEGER PRIMARY KEY,
    run_id TEXT NOT NULL REFERENCES media_integrity_run(id) ON DELETE CASCADE,
    start_us INTEGER NOT NULL,
    end_us INTEGER NOT NULL CHECK(end_us > start_us),
    track_id TEXT,                    -- ephemeral within run
    evidence_kind TEXT NOT NULL,      -- speech / transient / general
    backend_id TEXT NOT NULL,
    accepted INTEGER NOT NULL CHECK(accepted IN (0,1)),
    offset_ms REAL,
    uncertainty_ms REAL,
    raw_confidence REAL,
    raw_distance REAL,
    reason_code TEXT,
    details_json TEXT
);
CREATE INDEX media_sync_window_time_idx
    ON media_sync_window(run_id, start_us);

CREATE TABLE media_integrity_finding (
    id INTEGER PRIMARY KEY,
    run_id TEXT NOT NULL REFERENCES media_integrity_run(id) ON DELETE CASCADE,
    finding_code TEXT NOT NULL,
    domain TEXT NOT NULL,              -- sync / structural / audio / video
    severity TEXT NOT NULL,
    start_us INTEGER,
    end_us INTEGER,
    detail_json TEXT
);
CREATE INDEX media_integrity_finding_idx
    ON media_integrity_finding(run_id, start_us);
```

GRDB [14] offers SQLite integration and migrations. Define an additive migration via the actual existing DatabaseMigrator, enable/enforce foreign keys, add the real asset FK as appropriate, and use the existing database writer. Python emits immutable files; Swift imports in a transaction (run + windows + findings). No second Python process writing concurrently to the production database. Set a small transaction boundary per asset; handle stale results if fingerprint/selected streams changed during processing. Keep previous runs for audit and explicit scoring recalibration. Use run IDs for idempotent import. Include model checksum and device in reuse policy where numerically relevant; file fingerprint should include size, high-resolution mtime and a content hash or an existing trusted catalog identity plus validation. Never rely on path alone. Apply a retention policy to detailed raw arrays/caches independent of summary rows. Do not store biometric templates.

### UI concept (Catalog)

Add a sortable optional column "AV Sync", e.g. `97 / High`, `54 / High`, `— / Insufficient`. Filters: suspected, review, unassessed, analysis errors, structural warnings. On selection, show signed offset, trend (ppm), observed span, quality/confidence and reasons. Plot accepted and rejected offset evidence vs. source time with distinct shapes, fit line and uncertainty, supported bins, and markers for step brackets. Clicking a finding seeks the original playback to the associated range for manual comparison. Use optional temporary preview with audio shift only after explicit request; no source changes. Store manual verdict and reviewer notes separately from machine scores (future table).

## 10. Ground-truth benchmark

### A. Establish clean reference material

1. Start with 10–20 independent source scenes from known or manually reviewed recordings spanning years, formats, noise, ages, lighting, camera motion and speech styles. Include long sequences with distributed clear speech. Include negative/unassessable controls: landscapes, silence, offscreen narration, music overlays, dubbed sound, distant faces and crowded scenes.
2. Supplement with an original newly recorded close-range clap/flash or piano-key/percussive-action clip (wired audio if possible), with independently verifiable timing. Human annotations of existing lip sync are approximate: mark an uncertainty interval and use consensus review, not false exact ground truth.
3. Separate calibration and test splits by original tape/session/scene before generating variants. All perturbations of one source belong to one split to prevent leakage.
4. Record source hash, base alignment residual and annotation uncertainty, perturbation parameters, valid overlap and derived asset checksum in fixtures.jsonl.

### B. Injection matrix

| Family | Conditions |
|---|---|
| Control | Untouched and sham re-encoded copy; identical preprocessing for controls |
| Fixed offset | 0, ±40, ±80, ±120, ±250, ±500, ±1000, ±2000 ms |
| Drift | ±50, ±100, ±200, ±500, ±1000 ppm over sufficient duration |
| Steps | ±250/500 ms near 25%, 50%, 75%; both directions, combined offsets |
| Compound | Initial offset plus drift, multiple steps, direction reversal |
| Integrity | Missing packets, dropped/duplicated frames, start trim, timestamp gaps, audio clipping, silence |
| Robustness | Interlace, recompression, scale, blur, noise, crop, multi-speaker, soundtrack-only |
| Boundaries | Shift beyond search limit, very short clips, low confidence, no audio |

Do not form an enormous Cartesian product. Use a balanced subset per session, then expand failure categories. Keep all variants in an isolated fixture directory; never write over source. For drift use long enough content—100 ppm needs 20 min to accumulate 120 ms; a 5-second clip cannot establish it reliably.

### C. Deterministic FFmpeg examples

Illustrative fixture commands on a verified aligned, zero-origin test input with one video and one audio stream. Re-encode audio to avoid codec priming ambiguity (PCM MKV); use stream copy for video when compatible with normalized fixture timestamps. Explicit `-shortest` trims nonoverlapping ends; exclude artificial silence/padding/endpoints from evaluation and verify actual decoded duration/PTS. These examples must be validated against known markers before use.

```bash
# Audio late by 250 ms; insert silence across all channels.
ffmpeg -nostdin -n -i clean.mkv -map 0:v:0 -map 0:a:0 \
  -c:v copy -af 'adelay=250:all=1' -c:a pcm_s16le -shortest late250.mkv

# Audio early by 250 ms; remove initial audio and reset relative to common origin.
ffmpeg -nostdin -n -i clean.mkv -map 0:v:0 -map 0:a:0 \
  -c:v copy -af 'atrim=start=0.250,asetpts=PTS-STARTPTS' \
  -c:a pcm_s16le -shortest early250.mkv

# Audio becomes progressively late by 100 ppm:
# tempo < 1 stretches audio duration by 1.0001.
ffmpeg -nostdin -n -i clean.mkv -map 0:v:0 -map 0:a:0 \
  -c:v copy -af 'atempo=0.999900009999' -c:a pcm_s16le \
  -shortest drift_plus100ppm.mkv
```

`atempo` is a pitch-preserving filter and its realized time mapping can exhibit small local irregularities. For precise clock-drift fixtures use explicit sample-index time scaling / resampling with a rational ratio and verify actual event positions; compare both time-warp methods. For exact shifts, synthesize PCM with sample-index padding/trimming (250 ms = 12,000 samples at 48 kHz), not just a changed container timestamp. Separately generate timestamp-only anomalies to test structural classification. To inject a positive step at t0, splice a fixed number of silence samples into the audio at t0 and truncate overlapping output to video duration; for a negative step remove samples there. Record invalid/silence regions and avoid inference around the splice itself. Use identical controls with no insertion/removal. Validate with a timed marker sequence and decoded audio samples/frames rather than assuming FFmpeg's declared duration proves correctness.

### D. Evaluation metrics and go/no-go targets

Measure:
- MAE, median, P90 of absolute offset estimation error on known usable windows; sign accuracy for measurable lags.
- Drift ppm error and endpoint lag error on observable spans; confidence intervals by tape/session.
- Step detection recall, precision and bracket width; separate detection from precise localization.
- File-level precision/recall, false-positive rate, false-PASS rate, PR curve for SUSPECT/REVIEW vs injected severity. Report unknown/error rate separately; don't discard failed cases to inflate accuracy.
- Calibration reliability / empirical correctness versus confidence buckets; quality monotonicity as injected lag increases.
- CPU/MPS agreement, runtime, memory, I/O, storage and number of candidate retries; report by legacy format and evidence conditions.

**Initial proposed acceptance targets (not achieved):** on held-out *assessable* recordings, median signed-offset absolute error <=80 ms, >=90% recall for sustained >=250 ms errors, <=10% false suspicion on verified aligned controls, and no confident PASS on clips beyond search range or with no evidence. For long, well-covered files, endpoint drift error <=100 ms over assessed span and drift sign correct for significant accumulated errors. Track fraction of entire library that is assessable as a separate metric. These are research gates, not guarantees; revise based on human review cost. Prioritize avoiding false PASS for severe error while controlling the manual queue.

## 11. Phased implementation plan

| Phase | Deliverable | Exit criteria |
|---|---|---|
| 0 — research/setup | Local CPU demo, dependency/checkpoint inventory, fixture corpus, source-clock conventions | Known test offset sign and timing verified; licenses and offline operation checked |
| 1 — structural prototype | Probe CLI, JSON schema, mock backend, shared-clock extraction, synthetic tests | Originals unchanged; no offset erased during extraction; malformed input handled |
| 2 — speech baseline | SyncNet adapter, tracking, sparse sampling, robust offset/drift fit, confidence v0 | Held-out report and failure analysis against targets; no benchmark leakage |
| 3 — performance/robustness | MPS experiment, CPU baseline comparison, coverage/refinement, cancellation/resume | Repeatable CPU vs MPS comparison, bounded resource use, network-off batch passes |
| 4 — pilot | 20–50 representative real files, blind manual review and adjusted grading | Useful triage rate, manageable false positives, thresholds frozen/versioned |
| 5 — integration | Additive GRDB migration, JSON import, Catalog status and evidence timeline | Migration on test copy, idempotent import, stale-result detection, source untouched |
| 6 — expansion | General-event model evaluation, broader integrity checks | Measurable incremental coverage/precision; reject backends that do not improve results |
| 7 — optional repair | Separate preview/export with explicit approval and provenance | Independent post-fix verification; archival master unchanged |

Do not estimate calendar completion until Phase 0 resolves library compatibility. At review checkpoints, compare this plan with existing VideoScan architecture rather than introducing parallel scheduling or database systems unnecessarily.

### Repair considerations (future, not implemented)

If the measured mapping of audio event time to video event time is a = v + b + m*v using consistent **seconds** units and zero reference, the inverse correction is v = (a-b)/(1+m). For b>0 audio is advanced; m>0 requires speeding up audio by factor 1+m (e.g. 1.0001 for 100 ppm). In practice handle boundaries, origin, sample alignment and codec delay; use explicit preview and residual analysis. Piecewise correction requires separate segment decisions and careful transition handling; may reveal missing audio that cannot be reconstructed. No blanket global correction of a step-discontinuous file. Never overwrite archival media.

## 12. Risk register and review questions

| Risk | Mitigation |
|---|---|
| Domain mismatch: legacy children, soft faces, interlace | Stratify fixtures, benchmark and reject low-evidence windows |
| False PASS due to candidate selection | Search over offsets before hard ASD gating; require coverage; include off-range controls |
| Common timeline accidentally normalized away | Explicit timeline contract, marker fixtures, compare original and extracted timestamps |
| Large offsets beyond detector range | Boundary rejection; multiscale search, expanded context, unknown if not measurable |
| Periodic actions or competing speakers | Peak ambiguity rejection, independent corroboration |
| Incorrect clock model around edits | Compare fixed/linear/piecewise fit; restrict model to observed spans |
| CPU/MPS discrepancies or unsupported layer | CPU baseline, pinned dependencies, parity tests; explicit fallback |
| Research code licensing / model distribution | Review code and weights separately; no assumed redistribution permission |
| Catalog coupling too early | JSON standalone interface; migration only after validated pilot |
| Resource saturation or archived-drive churn | Bounded jobs; sparse seeking; caching; pause/resume |
| Private family data exposure | Local-only execution; no downloads at runtime; no persistent identity embeddings |

**Rick:** What review burden is acceptable (e.g. prioritize catching >=250 ms errors even if 1 in 10 candidates is a false alarm)? Select several trusted aligned and suspect clips; choose archival versus derivative pairs and preferred review player.

**Claude:** Review failure modes, confidence calibration and timebase mathematics independently. Challenge the phase gates and survey better general-event offset models if SyncNet coverage is poor.

**Codex:** Inspect existing schema and media utilities only when authorized; propose minimal integration boundaries. First implement standalone timebase fixture generator, shared-clock extractor and offset sign tests, then run CPU reference. Report exact model/dependency versions and measurable results before making catalog changes.

## 13. References and verification notes

Primary documentation and repositories consulted 2026-12-27. Links intentionally point to upstream sources; pin a specific commit/tag and model checksums during implementation. Documentation-level verification is not equivalent to testing or licensing approval.

1. [FFprobe documentation](https://ffmpeg.org/ffprobe-all.html) — stream, packet, frame and interval probing.
2. [FFmpeg filter reference](https://ffmpeg.org/ffmpeg-filters.html) — adelay, atrim, atempo, resampling, deinterlacing and PTS filters.
3. [FFmpeg documentation](https://ffmpeg.org/ffmpeg.html) — command and timestamp handling (implementation team should confirm exact installed version semantics).
4. J. S. Chung and A. Zisserman, [Out of time: automated lip sync in the wild](https://www.robots.ox.ac.uk/~vgg/publications/2016/Chung16a/), ACCV workshop 2016; [Oxford repository / published proceedings](https://ora.ox.ac.uk/objects/uuid%3A6bdd4768-6fbd-40ac-8efc-edca8a0325b3), DOI 10.1007/978-3-319-54427-4_19.
5. [Official SyncNet Python repository](https://github.com/joonson/syncnet_python) and [Oxford model/demo page](https://www.robots.ox.ac.uk/~vgg/software/lipsync/) — CPU/CUDA, pretrained model, pipeline.
6. [SyncNet runner](https://github.com/joonson/syncnet_python/blob/master/run_syncnet.py) and [SyncNetInstance.py](https://github.com/joonson/syncnet_python/blob/master/SyncNetInstance.py) — inspect search range and confidence implementation when pinning.
7. [Third-party syncnet-python PyPI package](https://pypi.org/project/syncnet-python/) — candidate packaging, not official distribution endorsement.
8. [TalkNet paper](https://arxiv.org/abs/2107.06592) and [code](https://github.com/TaoRuijie/TalkNet-ASD) — active speaker detection.
9. [Synchformer project](https://www.robots.ox.ac.uk/~vgg/research/synchformer/) and [code/checkpoints](https://github.com/v-iashin/Synchformer) — general-purpose audio-visual synchronization and sparse-event evidence.
10. [StreamSync repository](https://github.com/jvoas655/StreamSync) — temporally streaming audio-visual synchronization, WACV 2025.
11. [AV-HuBERT paper](https://arxiv.org/abs/2201.02184) and [archived code](https://github.com/facebookresearch/av_hubert) — general joint speech representations.
12. [Apple Vision face tracking documentation](https://developer.apple.com/documentation/vision/tracking-the-user-s-face-in-real-time) — native preprocessing option.
13. [PyTorch MPS backend documentation](https://docs.pytorch.org/docs/main/notes/mps.html) — general Apple GPU support, not specific model compatibility.
14. [GRDB.swift repository and documentation links](https://github.com/groue/GRDB.swift) — SQLite integration; check VideoScan's pinned GRDB API version.

## Final recommendation

Proceed with the local, standalone proof of concept. Use the FFprobe + SyncNet path for numerical measurements, validate on deliberately injected offsets and drift, and resist catalog integration or repair automation until the data justify it. The highest-value outcome is a trustworthy prioritized manual-inspection queue with evidence timestamps, not a superficially precise percentage for every video.

**Status:** Research design only. No existing repository inspected or modified; no media uploaded; no models downloaded or run; Apple Silicon performance, thresholds, model licensing and exact schema mapping remain open verification items.
