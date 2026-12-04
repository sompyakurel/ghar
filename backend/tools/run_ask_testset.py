"""
Ask Bhunte — live quality gate (Phase 1).

Runs the 30-question Nepali test set through the REAL production code
path (app.ask: same system prompt, same grounding, same model call)
and writes every raw answer to ask-testset-results.md for review.
Nothing here talks to the deployed server; it calls Anthropic directly
with your key, so it can run before or after `fly deploy`.

Run from the backend folder:
    ANTHROPIC_API_KEY=sk-ant-... python3 tools/run_ask_testset.py

Cost: ~30 short calls at Haiku prices — about one cent.
"""
import json
import os
import sys
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent
sys.path.insert(0, str(ROOT))

if not os.environ.get("ANTHROPIC_API_KEY"):
    sys.exit("Set ANTHROPIC_API_KEY first (your Anthropic console key).")

from app import ask  # noqa: E402  (import after env check + sys.path)

QUESTIONS = json.loads((HERE / "ask-testset.json").read_text(encoding="utf-8"))

out = [
    "# Ask Bhunte — live test-set results",
    "",
    f"Model: {ask.ANTHROPIC_MODEL} · {len(QUESTIONS)} questions · "
    "production system prompt + grounding, exactly as the endpoint runs.",
    "",
]
print(f"Running {len(QUESTIONS)} questions against {ask.ANTHROPIC_MODEL}...")
for item in QUESTIONS:
    q = item["q"]
    matches = ask._grounding(q)
    prompt = ask._build_user_prompt(q, matches)
    try:
        answer = ask._call_model(ask.SYSTEM_PROMPT, prompt)
    except Exception as e:  # noqa: BLE001 — report and continue the set
        answer = f"[CALL FAILED: {type(e).__name__}]"
    grounded = ", ".join(w["romanized"] or w["devanagari"] for w in matches) or "—"
    out += [f"## {item['n']}. {q}", "", f"**Bhunte:** {answer}", "", f"_Grounded on: {grounded}_", ""]
    print(f"  {item['n']:>2}. done")
    time.sleep(0.2)

dest = HERE / "ask-testset-results.md"
dest.write_text("\n".join(out), encoding="utf-8")
print(f"\nWrote {dest}")
print("Read every answer before this feature goes near a family.")
