#!/usr/bin/env bash
# Places an order from three shops, has one reject its part, and prints what the customer
# paid and what each shop is owed. Starts the stack if it is not running. Needs Docker and
# a .env, see README.md. Can be repeated: each run is a new order.
set -euo pipefail
cd "$(dirname "$0")/.."
exec docker compose run --rm --build demo
