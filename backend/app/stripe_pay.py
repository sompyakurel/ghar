"""
Ghar Stripe webhook — marks a family account unlocked after payment,
and revokes the unlock if the payment is refunded.

Stripe calls POST /stripe/webhook when things happen to a payment.
The signature is verified on EVERY event with the webhook secret
(STRIPE_WEBHOOK_SECRET Fly secret) — an unverified event is rejected
with 400 and changes nothing.

Event types that act:
  "checkout.session.completed" — reads the parent_id stored in the
  session metadata at checkout creation and sets unlocked=1 on that
  parent, recording the customer / session / payment_intent ids.
  One purchase unlocks the whole family account (all children).
  GUARD (2026-11-17): a completed session whose payment_status is
  "unpaid" is NOT unlocked — that is a delayed payment method (bank
  debit, voucher, pay-later) whose money has not arrived yet. The
  unlock then happens on "checkout.session.async_payment_succeeded"
  when the money actually lands; if it never lands, no unlock.
  Card payments always complete with payment_status "paid".
  "charge.refunded" — a refund of the unlock payment revokes it
  (audit rule: refunds must revoke). The family is matched by the
  charge's payment_intent against the id stored at completion,
  falling back to the customer id.
  "charge.dispute.closed" with status "lost" — a chargeback the
  bank upheld — revokes the same way, matched by payment_intent
  (a dispute carries no customer id). A dispute the seller wins
  ("won") changes nothing.

This module has NO session-token auth by design — Stripe, not the
browser, calls it, and the signature IS the auth. The webhook secret
is never logged and never returned.
"""
import os
import time

import stripe
from fastapi import APIRouter, HTTPException, Request

from .accounts import _db as _accounts_db

router = APIRouter(prefix="/stripe", tags=["stripe"])


def _webhook_secret() -> str:
    # Read at request time (not import time) so the secret can rotate
    # without a restart.
    return os.environ.get("STRIPE_WEBHOOK_SECRET", "")


def _unlock_from_session(obj):
    """Set unlocked=1 on the parent named in the session metadata,
    recording the Stripe ids. No-op for a missing or unknown parent."""
    metadata = obj.get("metadata", {}) or {}
    parent_id = metadata.get("parent_id", "")
    if not parent_id:
        print("[stripe webhook] session with no parent_id in metadata")
        return
    conn = _accounts_db()
    try:
        row = conn.execute(
            "SELECT id, unlocked FROM parents WHERE id = ?", (parent_id,)
        ).fetchone()
        if not row:
            print(f"[stripe webhook] parent not found: {parent_id}")
            return
        conn.execute(
            "UPDATE parents SET unlocked = 1, unlocked_at = ?, "
            "stripe_customer_id = ?, stripe_session_id = ?, "
            "stripe_payment_intent = ?, stripe_revoked_at = NULL WHERE id = ?",
            (time.time(), obj.get("customer", ""), obj.get("id", ""),
             obj.get("payment_intent", ""), parent_id),
        )
        conn.commit()
        print(f"[stripe webhook] unlocked parent={parent_id}")
    finally:
        conn.close()


def _revoke(payment_intent, customer, why):
    """Set unlocked=0 on the family that owns this payment, matched by
    payment_intent, falling back to the customer id when one is given.
    No-op when nothing matches."""
    conn = _accounts_db()
    try:
        row = None
        if payment_intent:
            row = conn.execute(
                "SELECT id FROM parents WHERE stripe_payment_intent = ?",
                (payment_intent,),
            ).fetchone()
        if not row and customer:
            row = conn.execute(
                "SELECT id FROM parents WHERE stripe_customer_id = ?",
                (customer,),
            ).fetchone()
        if row:
            conn.execute(
                "UPDATE parents SET unlocked = 0, stripe_revoked_at = ? WHERE id = ?",
                (time.time(), row["id"]),
            )
            conn.commit()
            print(f"[stripe webhook] {why} — revoked unlock parent={row['id']}")
        else:
            print(f"[stripe webhook] {why} with no matching parent")
    finally:
        conn.close()


@router.post("/webhook")
async def stripe_webhook(request: Request):
    """Stripe webhook. Verifies the signature, then unlocks the family
    on checkout.session.completed and revokes on charge.refunded.
    Returns {"received": true}."""
    webhook_secret = _webhook_secret()
    if not webhook_secret:
        raise HTTPException(status_code=503, detail="Webhook is not configured yet")
    payload = await request.body()
    sig_header = request.headers.get("stripe-signature", "")
    try:
        event = stripe.Webhook.construct_event(payload, sig_header, webhook_secret)
    except ValueError:
        raise HTTPException(status_code=400, detail="Invalid webhook payload")
    except stripe.SignatureVerificationError:
        raise HTTPException(status_code=400, detail="Invalid webhook signature")
    # construct_event returns a Stripe Event object, not a plain dict.
    ev = event.to_dict() if hasattr(event, "to_dict") else dict(event)
    event_type = ev.get("type", "")
    print(f"[stripe webhook] event={event_type}")
    obj = ev.get("data", {}).get("object", {}) or {}
    if event_type in ("checkout.session.completed",
                      "checkout.session.async_payment_succeeded"):
        if obj.get("payment_status") == "unpaid":
            # Delayed payment method: checkout finished but the money
            # has not arrived. No unlock; async_payment_succeeded (or
            # nothing, if the payment fails) settles it later.
            print("[stripe webhook] completed session not yet paid — no unlock")
            return {"received": True}
        _unlock_from_session(obj)
    elif event_type == "charge.refunded":
        _revoke(obj.get("payment_intent", ""), obj.get("customer", ""), "refund")
    elif event_type == "charge.dispute.closed":
        if obj.get("status", "") == "lost":
            _revoke(obj.get("payment_intent", ""), "", "lost dispute")
        else:
            print(f"[stripe webhook] dispute closed ({obj.get('status', '')}) — no change")
    # All other event types are acknowledged and ignored.
    return {"received": True}
