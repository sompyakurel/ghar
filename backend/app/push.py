"""
Ghar push notifications — Apple Push Notification service (APNs).

Sends streak reminders to a parent's devices. Token-based APNs auth
(.p8 key) — no certificates to renew. The .p8, Key ID and Team ID are
Fly secrets (APNS_KEY_P8, APNS_KEY_ID, APNS_TEAM_ID); they never live
in the repo or in chat.

Design notes for Som:
- One key works for every app under the team (team scoped, all topics),
  and for both sandbox and production — the endpoint you hit decides
  the environment, not the key. TestFlight and the App Store are
  production; only an Xcode debug build is sandbox.
- The JWT is minted fresh for each daily run (max 60 min life; Apple
  rejects tokens older than an hour). Never cache it across days.
- A 410 (Unregistered) or 400 BadDeviceToken means the token is dead
  (app deleted, or the wrong environment) — the caller deletes it so
  we stop sending to a dead address. Never delete on any other status:
  a 403 is OUR auth problem, and a 429/500 is Apple's, not the token's.
- The reminder is time-sensitive: apns-expiration 0 means deliver now
  or drop it. A 7 PM reminder delivered at 3 AM is worse than none.
"""
import os
import time

import httpx
import jwt

BUNDLE_ID = "com.sompyakurel.Ghar"
APNS_PROD = "https://api.push.apple.com:443/3/device/"
APNS_SANDBOX = "https://api.sandbox.push.apple.com:443/3/device/"

# Statuses where the token is dead and must be removed.
_DEAD = {("400", "BadDeviceToken"), ("410", "Unregistered")}


def _config():
    """Read the APNs credentials from env. Raises RuntimeError if unset."""
    key_id = os.environ.get("APNS_KEY_ID", "")
    team_id = os.environ.get("APNS_TEAM_ID", "")
    p8 = os.environ.get("APNS_KEY_P8", "")
    if not key_id or not team_id or not p8:
        raise RuntimeError("APNs not configured (APNS_KEY_ID / APNS_TEAM_ID / APNS_KEY_P8)")
    return key_id, team_id, p8


def _provider_token(key_id: str, team_id: str, p8: str) -> str:
    """Mint a fresh APNs provider JWT (ES256, 60 min max life)."""
    now = int(time.time())
    return jwt.encode(
        {"iss": team_id, "iat": now},
        p8,
        algorithm="ES256",
        headers={"kid": key_id, "typ": "JWT"},
    )


def send_push(token: str, sandbox: bool, title: str, body: str, data: dict | None = None) -> dict:
    """Send one alert to one device token.

    `data` carries custom top-level keys (outside "aps") for the app
    to act on — duel-game pushes pass {"game_id", "kind", "game"}
    so tapping the notification opens that game. Streak reminders
    pass nothing.

    Returns {"ok": bool, "status": int, "reason": str|None,
    "dead": bool} — dead=True means the token must be deleted.
    """
    key_id, team_id, p8 = _config()
    provider_token = _provider_token(key_id, team_id, p8)
    url = (APNS_SANDBOX if sandbox else APNS_PROD) + token
    payload = {"aps": {"alert": {"title": title, "body": body},
                       "sound": "default", "badge": 1}}
    if data:
        payload.update(data)
    headers = {
        "authorization": f"bearer {provider_token}",
        "apns-topic": BUNDLE_ID,
        "apns-push-type": "alert",
        "apns-priority": "10",
        "apns-expiration": "0",
    }
    with httpx.Client(http2=True, timeout=15.0) as client:
        resp = client.post(url, headers=headers, json=payload)
    reason = None
    if resp.status_code != 200:
        try:
            reason = resp.json().get("reason")
        except (ValueError, AttributeError):
            reason = resp.text[:120] if resp.text else None
    dead = (str(resp.status_code), reason) in _DEAD
    return {"ok": resp.status_code == 200, "status": resp.status_code,
            "reason": reason, "dead": dead}
