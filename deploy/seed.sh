#!/usr/bin/env bash
# Keeps the password of the test logins in a volume, so it stays the same after a
# restart and the demo can log in.
set -euo pipefail
file=/state/password
if [ -n "${SEED_PASSWORD:-}" ]; then
  echo "$SEED_PASSWORD" >"$file"
elif [ ! -s "$file" ]; then
  head -c 18 /dev/urandom | base64 | tr '+/' 'xy' >"$file"
fi
SEED_PASSWORD=$(cat "$file") exec scripts/seed.sh
