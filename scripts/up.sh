#!/usr/bin/env bash
# Starts the stack in the background, waits until it is ready and prints the test logins.
set -euo pipefail
cd "$(dirname "$0")/.."
docker compose up --build --detach --wait api
docker compose logs --no-log-prefix seed | tail -8
