"""
Ask Bhunte endpoint tests (Phase 1, 2026-11-12).

Run:  DB_PATH=/tmp/ask-test.db ANTHROPIC_API_KEY=test-key python test_ask.py

The vendor call is replaced with a recording fake — these tests verify
OUR behaviour (auth, ownership, grounding, caps, logging, deletion),
not Anthropic's. The live-model quality gate is tools/run_ask_testset.py.
"""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

# Fresh DB for the run.
_db = os.environ.get("DB_PATH", "")
if _db and os.path.exists(_db):
    os.remove(_db)

from fastapi.testclient import TestClient

from app.main import app
from app import accounts, ask

client = TestClient(app)

# --- Fixture: two parents, one child each, live sessions, built --------
# directly in the DB the way verify-code would leave them.
TOKEN_A, TOKEN_B = "test-session-token-a", "test-session-token-b"
conn = accounts._db()
now = time.time()
for pid, email, token in (
    ("parent-a", "a@example.com", TOKEN_A),
    ("parent-b", "b@example.com", TOKEN_B),
):
    conn.execute(
        "INSERT INTO parents (id, email, created_at) VALUES (?, ?, ?)",
        (pid, email, now),
    )
    conn.execute(
        "INSERT INTO sessions (token, parent_id, expires_at, created_at) VALUES (?, ?, ?, ?)",
        (accounts._hash_token(token), pid, now + 3600, now),
    )
conn.execute(
    "INSERT INTO children (id, parent_id, name, xp, quiz_free_used, created_at) VALUES (?, ?, ?, 0, 0, ?)",
    ("child-a", "parent-a", "Rej", now),
)
conn.execute(
    "INSERT INTO children (id, parent_id, name, xp, quiz_free_used, created_at) VALUES (?, ?, ?, 0, 0, ?)",
    ("child-b", "parent-b", "OtherKid", now),
)
conn.commit()
conn.close()

H_A = {"Authorization": f"Bearer {TOKEN_A}"}
H_B = {"Authorization": f"Bearer {TOKEN_B}"}

# --- Recording fake for the vendor call. --------------------------------
calls = []


def fake_model(system, user):
    calls.append({"system": system, "user": user})
    return "दियो (diyo) — a small oil lamp."


ask._call_model = fake_model

passed = 0


def check(name, cond):
    global passed
    assert cond, f"FAILED: {name}"
    passed += 1
    print(f"  ok {name}")


# 1. Auth + ownership.
r = client.post("/accounts/children/child-a/ask", json={"question": "hi"})
check("no session -> 401", r.status_code == 401)
r = client.post("/accounts/children/child-a/ask", headers=H_B, json={"question": "hi"})
check("other parent's child -> 404", r.status_code == 404)
r = client.post("/accounts/children/nope/ask", headers=H_A, json={"question": "hi"})
check("missing child -> 404", r.status_code == 404)

# 2. Happy path + grounding + no identifiers leave the building.
r = client.post(
    "/accounts/children/child-a/ask",
    headers=H_A,
    json={"question": "My cousin said 'dami chha' — what does that mean?"},
)
check("ask -> 200", r.status_code == 200)
check("answer returned", "दियो" in r.json()["answer"])
check("remaining_today = 4 after first question", r.json()["remaining_today"] == 4)
prompt = calls[-1]["user"]
check("grounding carries the slang entry (दामी)", "दामी" in prompt)
check("grounding carries the pack meaning (great)", "great" in prompt.lower())
check("child name NOT sent to vendor", "Rej" not in prompt and "Rej" not in calls[-1]["system"])
check("parent email NOT sent to vendor", "a@example.com" not in prompt)
check("facts block present (8,848)", "8,848" in prompt)

# 3. Devanagari question grounds on the word itself.
r = client.post(
    "/accounts/children/child-a/ask", headers=H_A, json={"question": "माला भनेको के हो?"}
)
check("devanagari ask -> 200", r.status_code == 200)
check("grounding matched माला entry", "garland" in calls[-1]["user"].lower())

# 4. Daily cap: 3 more succeed (5 total), the 6th is refused.
for i in range(3):
    r = client.post(
        "/accounts/children/child-a/ask", headers=H_A, json={"question": f"question {i}"}
    )
    check(f"ask {i + 3} within cap -> 200", r.status_code == 200)
r = client.post(
    "/accounts/children/child-a/ask", headers=H_A, json={"question": "one too many"}
)
check("6th question -> 429", r.status_code == 429)
check("cap is per-child (child-b unaffected)", client.post(
    "/accounts/children/child-b/ask", headers=H_B, json={"question": "hello"}
).status_code == 200)

# 5. Validation.
r = client.post(
    "/accounts/children/child-b/ask", headers=H_B, json={"question": "x" * 301}
)
check("over-long question -> 422", r.status_code == 422)
r = client.post("/accounts/children/child-b/ask", headers=H_B, json={"question": "   "})
check("blank question -> 422", r.status_code == 422)

# 6. Vendor failure: 502, and the failed question does NOT burn quota.
def boom(system, user):
    raise RuntimeError("vendor down")


ask._call_model = boom
before = len(calls)
r = client.post(
    "/accounts/children/child-b/ask", headers=H_B, json={"question": "will fail"}
)
check("vendor failure -> 502", r.status_code == 502)
conn = accounts._db()
n = conn.execute(
    "SELECT COUNT(*) AS n FROM ask_log WHERE child_id = 'child-b'"
).fetchone()["n"]
conn.close()
check("failed question not logged (quota intact)", n == 1)  # only the earlier success
ask._call_model = fake_model

# 7. Kill switch / missing key fails closed.
saved_key = ask.ANTHROPIC_API_KEY
ask.ANTHROPIC_API_KEY = ""
r = client.post(
    "/accounts/children/child-b/ask", headers=H_B, json={"question": "anyone there?"}
)
check("no API key -> 503", r.status_code == 503)
ask.ANTHROPIC_API_KEY = saved_key

# 8. History: the parent reads their own child's, nobody else's.
r = client.get("/accounts/children/child-a/ask-history", headers=H_A)
check("history -> 200", r.status_code == 200)
hist = r.json()["history"]
check("history has the 5 logged questions", len(hist) == 5)
check("history newest first", hist[0]["question"] == "question 2")
r = client.get("/accounts/children/child-a/ask-history", headers=H_B)
check("other parent history -> 404", r.status_code == 404)

# 9. Deleting the child takes the ask log with it (COPPA cascade).
r = client.delete("/accounts/children/child-a", headers=H_A)
check("delete child -> 200", r.status_code == 200)
conn = accounts._db()
n = conn.execute(
    "SELECT COUNT(*) AS n FROM ask_log WHERE child_id = 'child-a'"
).fetchone()["n"]
conn.close()
check("ask_log rows deleted with the child", n == 0)

# 10. Response parsing: a capped (truncated) reply is a failure, never
# an answer — regression guard for the first live run, where one reply
# came back empty and one was cut off mid-word at the old 500 cap.
check(
    "extract joins text blocks",
    ask._extract_text(
        {"stop_reason": "end_turn", "content": [{"type": "text", "text": "na"}, {"type": "text", "text": "maste"}]}
    )
    == "namaste",
)
try:
    ask._extract_text({"stop_reason": "max_tokens", "content": [{"type": "text", "text": "Woof! I don"}]})
    truncated_raised = False
except RuntimeError:
    truncated_raised = True
check("truncated reply raises instead of answering", truncated_raised)

print(f"\nALL {passed} ASK TESTS PASSED")
