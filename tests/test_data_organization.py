"""tools/data_organization.py — the text the generator writes (GH #410, items 1 and 2).

No catalog is opened: `render_markdown` is pure, fed a two-table schema.
venv/bin/python3 -m pytest tests/test_data_organization.py
"""
from __future__ import annotations

import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tools"))

import data_organization as org  # noqa: E402

DOC = ROOT / "docs" / "design" / "data_organization_2026_10_31.md"


def rendered() -> str:
    return org.render_markdown(14, {"content": ["digest"], "provenance_assertions": ["digest", "field"]},
                               {"content": 3, "provenance_assertions": 2}, "2026-12-04")


def landing(label_part: str) -> tuple[str, str, str]:
    rows = [row for row in org.LANDINGS if label_part in row[0]]
    assert len(rows) == 1, "exactly one §4 row for {!r}, got {}".format(label_part, [r[0] for r in rows])
    return rows[0]


def generated_part_of_the_committed_doc() -> str:
    text = DOC.read_text(encoding="utf-8")
    return text.split(org.GEN_START, 1)[1].split(org.GEN_END, 1)[0]


# ---- item 1 (F03): the machine era never lands in inferred_dates (DECISIONS 2026-11-01)

def test_the_machine_era_lands_in_provenance_assertions_only():
    _, _, lands_in = landing("machine era")
    assert "`provenance_assertions`" in lands_in
    for field in ("era.yearRange", "era.fused", "ocr.date"):
        assert field in lands_in, field
    assert "inferred" in lands_in and "journal" in lands_in
    # `inferred_dates` may be named only to say the era never goes there.
    assert re.search(r"never `inferred_dates`", lands_in), lands_in
    assert "v14 adds provenance assertions" not in rendered()


def test_inferred_dates_keeps_its_own_row_and_it_is_not_the_models():
    label, produced_by, lands_in = landing("inferred date")
    assert "era" not in label.lower()
    assert "`inferred_dates`" in lands_in
    assert "8B" not in produced_by and "era contract" not in produced_by


def test_no_landing_row_sends_a_model_era_to_inferred_dates():
    for label, produced_by, lands_in in org.LANDINGS:
        if "`inferred_dates`" in lands_in and "never `inferred_dates`" not in lands_in:
            assert "8B" not in produced_by and "era" not in label.lower(), (label, produced_by)


# ---- item 2 (F16): the three homes are stated once, in background_service.md §11

def test_the_three_homes_paragraph_is_a_two_line_pointer():
    text = rendered()
    assert "## The three homes, in one paragraph" not in text
    assert "is the truth: every file's identity" not in text, "the paragraph that repeats §11 is gone"
    assert "**Vocabulary.**" not in text, "the vocabulary is §11's too"
    assert org.HOMES_POINTER in text
    assert "`docs/design/background_service.md` §11" in org.HOMES_POINTER
    assert len(org.HOMES_POINTER.strip().splitlines()) == 2
    assert (ROOT / "docs" / "design" / "background_service.md").read_text(encoding="utf-8").count(
        "\n## 11. Where the machine intelligence lives") == 1, "the pointer's target still exists under that number"


def test_the_tables_stay():
    text = rendered()
    for heading in ("## 1. ", "## 2. Sidecar stores", "## 3. The background helper's files",
                    "## 4. Where each kind of machine observation lands", "## 5. Rules that shape the layout"):
        assert heading in text, heading
    assert "| `provenance_assertions` | 2 | digest, field |" in text


# ---- the committed document says what the generator says (it is regenerated only after a migration)

def test_the_committed_document_carries_the_generators_text():
    part = generated_part_of_the_committed_doc()
    for row in org.LANDINGS:
        assert "| " + " | ".join(row) + " |" in part, row[0]
    assert org.HOMES_POINTER in part
    assert "## The three homes, in one paragraph" not in part
    whole = DOC.read_text(encoding="utf-8")
    assert "The generated row still says `inferred_dates`" not in whole, "the stopgap note above the markers is retired"
