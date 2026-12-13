"""Smoke tests for streak reminders (2026-12-04): device tokens +
the daily admin cron. Tests against a temp SQLite DB, never the real one.
Run: .venv/bin/python test_streak.py
"""
import os
import sys
import tempfile
from datetime import datetime, timedelta
from zoneinfo import ZoneInfo

TMP = tempfile.mktemp(suffix=".db")
os.environ["DB_PATH"] = TMP
os.environ.pop("RESEND_API_KEY", None)
# The cron secret for this test run (the endpoint reads it from env).
os.environ["STREAK_CRON_SECRET"] = "test-cron-secret"

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from fastapi.testclient import TestClient
from app.main import app
import app.accounts as _accounts

client = TestClient(app)
passed, failed = [], []


def check(name, cond, extra=""):
    if cond:
        passed.append(name)
        print(f"  PASS {name}")
    else:
        failed.append(name)
        print(f"  FAIL {name} {extra}")


# Stub the email sender + deterministic code, same as test_sync.py.
_accounts.RESEND_API_KEY = "key"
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


def admin_headers():
    return {"X-Cron-Secret": "test-cron-secret"}


# Eastern today/yesterday (mirror the server's _today_eastern).
ET = ZoneInfo("America/New_York")
now_et = datetime.now(ET)
today = now_et.strftime("%Y-%m-%d")
yesterday = (now_et - timedelta(days=1)).strftime("%Y-%m-%d")
two_days_ago = (now_et - timedelta(days=2)).strftime("%Y-%m-%d")

tok = parent_session("streak@example.com")
kid = child_for(tok, "Rej")
FAKE_TOKEN = "a" * 64

print("== Device tokens ==")
r = client.post("/accounts/device-token", json={"token": FAKE_TOKEN, "sandbox": False})
check("POST device-token, no session -> 401", r.status_code == 401, f"got {r.status_code}")
r = client.post("/accounts/device-token", json={"token": "not-hex", "sandbox": False}, headers=auth(tok))
check("POST device-token, bad token -> 422", r.status_code == 422, f"got {r.status_code}")
r = client.post("/accounts/device-token", json={"token": FAKE_TOKEN, "sandbox": False}, headers=auth(tok))
check("POST device-token, ok -> 200", r.status_code == 200, f"got {r.status_code} {r.text}")
r = client.post("/accounts/device-token", json={"token": FAKE_TOKEN, "sandbox": True}, headers=auth(tok))
check("POST device-token again (refresh) -> 200", r.status_code == 200, f"got {r.status_code}")
r = client.delete("/accounts/device-token", headers=auth(tok))
check("DELETE device-token -> 200", r.status_code == 200, f"got {r.status_code}")
# Re-register for the cron tests.
r = client.post("/accounts/device-token", json={"token": FAKE_TOKEN, "sandbox": False}, headers=auth(tok))
assert r.status_code == 200

print("== Admin cron auth + hour gate ==")
r = client.post("/admin/streak-reminders", json={})
check("POST admin, no secret -> 401", r.status_code == 401, f"got {r.status_code}")
r = client.post("/admin/streak-reminders", json={}, headers={"X-Cron-Secret": "wrong"})
check("POST admin, wrong secret -> 401", r.status_code == 401, f"got {r.status_code}")
r = client.post("/admin/streak-reminders", json={}, headers=admin_headers())
# Evening window is 19:00-23:00 ET (widened Dec 12, 2026: GitHub
# scheduled runs arrive hours late; the in-process thread is the
# primary trigger and reminder_log dedups per child per day).
if 19 <= now_et.hour < 23:
    check("POST admin, no force in evening window -> runs (not skipped)", r.status_code == 200 and "skipped" not in r.json(), f"got {r.status_code} {r.text}")
else:
    check("POST admin, no force off-hours -> 200 skipped", r.status_code == 200 and r.json().get("skipped") == "outside 7-11pm ET window", f"got {r.status_code} {r.text}")

print("== At-risk logic (force=true, APNs mocked) ==")
# Mock the APNs sender: record calls, always succeed.
sent_calls = []


def fake_send(token, sandbox, title, body):
    sent_calls.append((token, sandbox, title, body))
    return {"ok": True, "status": 200, "reason": None, "dead": False}


_accounts.send_push = fake_send

# Child A: streak live, last active yesterday, no practice today -> at risk.
r = client.post(f"/accounts/children/{kid}/streak",
                json={"count": 5, "last_day": yesterday, "daily_done": "",
                      "daily_quiz_date": "", "daily_quiz_count": 0},
                headers=auth(tok))
assert r.status_code == 200, r.text
r = client.post("/admin/streak-reminders", json={"force": True}, headers=admin_headers())
check("force run sends 1 reminder", r.status_code == 200 and r.json().get("sent") == 1, f"got {r.status_code} {r.text}")
check("push went to the registered token", len(sent_calls) == 1 and sent_calls[0][0] == FAKE_TOKEN, f"got {sent_calls}")
check("push body names the child + streak", len(sent_calls) == 1 and "Rej" in sent_calls[0][3] and "5-day" in sent_calls[0][3], f"got {sent_calls[0][3] if sent_calls else ''}")
# Second run same day: per-day guard, no duplicate.
r = client.post("/admin/streak-reminders", json={"force": True}, headers=admin_headers())
check("second run same day -> already_sent, no duplicate", r.status_code == 200 and r.json().get("already_sent") == 1 and len(sent_calls) == 1, f"got {r.status_code} {r.text}")

print("== Not at risk: practiced today ==")
kid2 = child_for(tok, "Kid Two")
r = client.post(f"/accounts/children/{kid2}/streak",
                json={"count": 3, "last_day": today, "daily_done": today,
                      "daily_quiz_date": "", "daily_quiz_count": 0},
                headers=auth(tok))
assert r.status_code == 200, r.text
r = client.post("/admin/streak-reminders", json={"force": True}, headers=admin_headers())
check("practiced today -> sent stays 0", r.status_code == 200 and r.json().get("sent") == 0, f"got {r.status_code} {r.text}")

print("== Not at risk: streak already broken ==")
kid3 = child_for(tok, "Kid Three")
r = client.post(f"/accounts/children/{kid3}/streak",
                json={"count": 4, "last_day": two_days_ago, "daily_done": "",
                      "daily_quiz_date": "", "daily_quiz_count": 0},
                headers=auth(tok))
assert r.status_code == 200, r.text
r = client.post("/admin/streak-reminders", json={"force": True}, headers=admin_headers())
check("last active 2 days ago -> sent stays 0", r.status_code == 200 and r.json().get("sent") == 0, f"got {r.status_code} {r.text}")

print("== Dead token is deleted ==")


def fake_send_dead(token, sandbox, title, body):
    sent_calls.append((token, sandbox, title, body))
    return {"ok": False, "status": 410, "reason": "Unregistered", "dead": True}


_accounts.send_push = fake_send_dead
kid4 = child_for(tok, "Kid Four")
r = client.post(f"/accounts/children/{kid4}/streak",
                json={"count": 2, "last_day": yesterday, "daily_done": "",
                      "daily_quiz_date": "", "daily_quiz_count": 0},
                headers=auth(tok))
assert r.status_code == 200, r.text
r = client.post("/admin/streak-reminders", json={"force": True}, headers=admin_headers())
check("dead-token run still counts as sent", r.status_code == 200 and r.json().get("sent") == 1, f"got {r.status_code} {r.text}")
# A fresh at-risk child now finds no token (it was deleted) -> no_token.
_accounts.send_push = fake_send
sent_calls.clear()
kid5 = child_for(tok, "Kid Five")
r = client.post(f"/accounts/children/{kid5}/streak",
                json={"count": 1, "last_day": yesterday, "daily_done": "",
                      "daily_quiz_date": "", "daily_quiz_count": 0},
                headers=auth(tok))
assert r.status_code == 200, r.text
r = client.post("/admin/streak-reminders", json={"force": True}, headers=admin_headers())
check("dead token removed -> no_token, nothing sent", r.status_code == 200 and r.json().get("sent") == 0 and r.json().get("no_token") == 1 and len(sent_calls) == 0, f"got {r.status_code} {r.text} {sent_calls}")

print()
print(f"STREAK: {len(passed)} passed, {len(failed)} failed")
if failed:
    print("FAILED:", failed)
    sys.exit(1)
print("ALL STREAK TESTS PASSED")
