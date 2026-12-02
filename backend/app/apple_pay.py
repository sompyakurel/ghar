"""
Ghar Apple purchase leg — claims a StoreKit 2 purchase and handles
App Store Server Notifications V2.

Two rails, one flag
-------------------
A family can unlock Ghar two ways: the $7.99 web purchase (Stripe,
parents.unlocked) or the $7.99 in-app purchase (StoreKit 2,
parents.unlocked_apple). The EFFECTIVE unlock is either rail:
``unlocked OR unlocked_apple`` (see _effective_unlocked in accounts).
A refund on one rail revokes ONLY that rail — a family that bought on
both and refunds one stays unlocked via the other.

Claim flow (POST /accounts/apple-claim, parent session required)
---------------------------------------------------------------
The iOS app signs in first, then sends the StoreKit 2
``signedTransactionInfo`` JWS it got from StoreKit. The JWS is verified
here — signature + certificate chain against Apple's root certificate,
bundle id, product id, environment, and no revocation — using Apple's
own App Store Server Library (``app-store-server-library``). The
client's word alone ("I bought it") is never trusted. Verified claims
are idempotent on ``originalTransactionId``: a re-claim (restore, retry,
second device) returns the current state instead of erroring, and the
same purchase can never unlock a second family (409).

Notifications (POST /apple/notifications, no session — the signed JWS
IS the auth)
----------------------------------------------------------------------
Apple POSTs App Store Server Notifications V2 here (configure the
production + sandbox URLs in App Store Connect > App Information).
The signedPayload JWS is verified before anything inside it is
trusted. Handled types:
  REFUND / REVOKE  — revoke the Apple rail for that originalTransactionId
  REFUND_REVERSED  — REINSTATE the Apple rail (the handler everyone
                     forgets; ignoring it locks out a paying customer)
  CONSUMPTION_REQUEST — log the request with the computed facts; send
                     consumption data to Apple ONLY when
                     APPLE_CONSUMPTION_AUTO_SEND=1 (see below)
  REFUND_DECLINED, subscription lifecycle types, anything else — logged,
                     no action (one-time purchase, no subscriptions)
Every verified notification is logged in apple_notifications, so a
retry from Apple is idempotent.

Consumption data (Send Consumption Information)
-----------------------------------------------
Apple's Send Consumption Information API is a SEPARATE call from the
notification: PUT /inApps/v2/transactions/consumption/{transactionId}
with a 5-field ConsumptionRequest, authenticated by an In-App Purchase
key (NOT an App Store Connect API key — see below). Apple's own rule,
from https://developer.apple.com/documentation/appstoreserverapi/send-consumption-information:
"If the customer provided consent, respond by calling this API... If
not, don't respond to the CONSUMPTION_REQUEST notification." Ghar has
no consent capture for sharing consumption data with Apple yet, so the
default is LOG-ONLY: the request is recorded in consumption_requests
with the exact payload that WOULD be sent, and nothing leaves the
server. Som enables auto-send (APPLE_CONSUMPTION_AUTO_SEND=1) only
after adding a consent line to the privacy policy / a consent toggle.
The sender itself is implemented and tested, so enabling it is a
config change, not a build.

Verification material
---------------------
* JWS verification needs NO API key — only Apple's root certificate,
  bundled at app/apple_root_certs/AppleRootCA-G3.cer (DER, from
  https://www.apple.com/certificateauthority/, valid to 2039).
* The Send Consumption Information call needs an In-App Purchase key:
  App Store Connect > Users and Access > Integrations > In-App
  Purchase > create key. Creating the key requires the Admin role
  (Som is the Account Holder). Download the .p8 ONCE; set Fly secrets
  APPLE_IAP_KEY_ID, APPLE_IAP_ISSUER_ID, APPLE_IAP_PRIVATE_KEY (the
  .p8 contents). This key can ONLY call the App Store Server API —
  it cannot touch anything else in App Store Connect, so it is
  least-privilege by design. It is a DIFFERENT key type from the
  App Store Connect API key (the Admin key 34RL67VFJ3) — revoking
  that one does not affect this leg.
"""
import base64
import json
import os
import time
from pathlib import Path

from fastapi import APIRouter, HTTPException, Request
from pydantic import BaseModel, Field

from appstoreserverlibrary.api_client import APIException, AppStoreServerAPIClient
from appstoreserverlibrary.models.ConsumptionRequest import ConsumptionRequest
from appstoreserverlibrary.models.DeliveryStatus import DeliveryStatus
from appstoreserverlibrary.models.Environment import Environment
from appstoreserverlibrary.signed_data_verifier import (
    SignedDataVerifier,
    VerificationException,
)

from .accounts import _db as _accounts_db, _effective_unlocked, _parent_from_session

BUNDLE_ID = "com.sompyakurel.Ghar"
PRODUCT_ID = "com.sompyakurel.Ghar.unlock_all"
APP_APPLE_ID = 6819509554  # Ghar: Learn Nepali (verified live 2026-12-02)

router = APIRouter(tags=["apple"])

_ROOT_CERTS_DIR = Path(__file__).parent / "apple_root_certs"


# ---------------------------------------------------------------------------
# JWS verification (Apple's App Store Server Library).
# ---------------------------------------------------------------------------


def _load_root_certificates():
    """Apple's root certificate(s), DER bytes, bundled with the backend.
    Fail closed (503) when the bundle is missing — an unverifiable JWS
    must never unlock anything."""
    cert = _ROOT_CERTS_DIR / "AppleRootCA-G3.cer"
    if not cert.exists():
        raise FileNotFoundError(f"Apple root certificate not found: {cert}")
    return [cert.read_bytes()]


def _peek_jws_environment(signed_jws: str):
    """Read the ``environment`` claim from a JWS payload WITHOUT
    verifying it. Used ONLY to pick which verifier (Sandbox vs
    Production) to run — the verifier then fully validates the
    signature, the certificate chain, the bundle id and the
    environment. The peeked value is never trusted for anything else."""
    try:
        parts = signed_jws.split(".")
        if len(parts) != 3:
            return None
        payload = parts[1]
        payload += "=" * (-len(payload) % 4)
        data = json.loads(base64.urlsafe_b64decode(payload))
        if isinstance(data, dict):
            if isinstance(data.get("data"), dict):
                return data["data"].get("environment")
            if isinstance(data.get("summary"), dict):
                return data["summary"].get("environment")
            return data.get("environment")
    except Exception:
        return None
    return None


def _verifier_for(environment_str: str) -> SignedDataVerifier:
    """A SignedDataVerifier pinned to one environment. Production
    requires the app's Apple ID; Sandbox does not."""
    env = Environment.PRODUCTION if environment_str == "Production" else Environment.SANDBOX
    online = os.environ.get("APPLE_ONLINE_CHECKS", "1") == "1"
    return SignedDataVerifier(
        _load_root_certificates(),
        online,
        env,
        BUNDLE_ID,
        APP_APPLE_ID if env == Environment.PRODUCTION else None,
    )


def _verify_signed_transaction(signed_jws: str, allow_revoked: bool = False):
    """Verify a StoreKit 2 signedTransactionInfo JWS and return
    (decoded transaction, environment string). Rejects (400) a bad
    signature, a wrong bundle id, a different product, or a non
    non-consumable type. An already revoked transaction is rejected
    too — UNLESS allow_revoked is set, which the notification handler
    uses: a REFUND / REFUND_REVERSED notification legitimately
    carries a transaction WITH a revocation date, and that date is
    the whole point of the notification."""
    env_str = _peek_jws_environment(signed_jws)
    if env_str not in ("Sandbox", "Production"):
        raise HTTPException(status_code=400, detail="Invalid signed transaction")
    try:
        verifier = _verifier_for(env_str)
    except FileNotFoundError:
        raise HTTPException(status_code=503, detail="Apple verification is not configured yet")
    try:
        txn = verifier.verify_and_decode_signed_transaction(signed_jws)
    except (VerificationException, Exception):
        raise HTTPException(status_code=400, detail="Invalid signed transaction")
    if txn.productId != PRODUCT_ID:
        raise HTTPException(status_code=400, detail="Transaction is for a different product")
    raw_type = getattr(txn, "rawType", None)
    if raw_type and raw_type != "Non-Consumable":
        raise HTTPException(status_code=400, detail="Transaction is not a non-consumable purchase")
    if getattr(txn, "revocationDate", None) is not None and not allow_revoked:
        raise HTTPException(status_code=400, detail="Transaction was refunded or revoked")
    return txn, env_str


def _verify_notification(signed_payload: str):
    """Verify an App Store Server Notifications V2 signedPayload JWS
    and return the decoded payload. Rejects (400) a bad signature or
    a payload for a different app / environment."""
    env_str = _peek_jws_environment(signed_payload)
    if env_str not in ("Sandbox", "Production"):
        raise HTTPException(status_code=400, detail="Invalid signed payload")
    try:
        verifier = _verifier_for(env_str)
    except FileNotFoundError:
        raise HTTPException(status_code=503, detail="Apple verification is not configured yet")
    try:
        return verifier.verify_and_decode_notification(signed_payload)
    except (VerificationException, Exception):
        raise HTTPException(status_code=400, detail="Invalid signed payload")


# ---------------------------------------------------------------------------
# Tables (created lazily, same CREATE TABLE IF NOT EXISTS pattern as the
# rest of the backend — no separate migration step).
# ---------------------------------------------------------------------------


def _ensure_tables(conn):
    conn.execute(
        """CREATE TABLE IF NOT EXISTS apple_notifications (
               notification_uuid TEXT PRIMARY KEY,
               notification_type TEXT NOT NULL,
               subtype TEXT,
               environment TEXT,
               bundle_id TEXT,
               transaction_id TEXT,
               original_transaction_id TEXT,
               received_at REAL NOT NULL)"""
    )
    conn.execute(
        """CREATE TABLE IF NOT EXISTS consumption_requests (
               transaction_id TEXT PRIMARY KEY,
               original_transaction_id TEXT,
               parent_id TEXT,
               reason TEXT,
               received_at REAL NOT NULL,
               payload_json TEXT NOT NULL,
               sent_at REAL)"""
    )


def _set_apple_rail(conn, original_transaction_id, unlocked, why):
    """Set the Apple rail for the family that owns this original
    transaction id. Returns True when a family matched. Rail-aware:
    the Stripe rail is never touched here."""
    row = conn.execute(
        "SELECT id FROM parents WHERE apple_original_transaction_id = ?",
        (original_transaction_id,),
    ).fetchone()
    if not row:
        print(f"[apple] {why} with no matching parent (orig={original_transaction_id})")
        return False
    if unlocked:
        conn.execute(
            "UPDATE parents SET unlocked_apple = 1, apple_revoked_at = NULL WHERE id = ?",
            (row["id"],),
        )
    else:
        conn.execute(
            "UPDATE parents SET unlocked_apple = 0, apple_revoked_at = ? WHERE id = ?",
            (time.time(), row["id"]),
        )
    conn.commit()
    print(f"[apple] {why} — Apple rail={'on' if unlocked else 'off'} parent={row['id']}")
    return True


# ---------------------------------------------------------------------------
# Claim: POST /accounts/apple-claim
# ---------------------------------------------------------------------------


class AppleClaimIn(BaseModel):
    signedTransactionInfo: str = Field(..., min_length=10, max_length=20000)


@router.post("/accounts/apple-claim")
def apple_claim(body: AppleClaimIn, request: Request):
    """Claim a StoreKit 2 purchase for the signed-in family. The app
    signs in first, then sends the signedTransactionInfo JWS. Verified
    JWS only — a client-reported "I bought it" is never trusted.
    Idempotent on originalTransactionId; 409 when the purchase already
    belongs to another family."""
    conn = _accounts_db()
    try:
        parent = _parent_from_session(conn, request)
        txn, env_str = _verify_signed_transaction(body.signedTransactionInfo)
        orig = txn.originalTransactionId
        other = conn.execute(
            "SELECT id FROM parents WHERE apple_original_transaction_id = ? AND id != ?",
            (orig, parent["id"]),
        ).fetchone()
        if other:
            raise HTTPException(
                status_code=409, detail="This purchase is already linked to another family"
            )
        mine = conn.execute(
            "SELECT unlocked_apple FROM parents WHERE id = ? AND apple_original_transaction_id = ?",
            (parent["id"], orig),
        ).fetchone()
        # Idempotent re-claim: same parent, same transaction, rail
        # already on -> current state, no double-apply. But a rail
        # that is OFF (revoked earlier by REFUND/REVOKE) is switched
        # back on by a fresh claim — a restore after a refund is a
        # legitimate re-purchase path, not a duplicate.
        if not mine or not mine["unlocked_apple"]:
            conn.execute(
                "UPDATE parents SET unlocked_apple = 1, apple_original_transaction_id = ?, "
                "apple_transaction_id = ?, apple_unlocked_at = ?, apple_environment = ?, "
                "app_account_token = COALESCE(?, app_account_token), apple_revoked_at = NULL "
                "WHERE id = ?",
                (
                    orig,
                    txn.transactionId,
                    time.time(),
                    env_str,
                    getattr(txn, "appAccountToken", None),
                    parent["id"],
                ),
            )
            conn.commit()
            print(f"[apple] claim parent={parent['id']} orig={orig} env={env_str}")
        effective, stripe, apple = _effective_unlocked(
            conn.execute("SELECT * FROM parents WHERE id = ?", (parent["id"],)).fetchone()
        )
        return {
            "unlocked": effective,
            "unlocked_stripe": stripe,
            "unlocked_apple": apple,
            "apple_environment": env_str,
            "apple_original_transaction_id": orig,
        }
    finally:
        conn.close()


# ---------------------------------------------------------------------------
# Consumption data (Send Consumption Information).
# ---------------------------------------------------------------------------


def _consumption_facts(conn, parent_id):
    """The facts Apple asks for, computed from our own data:
    - deliveryStatus: DELIVERED when the Apple rail is up (the unlock
      was delivered and works), else UNDELIVERED_OTHER.
    - sampleContentProvided: True — the free tier (Alphabets + Numbers
      decks, Balloon Pop, 5 quiz questions) is a genuine free sample
      of the product, offered before purchase.
    - consumptionPercentage (milliunits, 0-100000): 100000 when the
      family actually USED premium content — a premium deck completed
      (any deck outside the two free ones) — else 0. A family that
      bought but never touched premium content reads as unconsumed,
      which is the refund-friendly answer.
    No refundPreference: Ghar expresses no preference; Apple decides.
    """
    row = conn.execute(
        "SELECT unlocked_apple FROM parents WHERE id = ?", (parent_id,)
    ).fetchone()
    delivered = bool(row and row["unlocked_apple"])
    used = conn.execute(
        "SELECT 1 FROM deck_rewards dr JOIN children c ON c.id = dr.child_id "
        "WHERE c.parent_id = ? AND dr.deck_id NOT IN ('alphabet', 'numbers') LIMIT 1",
        (parent_id,),
    ).fetchone()
    pct = 100000 if (delivered and used) else 0
    return delivered, pct


def _apple_api_client(environment_str):
    """App Store Server API client, signed with the In-App Purchase
    key (Fly secrets APPLE_IAP_PRIVATE_KEY / APPLE_IAP_KEY_ID /
    APPLE_IAP_ISSUER_ID). Returns None when the key is not configured
    — the caller then logs instead of sending."""
    key = os.environ.get("APPLE_IAP_PRIVATE_KEY", "")
    key_id = os.environ.get("APPLE_IAP_KEY_ID", "")
    issuer_id = os.environ.get("APPLE_IAP_ISSUER_ID", "")
    if not (key and key_id and issuer_id):
        return None
    env = Environment.PRODUCTION if environment_str == "Production" else Environment.SANDBOX
    return AppStoreServerAPIClient(key.encode(), key_id, issuer_id, BUNDLE_ID, env)


def _send_consumption(transaction_id, environment_str, delivered, pct):
    """PUT the 5-field ConsumptionRequest to Apple's Send Consumption
    Information endpoint. customerConsented=True is only ever passed
    here — this function is called only when auto-send is enabled,
    which Som enables only after a consent mechanism exists."""
    client = _apple_api_client(environment_str)
    if client is None:
        return False
    req = ConsumptionRequest(
        customerConsented=True,
        sampleContentProvided=True,
        deliveryStatus=DeliveryStatus.DELIVERED if delivered else DeliveryStatus.UNDELIVERED_OTHER,
        consumptionPercentage=pct,
    )
    try:
        client.send_consumption_information(transaction_id, req)
    except APIException as e:
        print(f"[apple] send_consumption_information failed: {e}")
        return False
    return True


def _handle_consumption_request(conn, txn, env_str, reason):
    """A CONSUMPTION_REQUEST arrived: Apple is deciding a refund and
    wants our side within 12 hours. Record it with the exact payload
    that would be sent. Send it ONLY when APPLE_CONSUMPTION_AUTO_SEND=1
    — Apple's own rule is 'if the customer did not consent, don't
    respond', and Ghar has no consent capture yet."""
    parent = conn.execute(
        "SELECT id FROM parents WHERE apple_original_transaction_id = ?",
        (txn.originalTransactionId,),
    ).fetchone()
    parent_id = parent["id"] if parent else None
    delivered, pct = _consumption_facts(conn, parent_id) if parent_id else (False, 0)
    payload = {
        "customerConsented": False,
        "deliveryStatus": "DELIVERED" if delivered else "UNDELIVERED_OTHER",
        "sampleContentProvided": True,
        "consumptionPercentage": pct,
        "refundPreference": None,
        "note": "log-only: no customer consent captured yet (see apple_pay.py)",
    }
    conn.execute(
        "INSERT OR IGNORE INTO consumption_requests "
        "(transaction_id, original_transaction_id, parent_id, reason, received_at, payload_json, sent_at) "
        "VALUES (?, ?, ?, ?, ?, ?, NULL)",
        (
            txn.transactionId,
            txn.originalTransactionId,
            parent_id,
            reason,
            time.time(),
            json.dumps(payload),
        ),
    )
    conn.commit()
    if os.environ.get("APPLE_CONSUMPTION_AUTO_SEND", "0") != "1":
        print(
            f"[apple] CONSUMPTION_REQUEST logged, not sent (no consent; "
            f"txn={txn.transactionId})"
        )
        return
    if _send_consumption(txn.transactionId, env_str, delivered, pct):
        payload["customerConsented"] = True
        conn.execute(
            "UPDATE consumption_requests SET payload_json = ?, sent_at = ? WHERE transaction_id = ?",
            (json.dumps(payload), time.time(), txn.transactionId),
        )
        conn.commit()
        print(f"[apple] CONSUMPTION_REQUEST sent txn={txn.transactionId}")


# ---------------------------------------------------------------------------
# Notifications: POST /apple/notifications
# ---------------------------------------------------------------------------


class AppleNotificationIn(BaseModel):
    signedPayload: str = Field(..., min_length=10, max_length=20000)


@router.post("/apple/notifications")
def apple_notifications(body: AppleNotificationIn, request: Request):
    """App Store Server Notifications V2 endpoint. No session auth —
    Apple calls this, and the verified signedPayload JWS IS the auth.
    Always answers 200 after a verified payload (Apple retries 5x
    over 72h on anything else); 400 on an unverifiable payload."""
    payload = _verify_notification(body.signedPayload)
    ntype = getattr(payload, "rawNotificationType", None) or str(
        getattr(payload, "notificationType", "")
    )
    subtype = getattr(payload, "rawSubtype", None)
    data = getattr(payload, "data", None)
    txn = None
    if data is not None and getattr(data, "signedTransactionInfo", None):
        # allow_revoked: a REFUND / REFUND_REVERSED notification
        # legitimately carries a revoked transaction.
        txn, _env = _verify_signed_transaction(data.signedTransactionInfo, allow_revoked=True)
    conn = _accounts_db()
    try:
        _ensure_tables(conn)
        conn.execute(
            "INSERT OR IGNORE INTO apple_notifications "
            "(notification_uuid, notification_type, subtype, environment, bundle_id, "
            "transaction_id, original_transaction_id, received_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
            (
                getattr(payload, "notificationUUID", None),
                ntype,
                subtype,
                _peek_jws_environment(body.signedPayload),
                getattr(data, "bundleId", None) if data is not None else None,
                txn.transactionId if txn else None,
                txn.originalTransactionId if txn else None,
                time.time(),
            ),
        )
        conn.commit()
        if txn is None:
            print(f"[apple] {ntype} with no transaction — logged, no action")
            return {"received": True}
        if ntype == "REFUND":
            _set_apple_rail(conn, txn.originalTransactionId, False, "REFUND")
        elif ntype == "REVOKE":
            _set_apple_rail(conn, txn.originalTransactionId, False, "REVOKE")
        elif ntype == "REFUND_REVERSED":
            _set_apple_rail(conn, txn.originalTransactionId, True, "REFUND_REVERSED")
        elif ntype == "CONSUMPTION_REQUEST":
            _handle_consumption_request(
                conn, txn, _peek_jws_environment(body.signedPayload), subtype
            )
        else:
            # REFUND_DECLINED, subscription lifecycle types, anything
            # else: logged above, no action (one-time purchase).
            print(f"[apple] {ntype} — logged, no action")
        return {"received": True}
    finally:
        conn.close()
