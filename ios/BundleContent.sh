#!/bin/bash
# BundleContent.sh — bundles the Ghar content pack into the app at build time.
# Runs as an Xcode build-phase script (see project.pbxproj, "Bundle Content").
#
# Single-process incremental Python bundler: skips files whose destination
# is already up-to-date (mtime >= source mtime and non-empty), cutting
# incremental builds from ~90s down to <1s.
set -euo pipefail

BACKEND="$PROJECT_DIR/../backend"
DST="$TARGET_BUILD_DIR/$UNLOCALIZED_RESOURCES_FOLDER_PATH/Content"

python3 - "$BACKEND" "$DST" <<'PYEOF'
import base64
import glob
import os
import shutil
import sys

backend, dst = sys.argv[1], sys.argv[2]

def is_fresh(src_paths, out_path):
    if not os.path.isfile(out_path) or os.path.getsize(out_path) == 0:
        return False
    out_mtime = os.path.getmtime(out_path)
    return all(os.path.getmtime(p) <= out_mtime for p in src_paths)

def copy_if_needed(src, out):
    os.makedirs(os.path.dirname(out), exist_ok=True)
    if is_fresh([src], out):
        return False
    shutil.copy2(src, out)
    return True

def copy_glob(pattern, out_dir):
    os.makedirs(out_dir, exist_ok=True)
    copied = 0
    for src in glob.glob(pattern):
        if os.path.isfile(src):
            out = os.path.join(out_dir, os.path.basename(src))
            if copy_if_needed(src, out):
                copied += 1
    return copied

def decode_b64_if_needed(src, out):
    os.makedirs(os.path.dirname(out), exist_ok=True)
    if is_fresh([src], out):
        return False
    try:
        with open(src, "rb") as f:
            raw = b"".join(f.read().split())
        data = base64.b64decode(raw)
        with open(out, "wb") as f:
            f.write(data)
        return True
    except Exception as e:
        print(f"WARNING: skipping corrupt file {src}: {e}", file=sys.stderr)
        if os.path.exists(out):
            os.remove(out)
        return False

updated = 0

# 1. JSON content packs (no .json extension, mirroring /packs/<id>).
for pack in ("nepal-v1", "songs-v1", "rhymes-v1"):
    src = os.path.join(backend, "app", "data", f"{pack}.json")
    if os.path.isfile(src):
        updated += int(copy_if_needed(src, os.path.join(dst, "packs", pack)))

# 2. Direct audio copies.
updated += copy_glob(os.path.join(backend, "app", "static", "audio", "songs-v1", "*.m4a"),
                     os.path.join(dst, "audio", "songs-v1"))
updated += copy_glob(os.path.join(backend, "app", "static", "audio", "rhymes-v1", "*.m4a"),
                     os.path.join(dst, "audio", "rhymes-v1"))
updated += copy_glob(os.path.join(backend, "app", "static", "audio", "nepal-v1", "*.m4a"),
                     os.path.join(dst, "audio", "nepal-v1"))
updated += copy_glob(os.path.join(backend, "app", "static", "audio", "map", "*.m4a"),
                     os.path.join(dst, "audio", "map"))
updated += copy_glob(os.path.join(backend, "app", "static", "audio", "games", "*.m4a"),
                     os.path.join(dst, "audio", "games"))
updated += copy_glob(os.path.join(backend, "app", "static", "audio", "games", "*.mp3"),
                     os.path.join(dst, "audio", "games"))
updated += copy_glob(os.path.join(backend, "app", "static", "audio", "bhunte", "*.m4a"),
                     os.path.join(dst, "audio", "bhunte"))

# 3. Split song clips: songs-v1_<name>.m4a.b64.part-* -> audio/songs-v1/<name>.m4a
songs_out = os.path.join(dst, "audio", "songs-v1")
os.makedirs(songs_out, exist_ok=True)
groups = {}
for p in glob.glob(os.path.join(backend, "app", "static", "audio_b64", "songs-v1_*.m4a.b64.part-*")):
    base = os.path.basename(p)
    name = base[len("songs-v1_"):].partition(".m4a.b64.part-")[0]
    groups.setdefault(name, []).append(p)
for name, parts in sorted(groups.items()):
    parts.sort()
    out = os.path.join(songs_out, name + ".m4a")
    if is_fresh(parts, out):
        continue
    try:
        blob = b"".join(b"".join(open(p, "rb").read().split()) for p in parts)
        data = base64.b64decode(blob)
        with open(out, "wb") as f:
            f.write(data)
        updated += 1
        print(f"reassembled song {name}.m4a from {len(parts)} parts")
    except Exception as e:
        print(f"WARNING: skipping corrupt song parts for {name}: {e}", file=sys.stderr)

# 4. Cloned-voice base64 clips (decoded after raw cp so clone wins).
for src in glob.glob(os.path.join(backend, "app", "static", "audio_b64", "*.m4a.b64")):
    stem = os.path.basename(src)[:-len(".m4a.b64")]
    out = os.path.join(dst, "audio", "nepal-v1", stem + ".m4a")
    updated += int(decode_b64_if_needed(src, out))

# 5. Base64 images -> Content/images/nepal-v1/
for src in glob.glob(os.path.join(backend, "app", "static", "images_b64", "*.b64")):
    out_name = os.path.basename(src)[:-len(".b64")]
    out = os.path.join(dst, "images", "nepal-v1", out_name)
    updated += int(decode_b64_if_needed(src, out))

# 6. My Ghar, Danfe, and Chess PNGs.
updated += copy_glob(os.path.join(backend, "app", "static", "images", "myghar", "*.png"),
                     os.path.join(dst, "images", "myghar"))
updated += copy_glob(os.path.join(backend, "app", "static", "images", "danfe", "*.png"),
                     os.path.join(dst, "images", "danfe"))
for chess_set in ("classic", "merida", "alpha", "pirouetti"):
    updated += copy_glob(os.path.join(backend, "app", "static", "images", "chess", chess_set, "*.png"),
                         os.path.join(dst, "images", "chess", chess_set))

clips = len(os.listdir(os.path.join(dst, "audio", "nepal-v1")))
imgs = len(os.listdir(os.path.join(dst, "images", "nepal-v1")))
print(f"Ghar content bundled: {clips} clips, {imgs} images ({updated} updated).")
PYEOF
