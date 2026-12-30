#!/usr/bin/env bash
# One order from three shops: A ($5) and B ($3) accept, C ($2) rejects. Prints what the
# customer paid and what each shop is owed, and fails if any number is off. Everyone acts
# through their own login. Runs inside the compose network, see scripts/demo.sh.
set -euo pipefail
source scripts/lib.sh
SEED_PASSWORD=$(cat /state/password)
if [ -n "$STRIPE_API_URL" ]; then
  echo "Using the stand-in for Stripe. No real payment is made, not even in test mode."
elif [[ $STRIPE_SECRET_KEY != sk_test_* || $STRIPE_SECRET_KEY == *replace_me ]]; then
  die "put a Stripe test key into .env as STRIPE_SECRET_KEY, or set DEMO_FAKE_STRIPE=1"
fi

wait_for() { # seconds description command...
  local seconds=$1 what=$2; shift 2
  for _ in $(seq $((seconds * 2))); do "$@" >/dev/null 2>&1 && return; sleep 0.5; done
  die "timed out waiting for $what; see: docker compose logs api"
}

request() { # token url body; prints the answer, fails on an HTTP error
  local answer code
  answer=$(curl -sS -w '\n%{http_code}' "$2" -H "apikey: $ANON_KEY" -H "Authorization: Bearer $1" \
    -H 'Content-Type: application/json' ${3:+-d "$3"})
  code=${answer##*$'\n'}
  [[ $code == 2* ]] || die "$2 answered $code: ${answer%$'\n'*}"
  echo "${answer%$'\n'*}"
}
rpc() { request "$1" "$SUPABASE_URL/rest/v1/rpc/$2" "$3"; }
token() {
  curl -sS "$SUPABASE_URL/auth/v1/token?grant_type=password" -H "apikey: $ANON_KEY" -H 'Content-Type: application/json' \
    -d "$(jq -n --arg e "$1@onecart.test" --arg p "$SEED_PASSWORD" '{email: $e, password: $p}')" |
    jq -er .access_token || die "$1 cannot log in"
}
customer=$(token customer1)
driver=$(token driver1)
declare -A shop slice items
for s in a b c; do shop[$s]=$(token "shop-$s"); done

echo "Customer orders from three shops, \$10 in total..."
order=$(rpc "$customer" place_order '{
  "p_idempotency_key": "demo-'"$(cat /proc/sys/kernel/random/uuid)"'", "p_delivery_address": "10 Demo Street",
  "p_delivery_latitude": 43.65, "p_delivery_longitude": -79.38,
  "p_items": [{"product_id": "a0000000-0000-4000-8000-000000000002", "quantity": 1},
              {"product_id": "b0000000-0000-4000-8000-000000000002", "quantity": 1},
              {"product_id": "c0000000-0000-4000-8000-000000000002", "quantity": 1}]}' | jq -r .)
paid=$(request "$customer" "$API_URL/orders/$order/pay" '{"payment_method_id": "pm_card_visa"}')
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

echo "Driver delivers, with the customer's door code..."
code=$(request "$customer" "$SUPABASE_URL/rest/v1/order_otps?select=code&order_id=eq.$order" | jq -er '.[0].code')
delivered=$(rpc "$driver" record_delivery "$(jq -n --arg o "$order" --arg c "$code" \
  '{p_order_id: $o, p_otp: $c, p_lat: 43.65, p_lng: -79.38, p_photo_url: "https://example.com/door.jpg"}')")
[ "$delivered" = '"delivered"' ] || die "not delivered: $delivered"

# Asked by each shop's own login. A shop that handed nothing over gets no row.
owed() {
  rpc "${shop[$1]}" get_my_shop_owed '{}' | jq --arg o "$order" '[.[] | select(.order_id == $o) | .owed_cents] | add // 0'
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
exit "$failed"
