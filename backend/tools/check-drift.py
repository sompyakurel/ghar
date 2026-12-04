#!/usr/bin/env python3
"""Content drift check: Ghar backend vs ghar-web (2026-12-04).

The app and the website share content (audio clips, images, data) but live
in two repos, and the copies are hand-synced. That is how 9 myghar clips
ended up on the website but missing from the backend, and how the
kammar/poitala trace data looked missing when it wasn't. This script
compares the mirrored directories by file name and fails loudly when
either side has a file the other lacks.

Run from the Ghar repo root (or anywhere with --ghar/--web):
    python3 backend/tools/check-drift.py
    python3 backend/tools/check-drift.py --ghar ~/Desktop/Ghar --web ~/Desktop/ghar-web

Exit 0 = in sync. Exit 1 = drift found (lists the files). Exit 2 = a
mirrored directory is missing entirely (configuration problem, not drift).

v1 scope: audio-clip inventories only (.m4a names, not contents). The
base64 (images_b64/) copies are backend-only by design and are excluded,
as are web-only audio dirs (bhunte, songs, tour) that the backend never
serves, and the images dirs (not mirrors — the backend holds a small
subset for the app while the web's 500+ images live on S3).
Data-key comparison (word IDs in nepal-v1.json vs the web's data files)
is a v2 — the key sets are not 1:1 today and would false-positive.
"""

import argparse
import os
import sys

# (backend-relative dir, web-relative dir) pairs that must mirror each other.
# rhymes is rhymes-v1 on the backend but plain rhymes on the web.
# Audio only: the backend serves the site's audio, so these must match.
# Images are NOT mirrored (the backend holds a small subset for the app
# while the web's 500+ images live on S3) — do not add an images pair.
PAIRS = [
    ("app/static/audio/nepal-v1", "assets/audio/nepal-v1"),
    ("app/static/audio/map", "assets/audio/map"),
    ("app/static/audio/rhymes-v1", "assets/audio/rhymes"),
]

# Only real audio clips count: excludes MANIFEST.tsv, .DS_Store, and any
# other non-clip file that happens to sit in an audio dir.
AUDIO_EXTS = {".m4a"}
JUNK_NAMES = {".DS_Store", "Thumbs.db"}


def file_set(root):
    """Relative audio-clip paths under root (files only, sorted)."""
    out = set()
    for dirpath, _dirnames, filenames in os.walk(root):
        for name in filenames:
            if name in JUNK_NAMES:
                continue
            if os.path.splitext(name)[1].lower() not in AUDIO_EXTS:
                continue
            full = os.path.join(dirpath, name)
            out.add(os.path.relpath(full, root))
    return out


def check_pair(ghar_root, web_root, backend_rel, web_rel):
    """Compare one mirrored pair. Returns (drift_lines, missing_dir)."""
    backend_dir = os.path.join(ghar_root, "backend", backend_rel)
    web_dir = os.path.join(web_root, web_rel)
    lines = []
    missing = []
    if not os.path.isdir(backend_dir):
        missing.append(f"backend dir missing: {backend_dir}")
    if not os.path.isdir(web_dir):
        missing.append(f"web dir missing: {web_dir}")
    if missing:
        return lines, missing
    backend_files = file_set(backend_dir)
    web_files = file_set(web_dir)
    only_backend = sorted(backend_files - web_files)
    only_web = sorted(web_files - backend_files)
    if only_backend:
        lines.append(f"  only in backend {backend_rel} ({len(only_backend)}):")
        lines.extend(f"    {f}" for f in only_backend)
    if only_web:
        lines.append(f"  only in web {web_rel} ({len(only_web)}):")
        lines.extend(f"    {f}" for f in only_web)
    return lines, missing


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--ghar", default=None,
                    help="Ghar repo root (default: derived from this script)")
    ap.add_argument("--web", default=os.path.expanduser("~/Desktop/ghar-web"),
                    help="ghar-web repo root (default: ~/Desktop/ghar-web)")
    args = ap.parse_args()

    if args.ghar:
        ghar_root = args.ghar
    else:
        # backend/tools/check-drift.py -> repo root is two levels up.
        ghar_root = os.path.dirname(os.path.dirname(
            os.path.dirname(os.path.abspath(__file__))))
    web_root = args.web

    drift = []
    missing_dirs = []
    for backend_rel, web_rel in PAIRS:
        lines, missing = check_pair(ghar_root, web_root, backend_rel, web_rel)
        if missing:
            missing_dirs.extend(missing)
        if lines:
            drift.append(f"{backend_rel} <-> {web_rel}:")
            drift.extend(lines)

    if missing_dirs:
        print("MISSING DIRECTORIES (check the paths):")
        for m in missing_dirs:
            print(f"  {m}")
        return 2
    if drift:
        print("DRIFT FOUND — these files are on one side only:")
        print("\n".join(drift))
        return 1
    print(f"OK — all {len(PAIRS)} mirrored dirs in sync "
          f"({ghar_root} vs {web_root}).")
    return 0


if __name__ == "__main__":
    sys.exit(main())
