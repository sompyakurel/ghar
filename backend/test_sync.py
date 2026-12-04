"""Functional tests for the cross-device sync endpoints (2026-11-09).
Everything that used to live in localStorage only — streak, map, deck
rewards, writing, Suga, My Ghar, games, quiz stats, leaderboard identity,
My Name — now syncs to the same SQLite file as the rest of the account.
Tests against a temp SQLite DB, never the real one.
Run: .venv/bin/python test_sync.py
"""
import os
import sys
import tempfile

TMP = tempfile.mktemp(suffix=".db")
os.environ["DB_PATH"] = TMP
os.environ.pop("RESEND_API_KEY", None)

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from fastapi.testclient import TestClient
try:
    from app.main import app
    import app.accounts as _accounts
except ImportError:  # scratch copies of the backend named "pkg"
    from pkg.main import app
    import pkg.accounts as _accounts

client = TestClient(app)
passed = []
failed = []


def check(name, cond, extra=""):
    if cond:
        passed.append(name)
        print(f"  PASS {name}")
    else:
        failed.append(name)
        print(f"  FAIL {name} {extra}")


# Sign-in bootstrap (updated 2026-11-12): request-link no longer returns
# a dev_link — it fails closed without an email key (audit M7). Stub the
# sender + a deterministic code in-process and sign in via verify-code.
_accounts.RESEND_API_KEY = "test-key"
_sent_codes = {}
_accounts._send_magic_link_email = lambda email, link, code: _sent_codes.__setitem__(email, code)


def parent_session(email):
    r = client.post("/accounts/request-link", json={"email": email})
    assert r.status_code == 200, r.text
    r = client.post("/accounts/verify-code", json={"email": email, "code": _sent_codes[email]})
    assert r.status_code == 200, r.text
    return r.json()["session_token"]


def child_for(token, name="Test Kid"):
    r = client.post("/accounts/children", json={"name": name},
                    headers={"Authorization": f"Bearer {token}"})
    assert r.status_code == 200, r.text
    return r.json()["id"]


def auth(token):
    return {"Authorization": f"Bearer {token}"}


tokA = parent_session("sync-a@example.com")
tokB = parent_session("sync-b@example.com")
childA = child_for(tokA, "Kid A")
childB = child_for(tokB, "Kid B")
baseA = f"/accounts/children/{childA}"
baseB = f"/accounts/children/{childB}"

print("== Auth: sync endpoints need a session + own child ==")
r = client.get(f"{baseA}/streak")
check("GET streak, no token -> 401", r.status_code == 401, f"got {r.status_code}")
r = client.get(f"{baseA}/streak", headers=auth(tokB))
check("GET streak, other parent -> 404", r.status_code == 404, f"got {r.status_code}")
r = client.get(f"{baseA}/map", headers=auth("bad-token"))
check("GET map, bad token -> 401", r.status_code == 401, f"got {r.status_code}")

print("== Streak: empty, save, merge, stale ==")
r = client.get(f"{baseA}/streak", headers=auth(tokA))
check("GET streak empty -> zeros", r.status_code == 200 and r.json()["count"] == 0, r.text)
r = client.post(f"{baseA}/streak", json={"count": 3, "last_day": "2026-11-08",
                "daily_done": "2026-11-08", "daily_quiz_date": "2026-11-08",
                "daily_quiz_count": 4}, headers=auth(tokA))
check("POST streak -> 200", r.status_code == 200, r.text)
r = client.get(f"{baseA}/streak", headers=auth(tokA))
check("GET streak -> count 3", r.json()["count"] == 3 and r.json()["last_day"] == "2026-11-08", r.text)
r = client.post(f"{baseA}/streak", json={"count": 2, "last_day": "2026-11-07"}, headers=auth(tokA))
check("POST streak stale date -> 200, ignored", r.status_code == 200, r.text)
r = client.get(f"{baseA}/streak", headers=auth(tokA))
check("streak still 3 after stale post", r.json()["count"] == 3, r.text)
r = client.post(f"{baseA}/streak", json={"count": 5, "last_day": "2026-11-09"}, headers=auth(tokA))
check("POST streak newer date -> count 5", r.status_code == 200 and r.json()["count"] == 5, r.text)
r = client.post(f"{baseA}/streak", json={"count": 99, "last_day": "not-a-date"}, headers=auth(tokA))
check("POST streak bad date -> 422", r.status_code == 422, f"got {r.status_code}")
r = client.post(f"{baseA}/streak", json={"count": 99999, "last_day": "2026-11-09"}, headers=auth(tokA))
check("POST streak count over cap -> 422", r.status_code == 422, f"got {r.status_code}")

print("== Map: found set, idempotent, explorer flag ==")
r = client.get(f"{baseA}/map", headers=auth(tokA))
check("GET map empty -> found []", r.json()["found"] == [], r.text)
r = client.post(f"{baseA}/map", json={"place_id": "sagarmatha"}, headers=auth(tokA))
check("POST map place -> 200", r.status_code == 200, r.text)
r = client.post(f"{baseA}/map", json={"place_id": "sagarmatha"}, headers=auth(tokA))
check("POST map same place twice -> 200 (idempotent)", r.status_code == 200, r.text)
r = client.post(f"{baseA}/map", json={"place_id": "chitwan"}, headers=auth(tokA))
r = client.get(f"{baseA}/map", headers=auth(tokA))
check("GET map -> 2 places, no dupes", r.json()["found"] == ["sagarmatha", "chitwan"], r.text)
check("explorer_awarded false", r.json()["explorer_awarded"] is False)
r = client.post(f"{baseA}/map", json={"explorer_awarded": True}, headers=auth(tokA))
r = client.get(f"{baseA}/map", headers=auth(tokA))
check("explorer_awarded true after POST", r.json()["explorer_awarded"] is True, r.text)
r = client.get(f"{baseB}/map", headers=auth(tokB))
check("other child map is empty", r.json()["found"] == [], r.text)

print("== Deck rewards: record + idempotent ==")
r = client.get(f"{baseA}/deck-rewards", headers=auth(tokA))
check("GET deck-rewards empty", r.json()["rewarded"] == [], r.text)
r = client.post(f"{baseA}/deck-rewards", json={"deck_id": "alphabet"}, headers=auth(tokA))
check("POST deck-reward -> 200", r.status_code == 200, r.text)
r = client.post(f"{baseA}/deck-rewards", json={"deck_id": "alphabet"}, headers=auth(tokA))
r = client.get(f"{baseA}/deck-rewards", headers=auth(tokA))
check("deck-rewards has alphabet once", r.json()["rewarded"] == ["alphabet"], r.text)
r = client.post(f"{baseA}/deck-rewards", json={"deck_id": ""}, headers=auth(tokA))
check("POST deck-reward blank -> 422", r.status_code == 422, f"got {r.status_code}")

print("== Writing: status moves forward only, boxes ==")
r = client.get(f"{baseA}/writing", headers=auth(tokA))
check("GET writing empty", r.json() == {"traced": [], "done": [], "tracexp": [], "boxes_granted": [], "boxes": 0}, r.text)
r = client.post(f"{baseA}/writing", json={"word_id": "apple", "status": "traced"}, headers=auth(tokA))
check("POST writing traced -> 200", r.status_code == 200, r.text)
r = client.post(f"{baseA}/writing", json={"word_id": "apple", "status": "done"}, headers=auth(tokA))
r = client.post(f"{baseA}/writing", json={"word_id": "apple", "status": "traced"}, headers=auth(tokA))
r = client.get(f"{baseA}/writing", headers=auth(tokA))
check("writing apple stays done (no downgrade)", r.json()["done"] == ["apple"] and r.json()["traced"] == [], r.text)
r = client.post(f"{baseA}/writing", json={"trace_xp": "apple"}, headers=auth(tokA))
r = client.get(f"{baseA}/writing", headers=auth(tokA))
check("trace_xp recorded for apple", r.json()["tracexp"] == ["apple"], r.text)
r = client.post(f"{baseA}/writing", json={"word_id": "ball", "status": "bogus"}, headers=auth(tokA))
check("POST writing bad status -> 422", r.status_code == 422, f"got {r.status_code}")
r = client.post(f"{baseA}/writing", json={"section": "fruits", "boxes": 1}, headers=auth(tokA))
r = client.post(f"{baseA}/writing", json={"section": "fruits", "boxes": 0}, headers=auth(tokA))
r = client.get(f"{baseA}/writing", headers=auth(tokA))
check("writing box granted once, count stays 1", r.json()["boxes_granted"] == ["fruits"] and r.json()["boxes"] == 1, r.text)

print("== Suga: taught words + fed date ==")
r = client.get(f"{baseA}/suga", headers=auth(tokA))
check("GET suga empty", r.json() == {"taught": [], "fed_date": "", "fed_count": 0, "name": ""}, r.text)
r = client.post(f"{baseA}/suga", json={"word_id": "namaste"}, headers=auth(tokA))
r = client.post(f"{baseA}/suga", json={"word_id": "namaste"}, headers=auth(tokA))
r = client.post(f"{baseA}/suga", json={"fed_date": "2026-11-09"}, headers=auth(tokA))
r = client.get(f"{baseA}/suga", headers=auth(tokA))
check("suga taught once + fed date", r.json()["taught"] == ["namaste"] and r.json()["fed_date"] == "2026-11-09", r.text)
r = client.post(f"{baseA}/suga", json={"fed_count": 3}, headers=auth(tokA))
r = client.post(f"{baseA}/suga", json={"fed_count": 2}, headers=auth(tokA))
r = client.get(f"{baseA}/suga", headers=auth(tokA))
check("suga fed_count max-merges to 3", r.json()["fed_count"] == 3, r.text)
r = client.post(f"{baseA}/suga", json={"fed_date": "yesterday"}, headers=auth(tokA))
check("POST suga bad fed_date -> 422", r.status_code == 422, f"got {r.status_code}")

print("== My Ghar: partial updates don't wipe ==")
r = client.get(f"{baseA}/myghar", headers=auth(tokA))
check("GET myghar empty", r.json() == {"dog_name": "", "house_name": "", "layout": {}, "bones": 0, "free_used": 0, "set_bonuses_json": "[]", "level_claimed_json": "0", "stored_json": "{}"}, r.text)
r = client.post(f"{baseA}/myghar", json={"dog_name": "Bhunte", "layout_json": '{"tulsi": [0.2, 0.5]}'}, headers=auth(tokA))
check("POST myghar -> 200", r.status_code == 200, r.text)
r = client.post(f"{baseA}/myghar", json={"house_name": "Pyakurel House"}, headers=auth(tokA))
r = client.get(f"{baseA}/myghar", headers=auth(tokA))
check("myghar keeps dog + layout after house rename",
      r.json()["dog_name"] == "Bhunte" and r.json()["house_name"] == "Pyakurel House"
      and r.json()["layout"] == {"tulsi": [0.2, 0.5]}, r.text)
r = client.post(f"{baseA}/myghar", json={"layout_json": "not json"}, headers=auth(tokA))
check("POST myghar bad layout -> 422", r.status_code == 422, f"got {r.status_code}")

print("== Games: daily caps, new day resets, best is max ==")
r = client.get(f"{baseA}/games", headers=auth(tokA))
check("GET games empty", r.json() == {"daily": {}, "best": {}, "best_by_diff": {}}, r.text)
r = client.post(f"{baseA}/games", json={"game": "balloon", "day": "2026-11-09", "paid": 2, "xp_today": 4}, headers=auth(tokA))
check("POST game balloon -> 200", r.status_code == 200, r.text)
r = client.post(f"{baseA}/games", json={"game": "balloon", "day": "2026-11-09", "paid": 1, "xp_today": 2}, headers=auth(tokA))
r = client.get(f"{baseA}/games", headers=auth(tokA))
check("balloon same day keeps max paid 2", r.json()["daily"]["balloon"]["paid"] == 2, r.text)
r = client.post(f"{baseA}/games", json={"game": "balloon", "day": "2026-11-10", "paid": 1, "xp_today": 2}, headers=auth(tokA))
r = client.get(f"{baseA}/games", headers=auth(tokA))
# Audit #8: the server ignores the client-sent day and stores today Eastern,
# so posting a different day no longer simulates a new day — assert the
# canonicalization itself (stored day is today, paid max-merges).
from datetime import datetime
from zoneinfo import ZoneInfo
today_eastern = datetime.now(ZoneInfo("America/New_York")).strftime("%Y-%m-%d")
check("balloon day canonicalized to today Eastern, paid max-merges",
      r.json()["daily"]["balloon"]["day"] == today_eastern
      and r.json()["daily"]["balloon"]["paid"] == 2, r.text)
r = client.post(f"{baseA}/games", json={"game": "chess", "best": 5}, headers=auth(tokA))
r = client.post(f"{baseA}/games", json={"game": "chess", "best": 3}, headers=auth(tokA))
r = client.get(f"{baseA}/games", headers=auth(tokA))
check("chess best stays 5", r.json()["best"]["chess"] == 5, r.text)
r = client.post(f"{baseA}/games", json={"game": "fetch", "day": "2026-11-09", "paid": 3, "xp_today": 6}, headers=auth(tokA))
check("POST game fetch -> 200", r.status_code == 200, r.text)
r = client.post(f"{baseA}/games", json={"game": "memory", "difficulty": "easy", "best": 12}, headers=auth(tokA))
r = client.post(f"{baseA}/games", json={"game": "memory", "difficulty": "easy", "best": 15}, headers=auth(tokA))
r = client.post(f"{baseA}/games", json={"game": "memory", "difficulty": "easy", "best": 9}, headers=auth(tokA))
r = client.get(f"{baseA}/games", headers=auth(tokA))
check("memory easy best min-merges to 9", r.json()["best_by_diff"]["memory"]["easy"] == 9, r.text)
r = client.post(f"{baseA}/games", json={"game": "scramble", "difficulty": "hard", "best": 4}, headers=auth(tokA))
r = client.post(f"{baseA}/games", json={"game": "scramble", "difficulty": "hard", "best": 5}, headers=auth(tokA))
r = client.get(f"{baseA}/games", headers=auth(tokA))
check("scramble hard best max-merges to 5", r.json()["best_by_diff"]["scramble"]["hard"] == 5, r.text)
r = client.post(f"{baseA}/games", json={"game": "memory", "difficulty": "extreme", "best": 1}, headers=auth(tokA))
check("POST game bad difficulty -> 422", r.status_code == 422, f"got {r.status_code}")
r = client.post(f"{baseA}/games", json={"game": "poker", "day": "2026-11-09", "paid": 1}, headers=auth(tokA))
check("POST game unknown game -> 422", r.status_code == 422, f"got {r.status_code}")
r = client.post(f"{baseA}/games", json={"game": "balloon", "day": "tomorrow", "paid": 1}, headers=auth(tokA))
check("POST game bad day -> 422", r.status_code == 422, f"got {r.status_code}")

print("== Quiz stats: max-merge ==")
r = client.get(f"{baseA}/quiz-stats", headers=auth(tokA))
check("GET quiz-stats empty", r.json()["streak_best"] == 0 and r.json()["correct_total"] == 0 and r.json()["today"]["correct"] == 0 and r.json()["today"]["attempted"] == 0, r.text)
r = client.post(f"{baseA}/quiz-stats", json={"streak_best": 7, "correct_total": 42}, headers=auth(tokA))
r = client.post(f"{baseA}/quiz-stats", json={"streak_best": 3, "correct_total": 10}, headers=auth(tokA))
r = client.get(f"{baseA}/quiz-stats", headers=auth(tokA))
check("quiz-stats keep max", r.json()["streak_best"] == 7 and r.json()["correct_total"] == 42 and r.json()["today"]["correct"] == 0 and r.json()["today"]["attempted"] == 0, r.text)

print("== Leaderboard identity: save + partial ==")
r = client.get(f"{baseA}/leaderboard-identity", headers=auth(tokA))
check("GET leaderboard-identity empty", r.json() == {"group_code": "", "nickname": "", "group_name": ""}, r.text)
r = client.post(f"{baseA}/leaderboard-identity", json={"group_code": "AB12CD", "nickname": "StarKid", "group_name": "Pyakurel Family"}, headers=auth(tokA))
check("POST leaderboard-identity -> 200", r.status_code == 200, r.text)
r = client.post(f"{baseA}/leaderboard-identity", json={"nickname": "MoonKid"}, headers=auth(tokA))
r = client.get(f"{baseA}/leaderboard-identity", headers=auth(tokA))
check("nickname updated, code + group kept",
      r.json() == {"group_code": "AB12CD", "nickname": "MoonKid", "group_name": "Pyakurel Family"}, r.text)

print("== Leaderboard identity DELETE ==")
r = client.delete(f"{baseA}/leaderboard-identity", headers=auth(tokA))
check("DELETE leaderboard-identity -> 200", r.status_code == 200, r.text)
r = client.get(f"{baseA}/leaderboard-identity", headers=auth(tokA))
check("identity empty after DELETE", r.json() == {"group_code": "", "nickname": "", "group_name": ""}, r.text)

print("== My Name ==")
r = client.get(f"{baseA}/myname", headers=auth(tokA))
check("GET myname empty", r.json() == {"english": "", "devanagari": ""}, r.text)
r = client.post(f"{baseA}/myname", json={"english": "Aasha", "devanagari": "आशा"}, headers=auth(tokA))
check("POST myname -> 200", r.status_code == 200, r.text)
r = client.get(f"{baseA}/myname", headers=auth(tokA))
check("myname round-trips", r.json() == {"english": "Aasha", "devanagari": "आशा"}, r.text)

print("== Admin tables (database browser) ==")
r = client.get("/accounts/admin/tables", headers=auth(tokA))
check("GET admin/tables -> 200", r.status_code == 200, r.text)
names = [tb["name"] for tb in r.json()["tables"]]
check("admin/tables lists the sync tables", "streaks" in names and "map_found" in names and "trace_xp" in names and "game_best" in names, str(names))
check("admin/tables hides the auth tables", not any(n in names for n in ("parents", "magic_links", "sessions")), str(names))
# Parent A sees only their own children's rows.
streak_tb = next(tb for tb in r.json()["tables"] if tb["name"] == "streaks")
check("admin/tables streak row belongs to parent A", len(streak_tb["rows"]) == 1 and streak_tb["rows"][0][1] == 5, str(streak_tb["rows"]))
map_tb = next(tb for tb in r.json()["tables"] if tb["name"] == "map_found")
check("admin/tables map_found has parent A's places", sorted(row[1] for row in map_tb["rows"]) == ["chitwan", "sagarmatha"], str(map_tb["rows"]))
# Parent B sees only their own (empty) tables.
r = client.get("/accounts/admin/tables", headers=auth(tokB))
streak_b = next(tb for tb in r.json()["tables"] if tb["name"] == "streaks")
check("parent B sees no streak rows", streak_b["rows"] == [], str(streak_b["rows"]))
# No token, no access.
r = client.get("/accounts/admin/tables")
check("GET admin/tables without token -> 401", r.status_code == 401, f"got {r.status_code}")

print("== Delete child wipes the sync tables ==")
r = client.delete(f"{baseA}", headers=auth(tokA))
check("DELETE child -> 200", r.status_code == 200, r.text)
r = client.get(f"{baseA}/streak", headers=auth(tokA))
check("GET streak after delete -> 404", r.status_code == 404, f"got {r.status_code}")

print()
print(f"PASSED {len(passed)}  FAILED {len(failed)}")
if failed:
    print("FAILED:", failed)
    sys.exit(1)
print("ALL SYNC TESTS PASS")
