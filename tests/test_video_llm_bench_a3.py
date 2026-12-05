"""tools/video-llm-bench/bench.py — approach a3-py (Qwen3-VL-32B on the Rick-dated stratum).

No model, no media, no catalog: venv/bin/python3 -m pytest tests/test_video_llm_bench_a3.py.
Covers the registry entry, the pure clip selector (`--stratum-prefix`, the one new knob),
the A3-vs-A2 reading with a missing baseline, the A3 Markdown's privacy, and the summary order.
Shares the handmade run with the A2 tests so the same `bench` module object is under test.
"""
from __future__ import annotations

import argparse
import json
import re

import pytest

from test_video_llm_bench_a2 import PROPER_NOUNS, bench, digest_for, handmade_run


def test_a3_is_registered_with_the_32b_model_through_a2s_paths():
    spec = bench.APPROACHES["a3-py"]
    assert spec["cls"] is bench.A3Python and spec["model"] == "mlx-community/Qwen3-VL-32B-Instruct-4bit"
    assert spec["windows"] is True and spec["ocr_sampler"] == bench.OCR_SAMPLER_STILLS
    assert spec["default_frames"] == bench.APPROACHES["a2-py"]["default_frames"]
    approach = bench.resolve_approach("a3-py", "/m/32b")
    assert isinstance(approach, bench.A1Python) and approach.id == "a3-py" and approach.model_id == bench.A3_MODEL_ID
    assert bench.factory_ref_for_approach("a3-py", "/m/32b") == "approach:a3-py:/m/32b"
    assert bench.make_parser().parse_args(["run", "--manifest", "m", "--out", "o", "--approach", "a3-py",
                                           "--stratum-prefix", "rick-dated/"]).stratum_prefix == "rick-dated/"


def entry(i, corpus="era", stratum="rick-dated/1990s", duration=400.0):
    return {"digest": "{:064x}".format(i), "path": "/Volumes/FamilyArchive/x{}.mov".format(i), "duration_s": duration,
            "corpus": corpus, "stratum": stratum, "truth": {"year": 1991}}


def test_select_entries_is_pure_and_names_the_selection():
    entries = [entry(1), entry(2, stratum="rick-dated/1980s"), entry(3, stratum="camera/2020s/hevc"),
               entry(4, corpus="ocr", stratum="ocr/dvvideo"), entry(5, stratum="rick-dated/2000s", duration=30.0)]
    chosen, word = bench.select_entries(entries)
    assert [e["digest"] for e in chosen] == [e["digest"] for e in entries] and word is None
    chosen, word = bench.select_entries(entries, stratum_prefix="rick-dated/")
    assert [int(e["digest"], 16) for e in chosen] == [1, 2, 5] and word == "stratum-rick-dated"
    chosen, word = bench.select_entries(entries, corpus="era", stratum_prefix="rick-dated/", limit=2)
    assert [int(e["digest"], 16) for e in chosen] == [1, 2]
    chosen, word = bench.select_entries(entries, stratum_prefix="rick-dated/", smoke=2)
    assert [int(e["digest"], 16) for e in chosen] == [1, 2], "smoke picks one ≥ 60 s clip per decade inside the stratum"
    assert word == "stratum-rick-dated+stratified-smoke-2"
    assert bench.select_entries(entries, stratum_prefix="vhs/")[0] == []
    assert len(entries) == 5, "the input list is never mutated"


def test_a3_reading_against_a2_and_without_it(tmp_path):
    a3_dir, manifest = handmade_run(tmp_path, "a3-py", bench.A3_MODEL_ID)
    a2_dir, _ = handmade_run(tmp_path, "a2-py", bench.A2_MODEL_ID, era_range=(1980, 1990))
    a3 = bench.summarize_a1_run(a3_dir, manifest)
    a2 = bench.summarize_a1_run(a2_dir, manifest)
    lines = bench.a3_reading(a3, a2)
    assert len(lines) == 2
    assert "MAE A2 6.0 → A3 1.0 y" in lines[0]
    assert lines[1].startswith("2. **Cost, 32B vs 8B:**") and "Rick-dated stratum only" in lines[1]
    alone = bench.a3_reading(a3, None)
    assert "MAE A2 — → A3 1.0 y" in alone[0], "a missing A2 prints as —, never invented"


def test_a3_markdown_carries_no_path_digest_model_text_or_proper_noun(tmp_path):
    out, manifest = handmade_run(tmp_path, "a3-py", bench.A3_MODEL_ID)
    md = bench.format_a3_markdown(bench.summarize_a1_run(out, manifest), None)
    assert md.startswith("## Approach `a3-py` — Qwen3-VL-32B")
    assert "A3 vs A2" in md and "Rick-dated stratum only" in md
    assert "/Volumes" not in md and "/Users" not in md and "secret" not in md
    assert not re.search(r"[0-9a-f]{40,}", md)
    for clip in manifest["clips"]:
        assert clip["digest"][:12] not in md
    for text in ("JUN 21 1991", "Charlotte", "camcorder OSD", "boxy sedan", "family at") + PROPER_NOUNS:
        assert text not in md and text.lower() not in md.lower()
    assert "catalog.sqlite" not in md


def test_summarize_command_puts_a3_last(tmp_path):
    a3_dir, manifest = handmade_run(tmp_path, "a3-py", bench.A3_MODEL_ID)
    a2_dir, _ = handmade_run(tmp_path, "a2-py", bench.A2_MODEL_ID)
    mpath = tmp_path / "manifest.json"
    mpath.write_text(json.dumps(manifest))
    md_path, json_path = tmp_path / "bench.md", tmp_path / "bench.json"
    args = argparse.Namespace(manifest=str(mpath), run=[str(a3_dir), str(a2_dir)], out=str(md_path), json_out=str(json_path))
    assert bench.summarize_command(args) == 0
    md = md_path.read_text()
    assert md.index("## Approach `a2-py`") < md.index("## Approach `a3-py`")
    assert md.count("**A3 vs A2**") == 1
    assert set(json.loads(json_path.read_text())) == {"a0", "a1", "a2", "a3"}


# ---------------------------------------------------------------------------
# GH #410 item 3 (Codex docs review F19): a finished run with a selection is a
# deliberate subset, not a "Partial run"; a family the run never asked about
# prints "not measured", never 0 %.
# ---------------------------------------------------------------------------
def selected_a3_run(tmp_path, state="finished", selection="stratum-rick-dated"):
    """A3 as it really ran: the Rick-dated stratum only.  The camera clip and the OCR clip were
    never sent to the model; the Rick-dated clip ALSO sits in the OCR corpus (one digest, two
    manifest entries), which is how six unasked OCR rows reached the 10/31 report as 0 %."""
    out, manifest = handmade_run(tmp_path, "a3-py", bench.A3_MODEL_ID)
    for n in (12, 13):
        bench.clip_file(out, digest_for(n)).unlink()
    manifest["clips"].append({**manifest["clips"][0], "corpus": "ocr", "stratum": "ocr/dvvideo",
                              "truth": {"date": "1991-06-21"}})
    manifest["counts"]["ocr"] = 2
    record = json.loads((out / "run.json").read_text())
    record["selection"] = selection
    (out / "run.json").write_text(json.dumps(record))
    (out / "progress.json").write_text(json.dumps({"state": state}))
    return out, manifest


def test_a_finished_selected_run_is_a_deliberate_subset_not_a_partial_run(tmp_path):
    out, manifest = selected_a3_run(tmp_path)
    summary = bench.summarize_a1_run(out, manifest)
    assert summary["clips"]["era_scored"] == 1 and summary["clips"]["era_in_manifest"] == 2
    md = bench.format_a3_markdown(summary, None)
    assert "Partial run" not in md
    assert "**Deliberate subset:**" in md and "`stratum-rick-dated`" in md
    assert "rerun" not in md.lower(), "nothing is waiting to resume"


@pytest.mark.parametrize("state", ["running", "deadline", "unknown"])
def test_a_selected_run_that_did_not_finish_is_still_partial(tmp_path, state):
    out, manifest = selected_a3_run(tmp_path, state=state)
    md = bench.format_a3_markdown(bench.summarize_a1_run(out, manifest), None)
    assert "**Partial run:**" in md and "Deliberate subset" not in md


def test_a_finished_run_with_no_selection_that_is_short_is_still_partial(tmp_path):
    out, manifest = selected_a3_run(tmp_path, selection=None)
    md = bench.format_a3_markdown(bench.summarize_a1_run(out, manifest), None)
    assert "**Partial run:**" in md and "Deliberate subset" not in md


def test_limit_zero_is_not_a_deliberate_subset(tmp_path):
    """Review 2026-12-04: `--limit 0` chose nothing; "narrowed on purpose (limit 0) and finished"
    is not a subset anyone picked.  A real limit still is one."""
    assert bench.run_scope_words({"limit": 0}) == ""
    assert bench.run_scope_words({"limit": 5}) == "limit 5"
    out, manifest = selected_a3_run(tmp_path, selection=None)
    record = json.loads((out / "run.json").read_text())
    record["limit"] = 0
    (out / "run.json").write_text(json.dumps(record))
    md = bench.format_a3_markdown(bench.summarize_a1_run(out, manifest), None)
    assert "**Partial run:**" in md and "Deliberate subset" not in md


def test_a_whole_corpus_run_carries_neither_label(tmp_path):
    out, manifest = handmade_run(tmp_path, "a3-py", bench.A3_MODEL_ID)
    md = bench.format_a3_markdown(bench.summarize_a1_run(out, manifest), None)
    assert "Partial run" not in md and "Deliberate subset" not in md


def test_an_unasked_ocr_family_prints_not_measured_never_zero_percent(tmp_path):
    out, manifest = selected_a3_run(tmp_path)
    summary = bench.summarize_a1_run(out, manifest)
    assert summary["ocr"]["all"]["n"] == 1 and summary["ocr"]["all"]["date_frames"] == 0
    md = bench.format_a3_markdown(summary, None)
    ocr_table = md.split("### OCR", 1)[1].split("###", 1)[0]
    rows = [line for line in ocr_table.splitlines() if line.startswith("| **all**") or line.startswith("| stratum:")]
    assert len(rows) == 2
    for row in rows:
        assert "0%" not in row, row
        assert row.count("not measured") == 6, row          # the four per-clip rates and the two per-frame rates
        assert "| 1 |" in row and "| 0 |" in row, "n and the date-frame count are still numbers"


def test_an_ocr_family_that_was_asked_and_read_nothing_still_prints_zero_percent(tmp_path):
    out, manifest = handmade_run(tmp_path, "a3-py", bench.A3_MODEL_ID)
    path = bench.clip_file(out, digest_for(13))
    path.write_text(path.read_text().replace("JUN 21 1991", "NONE"))
    summary = bench.summarize_a1_run(out, manifest)
    assert summary["ocr"]["all"]["date_frames"] == 5
    ocr_table = bench.format_a3_markdown(summary, None).split("### OCR", 1)[1].split("###", 1)[0]
    assert "| **all** | 1 | 0% | 0% | 0% | 0% | 5 | 0% | 0% |" in ocr_table
    assert "not measured" not in ocr_table


def test_the_published_report_calls_a3_a_deliberate_subset_and_its_ocr_not_measured():
    report = (bench.Path(bench.__file__).resolve().parents[2] / "docs" / "reviews" / "video_llm_benchmarks.md").read_text(
        encoding="utf-8")
    a3 = report.split("## Approach `a3-py`", 1)[1]
    assert "| run state | finished · selection stratum-rick-dated |" in a3
    assert "Partial run" not in a3 and "**Deliberate subset:**" in a3
    ocr_table = a3.split("### OCR", 1)[1].split("###", 1)[0]
    assert "0%" not in ocr_table and "not measured" in ocr_table
