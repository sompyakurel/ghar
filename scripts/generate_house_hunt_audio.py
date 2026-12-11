#!/usr/bin/env python3
"""
Batch-generate missing House Hunt Nepali audio clips via Azure AI Speech
(`ne-NP-SagarNeural`) and convert them to Ghar's standard mono AAC `.m4a` format.

Usage:
    AZURE_SPEECH_KEY="your-key" AZURE_SPEECH_REGION="eastus" \
        python3 scripts/generate_house_hunt_audio.py

Options:
    --dry-run   Show which clips would be generated without calling Azure.
    --force     Regenerate even if the `.m4a` file already exists.
    --voice     Override Azure voice name (default: ne-NP-SagarNeural).
"""

import argparse
import os
import re
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request
from pathlib import Path
from xml.sax.saxutils import escape

ROOT = Path(__file__).resolve().parent.parent
SWIFT_PATH = ROOT / "ios" / "HouseHuntView.swift"
AUDIO_DIR = ROOT / "backend" / "app" / "static" / "audio" / "nepal-v1"

WORD_RE = re.compile(
    r'HouseHuntWord\(id:\s*"([^"]+)",\s*emoji:\s*"([^"]+)",\s*'
    r'english:\s*"([^"]+)",\s*devanagari:\s*"([^"]+)",\s*'
    r'romanized:\s*"([^"]+)",\s*audioPath:\s*"/audio/nepal-v1/([^"]+)"'
)


def load_missing_clips(force: bool) -> list[tuple[str, str, str]]:
    swift = SWIFT_PATH.read_text(encoding="utf-8")
    existing = set(os.listdir(AUDIO_DIR)) if AUDIO_DIR.is_dir() else set()
    clips: list[tuple[str, str, str]] = []
    for m in WORD_RE.finditer(swift):
        _wid, _emoji, en, ne, _rom, fname = m.groups()
        if not force and fname in existing:
            continue
        # Only ever touch new `hh_*` files unless `--force` is passed.
        if not force and not fname.startswith("hh_"):
            continue
        clips.append((fname, en, ne))
    return clips


def synthesize_mp3(text: str, voice: str, key: str, region: str) -> bytes:
    url = f"https://{region}.tts.speech.microsoft.com/cognitiveservices/v1"
    ssml = (
        "<speak version='1.0' xml:lang='ne-NP'>"
        f"<voice xml:lang='ne-NP' name='{escape(voice)}'>{escape(text)}</voice>"
        "</speak>"
    ).encode("utf-8")
    headers = {
        "Ocp-Apim-Subscription-Key": key,
        "Content-Type": "application/ssml+xml",
        "X-Microsoft-OutputFormat": "audio-48khz-192kbitrate-mono-mp3",
        "User-Agent": "GharHouseHuntAudioGen/1.0",
    }

    for attempt in range(1, 7):
        req = urllib.request.Request(url, data=ssml, headers=headers, method="POST")
        try:
            with urllib.request.urlopen(req, timeout=20) as resp:
                return resp.read()
        except urllib.error.HTTPError as e:
            if e.code == 429:
                retry_after = float(e.headers.get("Retry-After", str(3 * attempt)))
                wait = max(retry_after, 3.0)
                print(f"    rate-limited (429), waiting {wait:.0f}s (attempt {attempt}/6)...", flush=True)
                time.sleep(wait)
                continue
            body = e.read().decode("utf-8", errors="replace")
            raise RuntimeError(f"Azure HTTP {e.code}: {body[:200]}") from e
    raise RuntimeError("Exceeded retry limit after HTTP 429 rate limits")


def mp3_to_m4a(mp3_bytes: bytes, out_path: Path) -> None:
    with tempfile.NamedTemporaryFile(suffix=".mp3", delete=False) as tmp:
        tmp.write(mp3_bytes)
        tmp_path = tmp.name
    try:
        subprocess.run(
            [
                "afconvert",
                "-f", "m4af",
                "-d", "aac",
                "-c", "1",
                "-b", "128000",
                tmp_path,
                str(out_path),
            ],
            check=True,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.PIPE,
        )
    finally:
        if os.path.exists(tmp_path):
            os.remove(tmp_path)


def main() -> int:
    parser = argparse.ArgumentParser(description="Generate House Hunt Nepali .m4a clips via Azure Speech.")
    parser.add_argument("--dry-run", action="store_true", help="Print clips to generate and exit.")
    parser.add_argument("--force", action="store_true", help="Overwrite existing hh_* clips.")
    parser.add_argument("--voice", default="ne-NP-SagarNeural", help="Azure voice name.")
    args = parser.parse_args()

    AUDIO_DIR.mkdir(parents=True, exist_ok=True)
    clips = load_missing_clips(force=args.force)
    print(f"Found {len(clips)} clip(s) to generate with {args.voice} -> {AUDIO_DIR}")

    if args.dry_run:
        for i, (fname, en, ne) in enumerate(clips, 1):
            print(f"  [{i:2d}/{len(clips)}] {fname:30s} {en:18s} {ne}")
        return 0

    if not clips:
        print("All clips are already present! Nothing to do.")
        return 0

    key = os.environ.get("AZURE_SPEECH_KEY", "").strip()
    region = os.environ.get("AZURE_SPEECH_REGION", "eastus").strip()
    if not key:
        print("ERROR: Set AZURE_SPEECH_KEY in your environment first.", file=sys.stderr)
        print('Example: AZURE_SPEECH_KEY="your-key" AZURE_SPEECH_REGION="eastus" python3 scripts/generate_house_hunt_audio.py', file=sys.stderr)
        return 1

    ok = 0
    for i, (fname, en, ne) in enumerate(clips, 1):
        out_path = AUDIO_DIR / fname
        try:
            mp3 = synthesize_mp3(ne, args.voice, key, region)
            mp3_to_m4a(mp3, out_path)
            size_kb = out_path.stat().st_size / 1024.0
            print(f"[{i:2d}/{len(clips)}] ✅ {fname:28s} ({en} · {ne}) [{size_kb:.1f} KB]", flush=True)
            ok += 1
        except Exception as e:
            print(f"[{i:2d}/{len(clips)}] ❌ {fname} ({en}): {e}", file=sys.stderr, flush=True)
        # Polite pacing for Free F0 tier (~18-20 req/min burst safe, retries on 429 automatically)
        if i < len(clips):
            time.sleep(0.35)

    print(f"\nDone! Generated {ok}/{len(clips)} clips into {AUDIO_DIR}")
    if ok < len(clips):
        print("Re-run the same command to fill any failed clips (already-created files are skipped).")
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
