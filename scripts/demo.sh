#!/usr/bin/env bash
# One order from three shops: A ($5) and B ($3) accept, C ($2) rejects. Prints what the
# customer paid and what each shop is owed, and fails if any number is off.
#
# WIPES the local Supabase database first. Needs the local stack (supabase start) and a
# Stripe test key:
#   STRIPE_SECRET_KEY=sk_test_... scripts/demo.sh
# Nothing has to reach this machine from outside: the pay endpoint records the hold, and
# the service's timer takes the payment.
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/lib.sh
need curl jq docker go supabase
[[ ${STRIPE_SECRET_KEY:-} == sk_test_* ]] || die "set STRIPE_SECRET_KEY to a Stripe test mode key"

status=$(supabase status -o env 2>/dev/null) || die "Supabase is not running, start it with: supabase start"
setting() { sed -n "s/^$1=\"\{0,1\}\([^\"]*\)\"\{0,1\}\$/\1/p" <<<"$status"; }
export SUPABASE_URL=$(setting API_URL) DATABASE_URL=$(setting DB_URL)
export SUPABASE_SERVICE_ROLE_KEY=$(setting SERVICE_ROLE_KEY)
anon_key=$(setting ANON_KEY)
[ -n "$SUPABASE_URL" ] && [ -n "$anon_key" ] ||
  die "only the database is running, start everything with: supabase stop && supabase start"

port=${DEMO_PORT:-18080}
work=$(mktemp -d)
service=
cleanup() {
  [ -z "$service" ] || { kill "$service" 2>/dev/null && wait "$service" 2>/dev/null; } || true
  rm -r -- "${work:?}"
}
trap cleanup EXIT

wait_for() { # seconds description command...
  local seconds=$1 what=$2; shift 2
  for _ in $(seq $((seconds * 2))); do "$@" >/dev/null 2>&1 && return; sleep 0.5; done
  [ ! -s "$work/service.log" ] || tail -20 "$work/service.log" >&2
  die "timed out waiting for $what"
}

echo "Resetting the local database..."
supabase db reset --local >"$work/reset.log" 2>&1 || { tail -20 "$work/reset.log" >&2; die "reset failed"; }
wait_for 60 "Supabase Auth" curl -sf "$SUPABASE_URL/auth/v1/health" -H "apikey: $anon_key"
# Without a login the API refuses with 401, which shows that it knows the new schema.
api_ready() { [ "$(curl -s -o /dev/null -w '%{http_code}' -X POST -H "apikey: $anon_key" "$SUPABASE_URL/rest/v1/rpc/get_my_shop")" = 401 ]; }
wait_for 60 "the Supabase API" api_ready

export SEED_PASSWORD=${SEED_PASSWORD:-$(head -c 18 /dev/urandom | base64 | tr '+/' 'xy')}
scripts/seed.sh

echo "Starting the service on port $port..."
(cd services/api && go build -o "$work/api" ./cmd/api)
PORT=$port TIMER_INTERVAL=1s STRIPE_WEBHOOK_SECRET=whsec_unused "$work/api" >"$work/service.log" 2>&1 &
service=$!
wait_for 15 "the service" curl -sf "http://127.0.0.1:$port/healthz"

request() { # token url body; prints the answer, fails on an HTTP error
  local answer code
  answer=$(curl -sS -w '\n%{http_code}' "$2" -H "apikey: $anon_key" -H "Authorization: Bearer $1" \
    -H 'Content-Type: application/json' ${3:+-d "$3"})
  code=${answer##*$'\n'}
  [[ $code == 2* ]] || die "$2 answered $code: ${answer%$'\n'*}"
  echo "${answer%$'\n'*}"
}
rpc() { request "$1" "$SUPABASE_URL/rest/v1/rpc/$2" "$3"; }
token() {
  curl -sS "$SUPABASE_URL/auth/v1/token?grant_type=password" -H "apikey: $anon_key" -H 'Content-Type: application/json' \
    -d "$(jq -n --arg e "$1@onecart.test" --arg p "$SEED_PASSWORD" '{email: $e, password: $p}')" |
    jq -er .access_token || die "$1 cannot log in"
}
customer=$(token customer1)
driver=$(token driver1)
declare -A shop slice items
for s in a b c; do shop[$s]=$(token "shop-$s"); done

echo "Customer orders from three shops, \$10 in total..."
order=$(rpc "$customer" place_order '{
  "p_idempotency_key": "demo", "p_delivery_address": "10 Demo Street",
  "p_delivery_latitude": 43.65, "p_delivery_longitude": -79.38,
  "p_items": [{"product_id": "a0000000-0000-4000-8000-000000000002", "quantity": 1},
              {"product_id": "b0000000-0000-4000-8000-000000000002", "quantity": 1},
              {"product_id": "c0000000-0000-4000-8000-000000000002", "quantity": 1}]}' | jq -r .)
paid=$(request "$customer" "http://127.0.0.1:$port/orders/$order/pay" '{"payment_method_id": "pm_card_visa"}')
[ "$(jq -r .status <<<"$paid")" = authorized ] || die "payment not authorized: $paid"

for s in a b c; do
  slice[$s]=$(request "${shop[$s]}" "$SUPABASE_URL/rest/v1/order_slices?select=id&order_id=eq.$order" | jq -er '.[0].id')
  items[$s]=$(request "${shop[$s]}" "$SUPABASE_URL/rest/v1/order_items?select=order_item_id:id,quantity&slice_id=eq.${slice[$s]}")
done
echo "Shop A and shop B accept, shop C rejects..."
for s in a b c; do
  rpc "${shop[$s]}" respond_to_slice "$(jq -n --arg id "${slice[$s]}" --argjson yes "$([ $s = c ] && echo false || echo true)" \
    '{p_slice_id: $id, p_accept: $yes}')" >/dev/null
done

echo "Driver claims the delivery and collects from both shops..."
rpc "$driver" claim_delivery "{\"p_order_id\": \"$order\"}" >/dev/null
for s in a b; do
  handover=$(jq -n --arg id "${slice[$s]}" --argjson items "${items[$s]}" '{p_slice_id: $id, p_items: $items}')
  rpc "${shop[$s]}" mark_shop_handover "$handover" >/dev/null
  rpc "$driver" mark_driver_received "$handover" >/dev/null
done

echo "Waiting for the service to take the payment..."
view() { rpc "$customer" get_my_order "{\"p_order_id\": \"$order\"}"; }
captured() { [ "$(view | jq .payment.captured_cents)" -gt 0 ]; }
wait_for 30 "the payment" captured

owed() {
  run_sql <<<"select coalesce(-sum(l.amount_cents), 0) from public.order_slices s
    left join public.ledger_entries l on l.slice_id = s.id and l.account = 'shop_payable' where s.id = '${slice[$1]}'"
}
total() { run_sql <<<"select coalesce(sum(amount_cents), 0) from public.ledger_entries where order_id = '$order' $1"; }

failed=0
check() { # label cents expected
  printf '%-18s $%d.%02d\n' "$1" $(($2 / 100)) $(($2 % 100))
  [ "$2" = "$3" ] || { echo "  WRONG: expected $3 cents, got $2" >&2; failed=1; }
}
echo
check "Customer paid:" "$(view | jq .payment.captured_cents)" 800
check "Shop A is owed:" "$(owed a)" 500
check "Shop B is owed:" "$(owed b)" 300
check "Shop C is owed:" "$(owed c)" 0
check "Platform loss:" "$(total "and account = 'platform_loss'")" 0
check "Ledger balance:" "$(total "")" 0
exit $failed
