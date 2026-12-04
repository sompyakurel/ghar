#!/bin/sh
# Ghar usage snapshot — a read-only report from the live database
# (accounts, sign-ins, $7.99 unlocks + revenue, last 7 days of learning
# activity, Bhunte usage, leaderboard size; aggregates only).
#
# Run from anywhere:   sh ~/Desktop/Ghar/backend/snapshot.sh
# The raw command it wraps:
#   fly ssh console -C "/app/.venv/bin/python /app/app/usage_snapshot.py"
cd "$(dirname "$0")" || exit 1
curl -s https://backend-patient-wave-3724.fly.dev/health && echo && fly ssh console -C "/app/.venv/bin/python /app/app/usage_snapshot.py"
