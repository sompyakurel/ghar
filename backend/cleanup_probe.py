"""One-off cleanup (2026-11-12): delete the security audit's probe
account (security-audit-probe-20261111@example.invalid) and every row
tied to it from the live database.

Safe to run more than once — it only touches rows belonging to that
one parent account. Run it on the Fly machine after the security-set
deploy:

    fly ssh console -a backend-patient-wave-3724 -C "python3 /app/cleanup_probe.py"

DB_PATH is honoured from the environment (Fly sets /data/leaderboard.db).
"""
import os
import sqlite3
from pathlib import Path

EMAIL = "security-audit-probe-20261111@example.invalid"
DB_PATH = Path(os.environ.get("DB_PATH", "/data/leaderboard.db"))

conn = sqlite3.connect(DB_PATH)
conn.row_factory = sqlite3.Row

row = conn.execute("SELECT id FROM parents WHERE email = ?", (EMAIL,)).fetchone()
if not row:
    print(f"nothing to do: no parent with email {EMAIL}")
    raise SystemExit(0)
pid = row[0]

tables = [r[0] for r in conn.execute("SELECT name FROM sqlite_master WHERE type='table'")]
child_ids = [r[0] for r in conn.execute("SELECT id FROM children WHERE parent_id = ?", (pid,))]

# Groups the probe owned (and their scores) go first.
if "groups" in tables:
    for (code,) in conn.execute("SELECT code FROM groups WHERE owner_parent_id = ?", (pid,)):
        n = conn.execute("DELETE FROM scores WHERE group_code = ?", (code,)).rowcount
        conn.execute("DELETE FROM groups WHERE code = ?", (code,))
        print(f"group {code}: deleted with {n} score row(s)")

# Every table keyed by parent_id or child_id loses the probe's rows.
for t in tables:
    cols = [c[1] for c in conn.execute(f"PRAGMA table_info({t})")]
    if "child_id" in cols and child_ids:
        marks = ",".join("?" * len(child_ids))
        n = conn.execute(f"DELETE FROM {t} WHERE child_id IN ({marks})", child_ids).rowcount
        if n:
            print(f"{t}: deleted {n} row(s) by child_id")
    if "parent_id" in cols:
        n = conn.execute(f"DELETE FROM {t} WHERE parent_id = ?", (pid,)).rowcount
        if n:
            print(f"{t}: deleted {n} row(s) by parent_id")

conn.execute("DELETE FROM parents WHERE id = ?", (pid,))
conn.commit()
print(f"probe account {EMAIL} removed (parent id {pid}, {len(child_ids)} child profile(s))")
