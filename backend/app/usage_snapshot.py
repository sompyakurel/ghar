"""Ghar usage snapshot — a read-only report over the live database.

Run on the Fly machine (from ~/Desktop/Ghar/backend):

    fly ssh console -C "/app/.venv/bin/python /app/app/usage_snapshot.py"

Prints the signals that matter now that the site is live: accounts,
sign-ins, $7.99 unlocks, the last 7 days of learning activity, Bhunte
usage, and leaderboard size. Aggregates only — no emails, no question
text. The database is opened read-only; nothing here can change state.
"""

import os
import sqlite3
import sys
import time
from datetime import datetime, timedelta

try:
    from zoneinfo import ZoneInfo

    EASTERN = ZoneInfo("America/New_York")
except Exception:  # minimal image without tzdata — fall back to UTC
    from datetime import timezone

    EASTERN = timezone.utc


def _today() -> str:
    return datetime.now(EASTERN).strftime("%Y-%m-%d")


def _day(offset: int) -> str:
    """Eastern calendar day `offset` days from today (negative = past)."""
    return (datetime.now(EASTERN) + timedelta(days=offset)).strftime("%Y-%m-%d")


def main() -> int:
    db_path = os.environ.get("DB_PATH", "/data/leaderboard.db")
    try:
        conn = sqlite3.connect(f"file:{db_path}?mode=ro", uri=True)
    except sqlite3.Error as e:
        print(f"Could not open the database at {db_path}: {e}")
        return 1
    conn.row_factory = sqlite3.Row

    tables = {
        r[0]
        for r in conn.execute(
            "SELECT name FROM sqlite_master WHERE type = 'table'"
        ).fetchall()
    }

    def one(sql, args=()):
        try:
            row = conn.execute(sql, args).fetchone()
            return row[0] if row else 0
        except sqlite3.Error:
            return None

    def show(label, value, suffix=""):
        print(f"  {label:<38} {'—' if value is None else value}{suffix}")

    now = time.time()
    since7 = now - 7 * 86400
    since30 = now - 30 * 86400
    day_from = _day(-6)  # 7 Eastern days including today
    yesterday = _day(-1)
    today = _today()

    print(f"=== Ghar usage snapshot — {today} (Eastern) ===")
    print()

    print("ACCOUNTS")
    show("Parent accounts", one("SELECT COUNT(*) FROM parents") if "parents" in tables else None)
    if "parents" in tables:
        show(
            "New accounts (7d / 30d)",
            f"{one('SELECT COUNT(*) FROM parents WHERE created_at >= ?', (since7,))} / "
            f"{one('SELECT COUNT(*) FROM parents WHERE created_at >= ?', (since30,))}",
        )
    show("Child profiles", one("SELECT COUNT(*) FROM children") if "children" in tables else None)
    if "signin_log" in tables:
        total = one("SELECT COUNT(*) FROM signin_log WHERE at >= ?", (since7,))
        by_method = conn.execute(
            "SELECT method, COUNT(*) AS n FROM signin_log WHERE at >= ? "
            "GROUP BY method ORDER BY n DESC",
            (since7,),
        ).fetchall()
        detail = ", ".join(f"{r['method']} {r['n']}" for r in by_method)
        show("Sign-ins, last 7 days", total, f"  ({detail})" if detail else "")
    print()

    print("UNLOCKS — $7.99 one-time")
    if "parents" in tables:
        unlocked = one("SELECT COUNT(*) FROM parents WHERE unlocked = 1")
        show("Unlocked families", unlocked)
        if unlocked:
            show("Gross", f"${unlocked * 7.99:.2f}", f"  (net ≈ ${unlocked * 7.46:.2f} after Stripe's fee)")
            latest = one("SELECT MAX(unlocked_at) FROM parents WHERE unlocked = 1")
            if latest:
                when = datetime.fromtimestamp(latest, EASTERN).strftime("%Y-%m-%d")
                show("Latest unlock", when)
    else:
        show("Unlocked families", None)
    print()

    print("ACTIVITY — last 7 days")
    if "xp_daily" in tables:
        show(
            "Active children",
            one("SELECT COUNT(DISTINCT child_id) FROM xp_daily WHERE day >= ?", (day_from,)),
        )
        show(
            "XP earned",
            one("SELECT COALESCE(SUM(gained), 0) FROM xp_daily WHERE day >= ?", (day_from,)),
        )
    else:
        show("Active children", None)
    if "quiz_daily" in tables:
        row = conn.execute(
            "SELECT COALESCE(SUM(correct), 0) AS c, COALESCE(SUM(attempted), 0) AS a "
            "FROM quiz_daily WHERE day >= ?",
            (day_from,),
        ).fetchone()
        show("Quiz answers", f"{row['c']} correct of {row['a']} attempted")
    if "ask_log" in tables:
        show(
            "Bhunte questions",
            one("SELECT COUNT(*) FROM ask_log WHERE day >= ? AND answer <> ''", (day_from,)),
        )
    if "streaks" in tables:
        alive = conn.execute(
            "SELECT COUNT(*) AS n, COALESCE(MAX(count), 0) AS best FROM streaks "
            "WHERE count > 0 AND last_day >= ?",
            (yesterday,),
        ).fetchone()
        show("Children on a live streak", alive["n"], f"  (best: {alive['best']} days)" if alive["n"] else "")
    print()

    print("BHUNTE — all time")
    if "ask_log" in tables:
        show("Questions answered", one("SELECT COUNT(*) FROM ask_log WHERE answer <> ''"))
        show(
            "Children who have asked",
            one("SELECT COUNT(DISTINCT child_id) FROM ask_log WHERE answer <> ''"),
        )
    else:
        show("Questions answered", None)
    print()

    print("LEADERBOARD")
    show("Groups", one("SELECT COUNT(*) FROM groups") if "groups" in tables else None)
    show("Player rows", one("SELECT COUNT(*) FROM scores") if "scores" in tables else None)
    if "friend_games" in tables:
        show(
            "Friend games played",
            one("SELECT COUNT(*) FROM friend_games WHERE status = 'finished'"),
        )

    conn.close()
    return 0


if __name__ == "__main__":
    sys.exit(main())
