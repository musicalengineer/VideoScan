#!/usr/bin/env python3
"""Read docs/practices/invariants.md (2026-10-01; one file since 2026-11-01).

Shared by tools/adversarial_nightly.py (scope + brief) and the pytest sensor
tests/test_invariants_coverage.py, so "which invariants file covers this
path" has exactly one answer.

Stdlib only. The front matter is a deliberately tiny YAML subset:

    ---
    tier: data-risk
    paths:
      - VideoScan/VideoScan/Archive/**
      - VideoScan/VideoScanCore/Sources/VideoScanCore/ArchiveFixity.swift
    ---

Since the docs consolidation (2026-11-01) every area lives in ONE file,
`docs/practices/invariants.md`: each area starts with a marker line
`<!-- area: Archive -->` followed by exactly the front matter and body a
per-area file used to hold, so an area parses the same either way. A folder
of per-area `*.md` files (the layout before 2026-11-01) is still
read when a folder is passed — the adversarial-nightly tests build one.

Globs are repo-relative: `*` and `?` stay inside one path component, `**`
crosses components (`a/**` matches everything under a/, `a/**/b.swift` matches
a/b.swift and a/x/y/b.swift).

An invariant is its numbered line PLUS the block indented under it (GH #410):
a rule followed by a decision table or an ordered sequence, as MOPS-14 and
MOPS-16 are written since 2026-11-01. The numbered line stays in
`invariants`; the block, dedented and bounded by MAX_DETAIL_CHARS, is in
`details[ID]`, and the nightly brief prints it under the rule.
"""

from __future__ import annotations

import re
from dataclasses import dataclass, field
from functools import lru_cache
from pathlib import Path

REPO = Path(__file__).resolve().parents[1]
INVARIANTS_FILE = REPO / "docs" / "practices" / "invariants.md"
INVARIANTS_DIR = REPO / "docs" / "practices" / "invariants"   # the pre-2026-11-01 layout
AREA_RE = re.compile(r"^<!--\s*area:\s*(?P<name>[A-Za-z][\w-]*)\s*-->\s*$", re.MULTILINE)
TIERS = ("data-risk", "truth")
INVARIANT_RE = re.compile(r"^\s*\d+\.\s+\*\*(?P<id>[A-Z]+-\d+)\*\*\s*(?P<text>.+)$")
BLOCK_INDENT = 4            # Markdown's list-continuation indent: what keeps a table inside item 14
# The bound on one invariant's block in a brief. The largest today is MOPS-16's ≈ 10,200
# characters (MOPS-14: ≈ 8,300); a block past the bound is cut at a line and says how much was
# dropped, and tests/test_invariants_coverage.py fails so the cut is a decision, not an accident.
# Worst case added to one brief: (blocks in the areas in scope) × 16,000 characters ≈ 4,000 tokens each.
MAX_DETAIL_CHARS = 16_000


@dataclass
class InvariantsFile:
    name: str                 # "Archive" (file stem)
    path: Path
    tier: str
    paths: list[str]
    invariants: list[tuple[str, str]] = field(default_factory=list)   # (ID, text of the numbered line)
    details: dict[str, str] = field(default_factory=dict)             # ID → its indented block (only when it has one)
    known_accepted: list[str] = field(default_factory=list)

    def covers(self, rel_path: str) -> bool:
        return any(glob_match(pattern, rel_path) for pattern in self.paths)


@lru_cache(maxsize=512)
def _glob_regex(pattern: str) -> re.Pattern:
    out, i = [], 0
    while i < len(pattern):
        if pattern.startswith("**/", i):
            out.append("(?:.*/)?")
            i += 3
        elif pattern.startswith("**", i):
            out.append(".*")
            i += 2
        elif pattern[i] == "*":
            out.append("[^/]*")
            i += 1
        elif pattern[i] == "?":
            out.append("[^/]")
            i += 1
        else:
            out.append(re.escape(pattern[i]))
            i += 1
    return re.compile("^" + "".join(out) + "$")


def glob_match(pattern: str, rel_path: str) -> bool:
    return bool(_glob_regex(pattern.strip()).match(rel_path))


def parse_front_matter(text: str) -> tuple[dict, str]:
    """Return ({'tier': str, 'paths': [..]}, body). Raises ValueError on a
    malformed header — a typo must fail loudly, not silently cover nothing."""
    lines = text.splitlines()
    if not lines or lines[0].strip() != "---":
        raise ValueError("missing front matter (first line must be ---)")
    meta: dict = {}
    key = None
    for index in range(1, len(lines)):
        line = lines[index]
        if line.strip() == "---":
            return meta, "\n".join(lines[index + 1:])
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        item = re.match(r"^\s+-\s+(.+?)\s*$", line)
        if item:
            if key is None or not isinstance(meta.get(key), list):
                raise ValueError(f"list item outside a list key: {line!r}")
            meta[key].append(item.group(1).strip("'\""))
            continue
        pair = re.match(r"^([A-Za-z_][\w-]*):\s*(.*?)\s*$", line)
        if not pair:
            raise ValueError(f"unreadable front matter line: {line!r}")
        key, value = pair.group(1), pair.group(2)
        if value.startswith("[") and value.endswith("]"):
            meta[key] = [v.strip().strip("'\"") for v in value[1:-1].split(",") if v.strip()]
        elif value == "":
            meta[key] = []
        else:
            meta[key] = value.strip("'\"")
    raise ValueError("front matter is not closed with ---")


def parse_file(path: Path) -> InvariantsFile:
    return parse_area(path.stem, path, path.read_text(encoding="utf-8"))


def parse_area(name: str, path: Path, text: str) -> InvariantsFile:
    try:
        meta, body = parse_front_matter(text.lstrip("\n"))
    except ValueError as error:
        raise ValueError(f"{name}: {error}") from None
    tier = meta.get("tier")
    if tier not in TIERS:
        raise ValueError(f"{name}: tier must be one of {TIERS}, got {tier!r}")
    paths = meta.get("paths")
    if not isinstance(paths, list) or not paths:
        raise ValueError(f"{name}: paths must be a non-empty list")
    result = InvariantsFile(name=name, path=path, tier=tier, paths=paths)
    section = None
    open_id = None                       # the invariant whose indented block is being read
    blocks: dict[str, list[str]] = {}
    for line in body.splitlines():
        heading = re.match(r"^##\s+(.*)$", line)
        if heading:
            title = heading.group(1).lower()
            section = "known" if title.startswith("known and accepted") else (
                "inv" if title.startswith("invariants") else None)
            open_id = None
            continue
        if section == "inv":
            # A blank or indented line under an invariant continues it — checked BEFORE the
            # invariant pattern, so a numbered step inside a block is never taken for a rule.
            if open_id is not None and (not line.strip() or _indent(line) >= BLOCK_INDENT):
                blocks[open_id].append(line)
                continue
            match = INVARIANT_RE.match(line)
            if match:
                open_id = match.group("id")
                blocks.setdefault(open_id, [])
                result.invariants.append((open_id, match.group("text").strip()))
            else:
                open_id = None
        elif section == "known" and line.lstrip().startswith("- "):
            result.known_accepted.append(line.lstrip()[2:].strip())
    for invariant_id, lines in blocks.items():
        detail = _bounded("\n".join(l[BLOCK_INDENT:] if l.strip() else "" for l in lines).strip("\n"))
        if detail:
            result.details[invariant_id] = detail
    return result


def _indent(line: str) -> int:
    expanded = line.expandtabs(BLOCK_INDENT)
    return len(expanded) - len(expanded.lstrip(" "))


def _bounded(detail: str, limit: int | None = None) -> str:
    """The block, whole when it fits; else whole lines up to the bound plus one line saying
    how many characters stayed behind (never a silent cut, never a cut inside a line)."""
    limit = MAX_DETAIL_CHARS if limit is None else limit
    if len(detail) <= limit:
        return detail
    kept = detail[:limit + 1].rsplit("\n", 1)[0] if "\n" in detail[:limit + 1] else ""
    return "{}\n[… {} more characters in the invariants file]".format(kept, len(detail) - len(kept))


def parse_areas(path: Path) -> list[InvariantsFile]:
    """One file, many areas: each `<!-- area: Name -->` marker opens an area that
    runs to the next marker. Text before the first marker is the preamble."""
    text = path.read_text(encoding="utf-8")
    markers = list(AREA_RE.finditer(text))
    if not markers:
        raise ValueError(f"{path.name}: no `<!-- area: Name -->` markers")
    ends = [m.start() for m in markers[1:]] + [len(text)]
    return [parse_area(m.group("name"), path, text[m.end():end]) for m, end in zip(markers, ends)]


def load_all(source: Path | None = None) -> list[InvariantsFile]:
    """The areas from one invariants file (default) or from a folder of per-area files."""
    source = source or INVARIANTS_FILE
    if source.is_file():
        return parse_areas(source)
    files = []
    for path in sorted(source.glob("*.md")):
        if path.name.lower() == "readme.md":
            continue
        files.append(parse_file(path))
    return files


def covering(rel_path: str, files: list[InvariantsFile]) -> list[InvariantsFile]:
    return [f for f in files if f.covers(rel_path)]


def bucket_for(rel_path: str, files: list[InvariantsFile]) -> str | None:
    """'data-risk' beats 'truth'; None = out of scope."""
    tiers = {f.tier for f in covering(rel_path, files)}
    if "data-risk" in tiers:
        return "data-risk"
    if "truth" in tiers:
        return "truth"
    return None
