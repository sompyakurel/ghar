"""
Apple purchase-leg tests (Ghar 1.1 Phase 2).

Run:  DB_PATH=/tmp/apple-test.db python test_apple.py

Covers, against the REAL Apple App Store Server Library
(SignedDataVerifier) with a locally generated test certificate chain
(root -> intermediate -> leaf, ES256) standing in for Apple's PKI:
  * POST /accounts/apple-claim: happy path, idempotent re-claim,
    409 when the purchase belongs to another family, 400 on a tampered
    JWS / wrong bundle / wrong product / revoked transaction, 401
    without a session.
  * Rail split: /me returns the effective flag + per-rail breakdown;
    checkout 409 fires on either rail; a Stripe refund revokes ONLY
    the Stripe rail; an Apple REFUND revokes ONLY the Apple rail;
    REFUND_REVERSED reinstates; REVOKE revokes.
  * POST /apple/notifications: verified JWS only (400 on garbage),
    unknown types logged with no action, CONSUMPTION_REQUEST logged
    with computed facts and NOT sent by default (no consent), sent
    with the exact 5-field body when auto-send is on and the key is
    present (client mocked — no real Apple call).
  * blocks: a blocked nickname is hidden from the blocker on
    GET /leaderboard/{code} and visible to everyone else; unblock
    restores it; block requires a session.
  * Migration: a DB without the Apple columns gains them on startup;
    an existing unlocked=1 row keeps working.

Nothing here touches Apple, Stripe, or the network (OCSP off via
APPLE_ONLINE_CHECKS=0; the consumption sender is mocked).
"""
import base64
import datetime
import hashlib
import hmac
import json
import os
import sys
import time
import uuid

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

_db = os.environ.get("DB_PATH", "")
if _db and os.path.exists(_db):
    os.remove(_db)
os.environ["APPLE_ONLINE_CHECKS"] = "0"

from fastapi.testclient import TestClient

from app.main import app
from app import accounts, apple_pay, leaderboard

client = TestClient(app, raise_server_exceptions=False)
fails = []


def check(name, cond):
    print(("PASS " if cond else "FAIL ") + name)
    if not cond:
        fails.append(name)


# ---------------------------------------------------------------------------
# Test certificate chain (stands in for Apple's PKI) + JWS minting.
# ---------------------------------------------------------------------------
from cryptography import x509
from cryptography.x509.oid import NameOID
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec
import jwt  # PyJWT (a dependency of the Apple library)


def _cert(subject_cn, issuer_cn, issuer_key, subject_key, is_ca, path_len):
    now = datetime.datetime.now(datetime.timezone.utc)
    builder = (
        x509.CertificateBuilder()
        .subject_name(x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, subject_cn)]))
        .issuer_name(x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, issuer_cn)]))
        .public_key(subject_key.public_key())
        .serial_number(x509.random_serial_number())
        .not_valid_before(now - datetime.timedelta(days=1))
        .not_valid_after(now + datetime.timedelta(days=365))
        .add_extension(x509.BasicConstraints(ca=is_ca, path_length=path_len), critical=True)
        .add_extension(
            x509.SubjectKeyIdentifier.from_public_key(subject_key.public_key()),
            critical=False,
        )
        .add_extension(
            x509.AuthorityKeyIdentifier.from_issuer_public_key(issuer_key.public_key()),
            critical=False,
        )
    )
    if is_ca:
        builder = builder.add_extension(
            x509.KeyUsage(
                digital_signature=False, content_commitment=False, key_encipherment=False,
                data_encipherment=False, key_agreement=False, key_cert_sign=True,
                crl_sign=True, encipher_only=False, decipher_only=False,
            ),
            critical=True,
        )
    else:
        builder = builder.add_extension(
            x509.KeyUsage(
                digital_signature=True, content_commitment=False, key_encipherment=False,
                data_encipherment=False, key_agreement=False, key_cert_sign=False,
                crl_sign=False, encipher_only=False, decipher_only=False,
            ),
            critical=True,
        )
    # Apple's library requires the leaf to carry OID 1.2.840.113635.100.6.11.1
    # and the intermediate 1.2.840.113635.100.6.2.1 (presence only — the
    # value is not checked). Real Apple certs carry them; test certs must
    # too, or verification fails before the signature is even checked.
    if subject_cn == "Test Leaf":
        builder = builder.add_extension(
            x509.UnrecognizedExtension(
                x509.ObjectIdentifier("1.2.840.113635.100.6.11.1"), b"\x04\x00"),
            critical=False,
        )
    if subject_cn == "Test WWDR CA":
        builder = builder.add_extension(
            x509.UnrecognizedExtension(
                x509.ObjectIdentifier("1.2.840.113635.100.6.2.1"), b"\x04\x00"),
            critical=False,
        )
    return builder.sign(issuer_key, hashes.SHA256())


def _make_chain():
    root_key = ec.generate_private_key(ec.SECP256R1())
    inter_key = ec.generate_private_key(ec.SECP256R1())
    leaf_key = ec.generate_private_key(ec.SECP256R1())
    root = _cert("Test Apple Root CA", "Test Apple Root CA", root_key, root_key, True, 1)
    inter = _cert("Test WWDR CA", "Test Apple Root CA", root_key, inter_key, True, 0)
    leaf = _cert("Test Leaf", "Test WWDR CA", inter_key, leaf_key, False, None)
    root_der = root.public_bytes(serialization.Encoding.DER)
    inter_der = inter.public_bytes(serialization.Encoding.DER)
    leaf_der = leaf.public_bytes(serialization.Encoding.DER)
    return root_der, inter_der, leaf_der, leaf_key


ROOT_DER, INTER_DER, LEAF_DER, LEAF_KEY = _make_chain()
apple_pay._load_root_certificates = lambda: [ROOT_DER]  # test PKI, not Apple's


def _b64(b: bytes) -> str:
    return base64.b64encode(b).decode()


def _sign(payload: dict) -> str:
    x5c = [_b64(LEAF_DER), _b64(INTER_DER), _b64(ROOT_DER)]
    return jwt.encode(payload, LEAF_KEY, algorithm="ES256", headers={"x5c": x5c, "typ": "JWT"})


def _txn(**over):
    now_ms = int(time.time() * 1000)
    p = {
        "transactionId": "2000000123456789",
        "originalTransactionId": "2000000123456789",
        "bundleId": "com.sompyakurel.Ghar",
        "productId": "com.sompyakurel.Ghar.unlock_all",
        "purchaseDate": now_ms,
        "originalPurchaseDate": now_ms,
        "quantity": 1,
        "type": "Non-Consumable",
        "inAppOwnershipType": "PURCHASED",
        "signedDate": now_ms,
        "environment": "Sandbox",
        "appAccountToken": str(uuid.uuid4()),
    }
    p.update(over)
    return p


def _notif(ntype, signed_txn, **over):
    now_ms = int(time.time() * 1000)
    p = {
        "notificationType": ntype,
        "notificationUUID": str(uuid.uuid4()),
        "data": {
            "bundleId": "com.sompyakurel.Ghar",
            "environment": "Sandbox",
            "signedTransactionInfo": signed_txn,
        },
        "version": "2.0",
        "signedDate": now_ms,
    }
    p.update(over)
    return p


# ---------------------------------------------------------------------------
# Helpers: parents, sessions, Stripe webhook signing.
# ---------------------------------------------------------------------------


def make_parent(email):
    conn = accounts._db()
    pid = "p_" + email.split("@")[0]
    conn.execute(
        "INSERT INTO parents (id, email, created_at) VALUES (?, ?, ?)",
        (pid, email, time.time()),
    )
    sess = accounts._session_for_parent(conn, pid)
    conn.commit()
    conn.close()
    return pid, {"Authorization": "Bearer " + sess["session_token"]}


def parent_row(pid):
    conn = accounts._db()
    row = conn.execute("SELECT * FROM parents WHERE id = ?", (pid,)).fetchone()
    conn.close()
    return row


def stripe_sign(payload: bytes, secret: str) -> str:
    t = int(time.time())
    sig = hmac.new(secret.encode(), f"{t}.".encode() + payload, hashlib.sha256).hexdigest()
    return f"t={t},v1={sig}"


WH_SECRET = "whsec_apple_test"
os.environ["STRIPE_WEBHOOK_SECRET"] = WH_SECRET
os.environ.pop("STRIPE_SECRET_KEY", None)


def stripe_webhook(payload_obj):
    body = json.dumps(payload_obj).encode()
    return client.post(
        "/stripe/webhook",
        content=body,
        headers={"stripe-signature": stripe_sign(body, WH_SECRET),
                 "content-type": "application/json"},
    )


# ---------------------------------------------------------------------------
# 1. Claim: happy path, idempotency, 409, 400s, 401.
# ---------------------------------------------------------------------------
pid_a, auth_a = make_parent("apple-a@example.com")
pid_b, auth_b = make_parent("apple-b@example.com")

good_jws = _sign(_txn())
r = client.post("/accounts/apple-claim", json={"signedTransactionInfo": good_jws}, headers=auth_a)
check("claim happy path 200", r.status_code == 200)
check("claim effective unlock true", r.json().get("unlocked") is True)
check("claim apple rail true, stripe false",
      r.json().get("unlocked_apple") is True and r.json().get("unlocked_stripe") is False)
check("claim returns environment + orig id",
      r.json().get("apple_environment") == "Sandbox"
      and r.json().get("apple_original_transaction_id") == "2000000123456789")
row = parent_row(pid_a)
check("DB unlocked_apple=1 + ids stored",
      row["unlocked_apple"] == 1 and row["apple_original_transaction_id"] == "2000000123456789"
      and row["apple_transaction_id"] == "2000000123456789"
      and row["apple_environment"] == "Sandbox" and row["app_account_token"])
check("DB Stripe rail untouched (unlocked=0)", row["unlocked"] == 0)

r = client.post("/accounts/apple-claim", json={"signedTransactionInfo": good_jws}, headers=auth_a)
check("re-claim same JWS is idempotent 200", r.status_code == 200 and r.json().get("unlocked") is True)

r = client.post("/accounts/apple-claim", json={"signedTransactionInfo": good_jws}, headers=auth_b)
check("same purchase claimed by another family -> 409", r.status_code == 409)
check("other family still locked", parent_row(pid_b)["unlocked_apple"] == 0)

r = client.post("/accounts/apple-claim", json={"signedTransactionInfo": good_jws})
check("claim without session -> 401", r.status_code == 401)

tampered = good_jws[:-6] + ("AAAAAA" if good_jws[-6:] != "AAAAAA" else "BBBBBB")
r = client.post("/accounts/apple-claim", json={"signedTransactionInfo": tampered}, headers=auth_b)
check("tampered JWS -> 400, nothing unlocked",
      r.status_code == 400 and parent_row(pid_b)["unlocked_apple"] == 0)

r = client.post("/accounts/apple-claim",
                json={"signedTransactionInfo": _sign(_txn(bundleId="com.evil.Other"))},
                headers=auth_b)
check("wrong bundle id -> 400", r.status_code == 400)
r = client.post("/accounts/apple-claim",
                json={"signedTransactionInfo": _sign(_txn(productId="com.sompyakurel.Ghar.other"))},
                headers=auth_b)
check("wrong product id -> 400", r.status_code == 400)
r = client.post("/accounts/apple-claim",
                json={"signedTransactionInfo": _sign(_txn(revocationDate=int(time.time() * 1000)))},
                headers=auth_b)
check("revoked transaction cannot claim -> 400",
      r.status_code == 400 and parent_row(pid_b)["unlocked_apple"] == 0)
r = client.post("/accounts/apple-claim", json={"signedTransactionInfo": "not-a-valid-jws-token"}, headers=auth_b)
check("garbage JWS -> 400", r.status_code == 400)

# ---------------------------------------------------------------------------
# 2. /me breakdown + checkout 409 on either rail.
# ---------------------------------------------------------------------------
r = client.get("/accounts/me", headers=auth_a)
check("/me effective + per-rail breakdown",
      r.json().get("unlocked") is True and r.json().get("unlocked_apple") is True
      and r.json().get("unlocked_stripe") is False
      and r.json().get("apple_unlocked_at") is not None)
r = client.get("/accounts/me/overview", headers=auth_a)
check("/me/overview carries the breakdown",
      r.json().get("unlocked") is True and r.json().get("unlocked_apple") is True)

os.environ["STRIPE_SECRET_KEY"] = "sk_test_dummy"
r = client.post("/accounts/checkout", headers=auth_a)
check("checkout 409 when Apple rail is unlocked", r.status_code == 409)
os.environ.pop("STRIPE_SECRET_KEY", None)

# ---------------------------------------------------------------------------
# 3. Notifications: REFUND / REFUND_REVERSED / REVOKE, rail-aware.
#    pid_a now holds BOTH rails: give it the Stripe rail via the webhook.
# ---------------------------------------------------------------------------
r = stripe_webhook({
    "type": "checkout.session.completed",
    "data": {"object": {"id": "cs_test_apple", "customer": "cus_apple",
                        "payment_intent": "pi_apple1", "payment_status": "paid",
                        "metadata": {"parent_id": pid_a}}},
})
check("stripe unlock via webhook (both rails now)", r.status_code == 200
      and parent_row(pid_a)["unlocked"] == 1 and parent_row(pid_a)["unlocked_apple"] == 1)

refund_jws = _sign(_txn(revocationDate=int(time.time() * 1000)))
r = client.post("/apple/notifications",
                json={"signedPayload": _sign(_notif("REFUND", refund_jws))})
check("ASN REFUND 200", r.status_code == 200)
row = parent_row(pid_a)
check("REFUND revokes Apple rail only (Stripe rail + effective stay on)",
      row["unlocked_apple"] == 0 and row["unlocked"] == 1
      and bool(row["unlocked"] or row["unlocked_apple"]) is True
      and row["apple_revoked_at"] is not None)
r = client.get("/accounts/me", headers=auth_a)
check("still effectively unlocked via Stripe after Apple refund",
      r.json().get("unlocked") is True and r.json().get("unlocked_apple") is False)

r = client.post("/apple/notifications",
                json={"signedPayload": _sign(_notif("REFUND_REVERSED", refund_jws))})
check("ASN REFUND_REVERSED 200", r.status_code == 200)
check("REFUND_REVERSED reinstates the Apple rail",
      parent_row(pid_a)["unlocked_apple"] == 1
      and parent_row(pid_a)["apple_revoked_at"] is None)

r = client.post("/apple/notifications",
                json={"signedPayload": _sign(_notif("REVOKE", refund_jws))})
check("ASN REVOKE 200", r.status_code == 200)
check("REVOKE revokes the Apple rail, Stripe untouched",
      parent_row(pid_a)["unlocked_apple"] == 0 and parent_row(pid_a)["unlocked"] == 1)

# Stripe refund now: only the Stripe rail goes, Apple rail stays off too
# (already off) — re-claim first so the Apple rail is back on, then refund.
r = client.post("/accounts/apple-claim", json={"signedTransactionInfo": good_jws}, headers=auth_a)
check("re-claim after REVOKE restores Apple rail", r.status_code == 200
      and parent_row(pid_a)["unlocked_apple"] == 1)
r = stripe_webhook({
    "type": "charge.refunded",
    "data": {"object": {"payment_intent": "pi_apple1", "customer": "cus_apple"}},
})
check("stripe refund webhook 200", r.status_code == 200)
row = parent_row(pid_a)
check("Stripe refund revokes Stripe rail only (Apple rail stays on)",
      row["unlocked"] == 0 and row["unlocked_apple"] == 1
      and row["stripe_revoked_at"] is not None)
r = client.get("/accounts/me", headers=auth_a)
check("effectively unlocked via Apple after Stripe refund",
      r.json().get("unlocked") is True and r.json().get("unlocked_stripe") is False)

# Unknown + declined types: 200, logged, no action.
r = client.post("/apple/notifications",
                json={"signedPayload": _sign(_notif("REFUND_DECLINED", good_jws))})
check("ASN REFUND_DECLINED 200, no change", r.status_code == 200
      and parent_row(pid_a)["unlocked_apple"] == 1)
r = client.post("/apple/notifications",
                json={"signedPayload": _sign(_notif("DID_RENEW", good_jws))})
check("ASN subscription type 200, logged, ignored", r.status_code == 200)
r = client.post("/apple/notifications", json={"signedPayload": "garbage-payload"})
check("ASN garbage payload -> 400", r.status_code == 400)
conn = accounts._db()
n = conn.execute("SELECT COUNT(*) AS n FROM apple_notifications").fetchone()["n"]
conn.close()
check("apple_notifications log has all verified notifications", n >= 5)

# ---------------------------------------------------------------------------
# 4. CONSUMPTION_REQUEST: logged with facts, NOT sent by default.
# ---------------------------------------------------------------------------
os.environ.pop("APPLE_CONSUMPTION_AUTO_SEND", None)
r = client.post("/apple/notifications",
                json={"signedPayload": _sign(_notif("CONSUMPTION_REQUEST", good_jws,
                                                    subtype="UNINTENDED_PURCHASE"))})
check("CONSUMPTION_REQUEST 200", r.status_code == 200)
conn = accounts._db()
crow = conn.execute(
    "SELECT * FROM consumption_requests WHERE transaction_id = ?",
    ("2000000123456789",)).fetchone()
conn.close()
check("consumption request logged, sent_at NULL (log-only default)",
      crow is not None and crow["sent_at"] is None)
facts = json.loads(crow["payload_json"])
check("consumption facts: sample True, not consumed (no premium deck yet)",
      facts["sampleContentProvided"] is True and facts["consumptionPercentage"] == 0
      and facts["deliveryStatus"] == "DELIVERED" and facts["customerConsented"] is False)

# Premium use -> 100000: give pid_a's child a premium deck reward.
conn = accounts._db()
conn.execute("INSERT INTO children (id, parent_id, name, xp, quiz_free_used, created_at) "
             "VALUES (?, ?, ?, 0, 0, ?)", ("c_apple1", pid_a, "Rej", time.time()))
conn.execute("INSERT INTO deck_rewards (child_id, deck_id, awarded_at) VALUES (?, ?, ?)",
             ("c_apple1", "animals", time.time()))
conn.commit()
conn.close()
# A second CONSUMPTION_REQUEST for a NEW transaction id (fresh JWS) picks
# up the premium-use fact; the first row stays as the log-only record.
good_jws2 = _sign(_txn(transactionId="2000000123456790",
                       originalTransactionId="2000000123456789"))
r = client.post("/apple/notifications",
                json={"signedPayload": _sign(_notif("CONSUMPTION_REQUEST", good_jws2))})
check("second CONSUMPTION_REQUEST 200", r.status_code == 200)
conn = accounts._db()
crow2 = conn.execute(
    "SELECT * FROM consumption_requests WHERE transaction_id = ?",
    ("2000000123456790",)).fetchone()
conn.close()
check("consumption 100000 once a premium deck is completed",
      crow2 is not None and json.loads(crow2["payload_json"])["consumptionPercentage"] == 100000)

# Auto-send ON with a mocked client: the exact 5-field body goes out.
sent = {}
real_client_fn = apple_pay._apple_api_client


class _FakeClient:
    def send_consumption_information(self, transaction_id, req):
        sent["transaction_id"] = transaction_id
        sent["req"] = req


apple_pay._apple_api_client = lambda env: _FakeClient()
os.environ["APPLE_CONSUMPTION_AUTO_SEND"] = "1"
good_jws3 = _sign(_txn(transactionId="2000000123456791",
                       originalTransactionId="2000000123456789"))
r = client.post("/apple/notifications",
                json={"signedPayload": _sign(_notif("CONSUMPTION_REQUEST", good_jws3))})
check("auto-send CONSUMPTION_REQUEST 200", r.status_code == 200)
conn = accounts._db()
crow3 = conn.execute(
    "SELECT * FROM consumption_requests WHERE transaction_id = ?",
    ("2000000123456791",)).fetchone()
conn.close()
check("auto-send marks sent_at + customerConsented True in the log",
      crow3 is not None and crow3["sent_at"] is not None
      and json.loads(crow3["payload_json"])["customerConsented"] is True)
check("sender got the exact 5-field body",
      sent.get("transaction_id") == "2000000123456791"
      and sent["req"].customerConsented is True
      and sent["req"].sampleContentProvided is True
      and str(sent["req"].deliveryStatus) == "DeliveryStatus.DELIVERED"
      and sent["req"].consumptionPercentage == 100000)
apple_pay._apple_api_client = real_client_fn
os.environ.pop("APPLE_CONSUMPTION_AUTO_SEND", None)

# ---------------------------------------------------------------------------
# 5. blocks: hidden from the blocker, visible to everyone else.
# ---------------------------------------------------------------------------
conn = leaderboard._db()
conn.execute("INSERT INTO groups (code, name, created_at) VALUES (?, ?, ?)",
             ("TIGER-99", "Test", time.time()))
for nick, xp in (("rej", 100), ("tej", 50)):
    conn.execute("INSERT INTO scores (group_code, nickname, xp, quiz_streak_best, "
                 "quiz_correct_total, missions_done, updated_at) VALUES (?, ?, ?, 0, 0, 0, ?)",
                 ("TIGER-99", nick, xp, time.time()))
conn.commit()
conn.close()

r = client.post("/leaderboard/TIGER-99/block", json={"nickname": "tej"}, headers=auth_a)
check("block a nickname 200", r.status_code == 200)
r = client.get("/leaderboard/TIGER-99", headers=auth_a)
check("blocker no longer sees the blocked nickname",
      r.status_code == 200 and [p["nickname"] for p in r.json()["players"]] == ["rej"])
r = client.get("/leaderboard/TIGER-99", headers=auth_b)
check("everyone else still sees both players",
      [p["nickname"] for p in r.json()["players"]] == ["rej", "tej"])
r = client.get("/leaderboard/TIGER-99")
check("anonymous view still sees both players",
      [p["nickname"] for p in r.json()["players"]] == ["rej", "tej"])
r = client.post("/leaderboard/TIGER-99/block", json={"nickname": "tej"})
check("block without a session -> 401", r.status_code == 401)
r = client.request("DELETE", "/leaderboard/TIGER-99/block",
                   params={"nickname": "tej"}, headers=auth_a)
check("unblock 200", r.status_code == 200)
r = client.get("/leaderboard/TIGER-99", headers=auth_a)
check("unblocked nickname visible again",
      [p["nickname"] for p in r.json()["players"]] == ["rej", "tej"])

# ---------------------------------------------------------------------------
# 6. Migration: a DB without the Apple columns gains them on startup;
#    an existing Stripe-unlocked row keeps working.
# ---------------------------------------------------------------------------
conn = accounts._db()
conn.execute("ALTER TABLE parents DROP COLUMN unlocked_apple")
conn.execute("ALTER TABLE parents DROP COLUMN apple_original_transaction_id")
conn.execute("ALTER TABLE parents DROP COLUMN apple_transaction_id")
conn.execute("ALTER TABLE parents DROP COLUMN apple_unlocked_at")
conn.execute("ALTER TABLE parents DROP COLUMN apple_environment")
conn.execute("ALTER TABLE parents DROP COLUMN app_account_token")
conn.execute("ALTER TABLE parents DROP COLUMN apple_revoked_at")
conn.execute("ALTER TABLE parents DROP COLUMN stripe_revoked_at")
conn.commit()
conn.close()
# _db() runs migrations only once per process (_SCHEMA_READY); a restart
# clears the flag, so simulate one here before the "startup" call.
accounts._SCHEMA_READY = False
conn = accounts._db()  # startup migration runs here
cols = [r["name"] for r in conn.execute("PRAGMA table_info(parents)").fetchall()]
conn.close()
check("migration re-adds all Apple columns on startup",
      all(c in cols for c in ("unlocked_apple", "apple_original_transaction_id",
                              "apple_transaction_id", "apple_unlocked_at",
                              "apple_environment", "app_account_token",
                              "apple_revoked_at", "stripe_revoked_at")))
# The DROP wiped pid_a's Apple data; re-claim to restore it, then check
# the old Stripe-unlocked row still reads as effectively unlocked.
r = client.post("/accounts/apple-claim", json={"signedTransactionInfo": good_jws}, headers=auth_a)
check("re-claim after column drop restores the Apple rail", r.status_code == 200)
pid_c, auth_c = make_parent("apple-c@example.com")
conn = accounts._db()
conn.execute("UPDATE parents SET unlocked = 1, unlocked_at = ? WHERE id = ?",
             (time.time(), pid_c))
conn.commit()
conn.close()
r = client.get("/accounts/me", headers=auth_c)
check("pre-Apple Stripe-unlocked row still effectively unlocked",
      r.json().get("unlocked") is True and r.json().get("unlocked_stripe") is True
      and r.json().get("unlocked_apple") is False)

print()
if fails:
    print(f"{len(fails)} FAILURES: {fails}")
    sys.exit(1)
print("ALL APPLE-LEG CHECKS PASSED")
