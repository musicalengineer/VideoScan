#!/usr/bin/env python3
"""sound_survey_list.py — the file list for the overnight Sound Grade survey (Rick 2026-11-29).

    sound_survey_list.py [--catalog <catalog database>] --out <list file>

Reads the catalog READ-ONLY (immutable open; nothing is written beside it) and writes one line per
distinct content that has a sound stream and a copy on a connected drive:
    <volume>\t<whole-file sha256>\t<path>
One copy per content (identity is the hash): the first existing path, never one on the Master
Archive volume (/Volumes/FamilyArchive — the survey reads working copies, not the archive).
Smallest files first within each volume, so a deadline cuts the big files, not the many.
The driver is VideoScan/VideoScanTests/SoundGradeSurveyDriver.swift.
"""
import argparse, os, sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import catalog_db  # noqa: E402  (the one read-only door to the catalog)


def volume_of(path: str) -> str:
    parts = path.split("/")
    return "/".join(parts[:3]) if path.startswith("/Volumes/") and len(parts) > 2 else "/"


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--catalog", default=None, help="default: the app's catalog (catalog_db.DEFAULT_DATABASE)")
    ap.add_argument("--out", required=True)
    args = ap.parse_args()
    con = catalog_db.connect(args.catalog)
    rows = con.execute(
        "SELECT content_digest, full_path, size_bytes FROM files "
        "WHERE removal_state IS NULL AND content_digest IS NOT NULL "
        "AND audio_codec IS NOT NULL AND audio_codec <> '' ORDER BY content_digest, full_path").fetchall()
    chosen, unreachable = {}, set()
    for digest, path, size in rows:
        if digest in chosen:
            continue
        if path.startswith("/Volumes/FamilyArchive/") or not os.path.exists(path):
            unreachable.add(digest)
            continue
        chosen[digest] = (volume_of(path), size or 0, path)
    unreachable -= set(chosen)
    lines = sorted(((v, s, d, p) for d, (v, s, p) in chosen.items()), key=lambda r: (r[0], r[1], r[2]))
    with open(args.out, "w", encoding="utf-8") as f:
        for volume, _size, digest, path in lines:
            if "\t" in path or "\n" in path:
                continue
            f.write(f"{volume}\t{digest}\t{path}\n")
    by_volume = {}
    for volume, size, _d, _p in lines:
        n, total = by_volume.get(volume, (0, 0))
        by_volume[volume] = (n + 1, total + size)
    print(f"{len(lines)} contents with sound on a connected drive; {len(unreachable)} with no reachable copy")
    for volume, (n, total) in sorted(by_volume.items()):
        print(f"  {volume}: {n} files, {total / 1e9:.0f} GB")
    return 0


if __name__ == "__main__":
    sys.exit(main())
