"""Sensor: every file-writing Swift file in a data-risk folder is covered by
an invariants file (2026-10-01, nightly adversarial review design §1).

Why: codex found the #230 P1s in RecordFinderFiling.swift / ResearchStore.swift,
which the source layout guide's data-risk list did not name. The nightly review
only reads files whose path matches a glob in docs/practices/invariants.md,
so an uncovered writer is a writer nobody attacks.

Fix a failure by adding a glob (and an invariant, if the file writes
something new) to the right area of the invariants file. Do not narrow WRITE_RE or
DATA_RISK_FOLDERS to make it pass.
"""

from __future__ import annotations

import re
import sys
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tools"))

import invariants  # noqa: E402

APP = "VideoScan/VideoScan"
CORE = "VideoScan/VideoScanCore/Sources/VideoScanCore"

# docs/guides/developer.md, "Data-risk code", plus the CyberBrain writer.
DATA_RISK_FOLDERS = [
    f"{APP}/Archive",
    f"{APP}/MediaOps",
    f"{APP}/FamilyTree",
    f"{APP}/ArchiveAngel/Promote",
    f"{APP}/Volumes",
]
DATA_RISK_FILES = [f"{CORE}/CyberBrainWriter.swift", f"{CORE}/CyberBrainWriter+RootLock.swift"]

# Anything that changes the filesystem. Broader than the design's
# "FileManager / write(to:) / CyberBrainWriter" on purpose: the Archive writes
# through POSIX renames and AtomicFilePublish, not FileManager.
WRITE_RE = re.compile(
    r"\.(?:createDirectory|createFile|moveItem|copyItem|removeItem|trashItem|"
    r"replaceItemAt|replaceItem|linkItem|setAttributes|createSymbolicLink)\("
    r"|write\(to:"
    r"|\bCyberBrainWriter\b"
    r"|\bAtomicFilePublish\b"
    r"|\bappendDurable\b"
    r"|FileHandle\((?:forWritingTo|forWritingAtPath|forUpdating)"
    r"|(?<![\w.])(?:renameatx_np|renamex_np|renameat|unlinkat|unlink|rmdir|mkdirat|"
    r"ftruncate|fchflags|chflags|lchflags)\("
    r"|\bO_CREAT\b|\bO_WRONLY\b|\bO_RDWR\b"
)
# Must stay covered by name (the files the gap was found in).
MUST_COVER = [f"{APP}/FamilyTree/RecordFinderFiling.swift", f"{APP}/FamilyTree/ResearchStore.swift"]


def strip_comments(text: str) -> str:
    text = re.sub(r"/\*.*?\*/", "", text, flags=re.S)
    return re.sub(r"//[^\n]*", "", text)


def writes(path: Path) -> bool:
    return bool(WRITE_RE.search(strip_comments(path.read_text(encoding="utf-8", errors="replace"))))


def writer_files() -> list[str]:
    found = []
    for folder in DATA_RISK_FOLDERS:
        for path in sorted((ROOT / folder).rglob("*.swift")):
            if writes(path):
                found.append(path.relative_to(ROOT).as_posix())
    for rel in DATA_RISK_FILES:
        if (ROOT / rel).exists():
            found.append(rel)
    return found


@pytest.fixture(scope="module")
def files():
    return invariants.load_all()


def test_every_data_risk_writer_is_covered(files):
    writers = writer_files()
    # A sensor that finds nothing is blind, not green.
    assert len(writers) >= 30, f"only {len(writers)} writers found — has the layout moved?"
    uncovered = [rel for rel in writers if not invariants.covering(rel, files)]
    assert not uncovered, (
        "data-risk files that write but no docs/practices/invariants.md glob covers:\n  "
        + "\n  ".join(uncovered))


def test_data_risk_writers_land_in_the_data_risk_bucket(files):
    """A writer covered only by a `truth` file would be reviewed at the lower effort."""
    wrong = [rel for rel in writer_files() if invariants.bucket_for(rel, files) != "data-risk"]
    assert not wrong, "data-risk writers bucketed as truth:\n  " + "\n  ".join(wrong)


@pytest.mark.parametrize("rel", MUST_COVER)
def test_the_230_gap_files_are_covered(files, rel):
    assert (ROOT / rel).exists(), f"{rel} moved — update MUST_COVER and the glob"
    assert writes(ROOT / rel), f"{rel} no longer looks like a writer — WRITE_RE regressed?"
    assert invariants.bucket_for(rel, files) == "data-risk"


def test_every_glob_matches_something(files):
    """A stale glob (file renamed or moved) silently covers nothing."""
    tracked = [p.relative_to(ROOT).as_posix() for p in (ROOT / "VideoScan").rglob("*.swift")]
    stale = [f"{f.name}: {pattern}" for f in files for pattern in f.paths
             if not any(invariants.glob_match(pattern, rel) for rel in tracked)]
    assert not stale, "globs that match no Swift file:\n  " + "\n  ".join(stale)


def test_files_are_well_formed(files):
    names = {f.name for f in files}
    assert {"Archive", "MediaOps", "FamilyTree", "ArchiveAngelPromote", "Volumes",
            "Hallie", "Dates", "Genealogy"} <= names
    seen = {}
    for f in files:
        assert f.invariants, f"{f.name} has no numbered invariants"
        assert f.known_accepted, f"{f.name} has no 'Known and accepted' items"
        for inv_id, _ in f.invariants:
            assert inv_id not in seen, f"{inv_id} in both {seen.get(inv_id)} and {f.name}"
            seen[inv_id] = f.name


def test_family_tree_carries_the_230_invariants(files):
    ft = next(f for f in files if f.name == "FamilyTree")
    assert [i for i, _ in ft.invariants[:7]] == [f"FT-{n}" for n in range(1, 8)]


# ---- the matcher itself (the sensor is only as good as its globs) ----

@pytest.mark.parametrize("pattern,path,expected", [
    ("a/**", "a/b/c.swift", True),
    ("a/**", "ab/c.swift", False),
    ("a/*.swift", "a/x.swift", True),
    ("a/*.swift", "a/b/x.swift", False),
    ("a/**/x.swift", "a/x.swift", True),
    ("a/**/x.swift", "a/b/c/x.swift", True),
    ("a/VideoScanModel+Relocate*.swift", "a/VideoScanModel+RelocateQueue.swift", True),
    ("a/File.swift", "a/File.swiftX", False),
])
def test_glob_match(pattern, path, expected):
    assert invariants.glob_match(pattern, path) is expected


def test_front_matter_errors_are_loud(tmp_path):
    bad = tmp_path / "Bad.md"
    bad.write_text("---\ntier: maybe\npaths:\n  - a/**\n---\n")
    with pytest.raises(ValueError):
        invariants.parse_file(bad)
    unclosed = tmp_path / "Unclosed.md"
    unclosed.write_text("---\ntier: truth\npaths:\n  - a/**\n")
    with pytest.raises(ValueError):
        invariants.parse_file(unclosed)


# ---- one file, many areas (docs consolidation 2026-11-01) ----

_AREA_A = ("---\ntier: data-risk\npaths:\n  - a/**\n---\n# A\n\n## Invariants\n"
           "1. **A-1** first.\n\n## Known and accepted (do not report)\n- one.\n")
_AREA_B = ("---\ntier: truth\npaths: [b/*.swift]\n---\n# B\n\n## Invariants\n"
           "1. **B-1** second.\n2. **B-2** third.\n\n## Known and accepted\n- two.\n")


def _shape(files):
    return [(f.name, f.tier, f.paths, f.invariants, f.known_accepted) for f in files]


def test_one_file_parses_exactly_like_one_file_per_area(tmp_path):
    folder = tmp_path / "invariants"
    folder.mkdir()
    (folder / "Alpha.md").write_text(_AREA_A)
    (folder / "Beta.md").write_text(_AREA_B)
    (folder / "README.md").write_text("# not an area\n")
    one = tmp_path / "invariants.md"
    one.write_text("# Invariants\n\nPreamble, with a `---` rule below.\n\n---\n\n"
                   "<!-- area: Alpha -->\n" + _AREA_A + "\n<!-- area: Beta -->\n" + _AREA_B)
    assert _shape(invariants.load_all(one)) == _shape(invariants.load_all(folder))
    assert [f.name for f in invariants.load_all(one)] == ["Alpha", "Beta"]


def test_an_area_marker_without_front_matter_is_loud(tmp_path):
    one = tmp_path / "invariants.md"
    one.write_text("<!-- area: Alpha -->\n# A\n\n## Invariants\n1. **A-1** x\n")
    with pytest.raises(ValueError):
        invariants.load_all(one)
    empty = tmp_path / "empty.md"
    empty.write_text("# Invariants\n\nno areas\n")
    with pytest.raises(ValueError):
        invariants.load_all(empty)


def test_the_repo_keeps_its_invariants_in_one_file():
    assert invariants.INVARIANTS_FILE == ROOT / "docs/practices/invariants.md"
    assert invariants.INVARIANTS_FILE.is_file()
    assert not (ROOT / "docs" / "practices" / "invariants").exists()   # the old folder
    assert {f.name for f in invariants.load_all()} == {
        "Archive", "ArchiveAngelPromote", "Dates", "FamilyTree", "Genealogy",
        "Hallie", "MediaOps", "Volumes"}


# ---------------------------------------------------------------------------
# GH #410 item 4 (Codex docs review F18/F23): an invariant's indented continuation
# block (a decision table, an ordered sequence) is part of the invariant.
# ---------------------------------------------------------------------------
BLOCK_AREA = """---
tier: data-risk
paths:
  - a/**
---
# Alpha

    1. **TMPL-1** An indented example in prose is not an invariant.

## Invariants
1. **A-1** One rule; the table follows.

    **Decision table.**

    | Observed | Result |
    |---|---|
    | gone | marked |

    - *Mechanics*: the walk, in order.
        1. **Step one** nested deeper.
2. **A-2** A rule with no block.
3. **A-3** Last rule, with a block that runs to the next heading.

    Only this.

## Known and accepted (do not report)
- per-process lock only.
"""


def test_a_continuation_block_belongs_to_its_invariant(tmp_path):
    path = tmp_path / "Alpha.md"
    path.write_text(BLOCK_AREA)
    area = invariants.parse_file(path)
    assert [i for i, _ in area.invariants] == ["A-1", "A-2", "A-3"], "the numbered lines are unchanged"
    assert area.invariants[0][1] == "One rule; the table follows."
    assert area.details["A-1"] == ("**Decision table.**\n\n| Observed | Result |\n|---|---|\n| gone | marked |\n\n"
                                   "- *Mechanics*: the walk, in order.\n    1. **Step one** nested deeper.")
    assert "A-2" not in area.details
    assert area.details["A-3"] == "Only this."
    assert area.known_accepted == ["per-process lock only."]


def test_a_continuation_block_is_bounded_and_says_what_it_dropped(tmp_path):
    lines = ["    line {:04d} of the mechanics".format(n) for n in range(2000)]
    path = tmp_path / "Alpha.md"
    path.write_text(BLOCK_AREA.replace("    Only this.", "\n".join(lines)))
    detail = invariants.parse_file(path).details["A-3"]
    kept, marker = detail.rsplit("\n", 1)
    assert len(kept) <= invariants.MAX_DETAIL_CHARS
    assert kept.splitlines()[-1].startswith("line ") and kept.splitlines()[-1].endswith("of the mechanics"), "cut at a line"
    full = len("\n".join(line[4:] for line in lines))
    assert marker == "[… {} more characters in the invariants file]".format(full - len(kept))


def test_mops_14_and_16_carry_their_full_mechanics(files):
    media_ops = next(f for f in files if any(i == "MOPS-14" for i, _ in f.invariants))
    table, sequence = media_ops.details["MOPS-14"], media_ops.details["MOPS-16"]
    for needle in ("**Decision table", "neverSeenByAnAudit", "**Mechanics.**", "*Compare-and-set*", "**Pinned by**"):
        assert needle in table, needle
    for needle in ("**The sequence (a run that completes).**", "**Interruption branches.**", "*Quit during a run*",
                   "**What it writes.**", "**Pinned by**"):
        assert needle in sequence, needle
    assert "MOPS-15" not in media_ops.details, "a one-paragraph invariant has no block"


def test_no_block_in_the_repo_is_cut_by_the_bound(files):
    cut = [i for f in files for i, d in f.details.items() if d.rstrip().endswith("more characters in the invariants file]")]
    assert cut == [], "raise invariants.MAX_DETAIL_CHARS or shorten the block: " + ", ".join(cut)
    assert sum(len(d) for f in files for d in f.details.values()) <= 3 * invariants.MAX_DETAIL_CHARS
