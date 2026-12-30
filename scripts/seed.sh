#!/usr/bin/env bash
# Creates the test logins (2 customers, 3 shops, 2 drivers), the shops and their
# products, and prints the logins. Safe to run again: it then only resets the passwords.
#
# Needs:
#   SUPABASE_URL               the project's API URL
#   SUPABASE_SERVICE_ROLE_KEY  for the admin API; never put it in the repository
#   DATABASE_URL               the project's Postgres URL
# Optional:
#   SEED_PASSWORD              one password for all logins; random if not set
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/lib.sh
need curl jq docker
: "${SUPABASE_URL:?}" "${SUPABASE_SERVICE_ROLE_KEY:?}" "${DATABASE_URL:?}"

password=${SEED_PASSWORD:-$(head -c 18 /dev/urandom | base64 | tr '+/' 'xy')}

admin() { # method path body
  curl -sS -X "$1" "$SUPABASE_URL/auth/v1/admin/$2" \
    -H "apikey: $SUPABASE_SERVICE_ROLE_KEY" -H "Authorization: Bearer $SUPABASE_SERVICE_ROLE_KEY" \
    -H 'Content-Type: application/json' -d "$3"
}

login() { # email; prints the user's ID
  local body id
  body=$(jq -n --arg e "$1" --arg p "$password" '{email: $e, password: $p, email_confirm: true}')
  id=$(admin POST users "$body" | jq -r '.id // empty')
  if [ -z "$id" ]; then
    id=$(run_sql <<<"select id from auth.users where email = '$1'")
    [ -n "$id" ] || die "cannot create $1"
    admin PUT "users/$id" "$body" | jq -e .id >/dev/null || die "cannot reset the password of $1"
  fi
  echo "$id"
}

emails=(customer1 customer2 shop-a shop-b shop-c driver1 driver2)
declare -A id
for name in "${emails[@]}"; do id[$name]=$(login "$name@onecart.test"); done

run_sql <<SQL
insert into public.customers (user_id, display_name) values
  ('${id[customer1]}', 'Customer One'), ('${id[customer2]}', 'Customer Two')
on conflict do nothing;
insert into public.drivers (user_id, display_name) values
  ('${id[driver1]}', 'Dana'), ('${id[driver2]}', 'Eli')
on conflict do nothing;
insert into public.shops (id, name, pickup_address) values
  ('a0000000-0000-4000-8000-000000000001', 'Shop A', '1 Main Street'),
  ('b0000000-0000-4000-8000-000000000001', 'Shop B', '2 Main Street'),
  ('c0000000-0000-4000-8000-000000000001', 'Shop C', '3 Main Street')
on conflict do nothing;
insert into public.shop_members (shop_id, user_id) values
  ('a0000000-0000-4000-8000-000000000001', '${id[shop-a]}'),
  ('b0000000-0000-4000-8000-000000000001', '${id[shop-b]}'),
  ('c0000000-0000-4000-8000-000000000001', '${id[shop-c]}')
on conflict do nothing;
insert into public.products (id, shop_id, name, price_cents) values
  ('a0000000-0000-4000-8000-000000000002', 'a0000000-0000-4000-8000-000000000001', 'Groceries', 500),
  ('b0000000-0000-4000-8000-000000000002', 'b0000000-0000-4000-8000-000000000001', 'Vitamins', 300),
  ('c0000000-0000-4000-8000-000000000002', 'c0000000-0000-4000-8000-000000000001', 'Dog treats', 200)
on conflict do nothing;
SQL

echo "Test logins:"
for name in "${emails[@]}"; do printf '  %-24s %s\n' "$name@onecart.test" "$password"; done
