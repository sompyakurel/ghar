"""Duel-game push notification tests (2026-12-04): challenge / your-turn /
result / resign / rematch pushes, opt-in gating, same-parent skip, dead
token cleanup, and push failure never breaking the game action.
Tests against a temp SQLite DB, never the real one.
Run: .venv/bin/python test_game_notify.py
"""
import os
import sys
import tempfile
import time

TMP = tempfile.mktemp(suffix=".db")
os.environ["DB_PATH"] = TMP
os.environ.pop("RESEND_API_KEY", None)
os.environ.pop("APNS_KEY_ID", None)

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from fastapi.testclient import TestClient
from app.main import app
import app.accounts as _accounts
import app.games as _games

client = TestClient(app)
passed, failed = [], []


def check(name, cond, extra=""):
    if cond:
        passed.append(name)
        print(f"  PASS {name}")
    else:
        failed.append(name)
        print(f"  FAIL {name} {extra}")


# --- Mock send_push: record calls, never hit APNs. ---
sent = []
_dead_mode = {"on": False}
_raise_mode = {"on": False}


def fake_send_push(token, sandbox, title, body, data=None):
    if _raise_mode["on"]:
        raise RuntimeError("APNs down")
    sent.append({"token": token, "sandbox": sandbox, "title": title,
                 "body": body, "data": data or {}})
    return {"ok": True, "status": 200, "reason": None,
            "dead": _dead_mode["on"]}


_games.send_push = fake_send_push


def make_parent(email, child_id, child_name, group, nickname):
    conn = _accounts._db()
    pid = "p_" + child_id
    conn.execute("INSERT INTO parents (id, email, created_at) VALUES (?, ?, ?)",
                 (pid, email, time.time()))
    conn.execute("INSERT INTO children (id, parent_id, name, xp, created_at) VALUES (?, ?, ?, 0, ?)",
                 (child_id, pid, child_name, time.time()))
    conn.execute("INSERT INTO leaderboard_identity (child_id, group_code, nickname, group_name, updated_at)"
                 " VALUES (?, ?, ?, 'Tiger Family', ?)",
                 (child_id, group, nickname, time.time()))
    # Premium on both sides so Chess / Bagh-Chal pass the gate.
    conn.execute("UPDATE parents SET unlocked_apple = 1 WHERE id = ?", (pid,))
    sess = _accounts._session_for_parent(conn, pid)
    conn.commit()
    conn.close()
    return "Bearer " + sess["session_token"]


def H(t):
    return {"Authorization": t}


tokA = make_parent("a@example.com", "kidA", "Asha", "TIGER-42", "Alpha")
tokB = make_parent("b@example.com", "kidB", "Biren", "TIGER-42", "Bravo")
FAKE_B = "b" * 64
FAKE_A = "a" * 64

# Both parents register a device token + opt into game notifications.
# Before any choice, GET reports set=False (never set, not explicitly off).
r = client.get("/accounts/game-notifications", headers=H(tokB))
check("GET game-notifications unset before any choice", r.status_code == 200
      and r.json().get("enabled") is False and r.json().get("set") is False, r.text)
r = client.post("/accounts/device-token", json={"token": FAKE_B, "sandbox": False}, headers=H(tokB))
check("B registers token", r.status_code == 200, r.text)
r = client.post("/accounts/device-token", json={"token": FAKE_A, "sandbox": False}, headers=H(tokA))
check("A registers token", r.status_code == 200, r.text)
r = client.post("/accounts/game-notifications", json={"enabled": True}, headers=H(tokB))
check("B opts into game notifications", r.status_code == 200 and r.json().get("enabled") is True, r.text)
r = client.post("/accounts/game-notifications", json={"enabled": True}, headers=H(tokA))
check("A opts into game notifications", r.status_code == 200 and r.json().get("enabled") is True, r.text)
r = client.get("/accounts/game-notifications", headers=H(tokB))
check("GET game-notifications reads True + set", r.status_code == 200
      and r.json().get("enabled") is True and r.json().get("set") is True, r.text)

BASE = "/accounts/children"


def challenge(game, side=None, by=tokA, frm="kidA", to="kidB"):
    body = {"opponent_child_id": to, "game": game}
    if side:
        body["side"] = side
    return client.post(f"{BASE}/{frm}/friend-games", json=body, headers=H(by))


print("== Challenge push ==")
sent.clear()
r = challenge("quiz")
check("create quiz duel 200", r.status_code == 200, r.text)
gid_quiz = r.json()["id"]
check("challenge push sent to B", len(sent) == 1 and sent[0]["token"] == FAKE_B,
      f"sent={sent}")
check("challenge title names challenger", "Alpha" in sent[0]["title"] and "challenged" in sent[0]["title"],
      sent[0]["title"])
check("challenge data carries game_id + kind + child_id", sent[0]["data"].get("game_id") == gid_quiz
      and sent[0]["data"].get("kind") == "challenge"
      and sent[0]["data"].get("child_id") == "kidB", str(sent[0]["data"]))

print("== Turn push (board game) ==")
sent.clear()
r = challenge("chess", side="white")
check("create chess 200", r.status_code == 200, r.text)
gid_chess = r.json()["id"]
check("challenge push for chess", len(sent) == 1, f"sent={sent}")
sent.clear()
# KidA is white and moves first.
r = client.post(f"{BASE}/kidA/friend-games/{gid_chess}/move",
                json={"move": "e2e4"}, headers=H(tokA))
check("chess move e2e4 200", r.status_code == 200, r.text)
check("turn push sent to B", len(sent) == 1 and sent[0]["token"] == FAKE_B, f"sent={sent}")
check("turn title is Your turn", "Your turn" in sent[0]["title"], sent[0]["title"])
check("turn data kind is turn", sent[0]["data"].get("kind") == "turn"
      and sent[0]["data"].get("game_id") == gid_chess, str(sent[0]["data"]))

print("== Duel result pushes ==")
sent.clear()
r = client.post(f"{BASE}/kidA/friend-games/{gid_quiz}/result",
                json={"score": 4, "time_ms": 10000}, headers=H(tokA))
check("kidA submits quiz result 200", r.status_code == 200, r.text)
check("opponent gets finished-your-turn push", len(sent) == 1 and sent[0]["token"] == FAKE_B,
      f"sent={sent}")
check("first-result kind is turn", sent[0]["data"].get("kind") == "turn", str(sent[0]["data"]))
sent.clear()
r = client.post(f"{BASE}/kidB/friend-games/{gid_quiz}/result",
                json={"score": 3, "time_ms": 12000}, headers=H(tokB))
check("kidB submits quiz result 200", r.status_code == 200, r.text)
check("game finished", r.json().get("status") == "finished", r.text)
check("finisher push sent to A", len(sent) == 1 and sent[0]["token"] == FAKE_A, f"sent={sent}")
check("finisher data kind is finished", sent[0]["data"].get("kind") == "finished",
      str(sent[0]["data"]))
check("finisher title names the outcome", "won" in sent[0]["title"] or "draw" in sent[0]["title"],
      sent[0]["title"])

print("== Resign push ==")
sent.clear()
r = challenge("chess", side="white")
gid_chess2 = r.json()["id"]
sent.clear()
r = client.post(f"{BASE}/kidA/friend-games/{gid_chess2}/resign", headers=H(tokA))
check("resign 200", r.status_code == 200, r.text)
check("resign push sent to B", len(sent) == 1 and sent[0]["token"] == FAKE_B, f"sent={sent}")
check("resign title says resigned", "resigned" in sent[0]["title"], sent[0]["title"])

print("== Rematch push ==")
sent.clear()
r = client.post(f"{BASE}/kidA/friend-games/{gid_quiz}/rematch", headers=H(tokA))
check("rematch 200", r.status_code == 200, r.text)
check("rematch push sent to B", len(sent) == 1 and sent[0]["token"] == FAKE_B, f"sent={sent}")
check("rematch title says rematch", "rematch" in sent[0]["title"], sent[0]["title"])
check("rematch data kind is challenge", sent[0]["data"].get("kind") == "challenge",
      str(sent[0]["data"]))

print("== Opt-out ==")
r = client.post("/accounts/game-notifications", json={"enabled": False}, headers=H(tokB))
check("B opts out", r.status_code == 200, r.text)
sent.clear()
r = challenge("quiz")
check("challenge still creates the game", r.status_code == 200, r.text)
check("no push while opted out", len(sent) == 0, f"sent={sent}")
r = client.post("/accounts/game-notifications", json={"enabled": True}, headers=H(tokB))
check("B opts back in", r.status_code == 200, r.text)

print("== Same-parent game never notifies ==")
conn = _accounts._db()
conn.execute("INSERT INTO children (id, parent_id, name, xp, created_at) VALUES (?, ?, ?, 0, ?)",
             ("kidA2", "p_kidA", "Asha Two", time.time()))
conn.execute("INSERT INTO leaderboard_identity (child_id, group_code, nickname, group_name, updated_at)"
             " VALUES (?, ?, ?, 'Tiger Family', ?)",
             ("kidA2", "TIGER-42", "Alpha2", time.time()))
conn.commit()
conn.close()
sent.clear()
r = client.post(f"{BASE}/kidA/friend-games", json={"opponent_child_id": "kidA2", "game": "quiz"},
                headers=H(tokA))
check("same-parent challenge creates", r.status_code == 200, r.text)
check("same-parent challenge sends no push", len(sent) == 0, f"sent={sent}")

print("== Dead token is deleted ==")
_dead_mode["on"] = True
sent.clear()
r = challenge("quiz")
check("challenge creates while token dead", r.status_code == 200, r.text)
conn = _accounts._db()
left = conn.execute("SELECT COUNT(*) AS n FROM device_tokens WHERE token = ?", (FAKE_B,)).fetchone()["n"]
conn.close()
check("dead token deleted from device_tokens", left == 0, f"left={left}")
_dead_mode["on"] = False
# Re-register B's token for the last test.
r = client.post("/accounts/device-token", json={"token": FAKE_B, "sandbox": False}, headers=H(tokB))
check("B re-registers token", r.status_code == 200, r.text)

print("== Push failure never breaks the game ==")
_raise_mode["on"] = True
sent.clear()
r = challenge("quiz")
check("challenge still 200 when APNs raises", r.status_code == 200, r.text)
check("no push recorded when APNs raises", len(sent) == 0, f"sent={sent}")
_raise_mode["on"] = False

print("== delete_account removes parent_prefs ==")
r = client.delete("/accounts/me", headers=H(tokB))
check("delete B account 200", r.status_code == 200, r.text)
conn = _accounts._db()
left = conn.execute("SELECT COUNT(*) AS n FROM parent_prefs WHERE parent_id = ?", ("p_kidB",)).fetchone()["n"]
conn.close()
check("parent_prefs row gone after delete_account", left == 0, f"left={left}")
conn = _accounts._db()
left = conn.execute("SELECT COUNT(*) AS n FROM device_tokens WHERE parent_id = ?", ("p_kidB",)).fetchone()["n"]
conn.close()
check("device_tokens gone after delete_account", left == 0, f"left={left}")

print(f"\n{len(passed)} passed, {len(failed)} failed")
if failed:
    print("FAILED:", failed)
    sys.exit(1)
print("ALL GAME-NOTIFY TESTS PASSED")
