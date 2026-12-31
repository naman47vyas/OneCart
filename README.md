# OneCart

The backend of a marketplace. A customer orders from several independent shops in one checkout and pays once. Each shop accepts or rejects its own part, and one driver collects everything and makes one delivery. Backend only, with payments in Stripe test mode.

## How it is built

- **Postgres on Supabase** holds all state in 24 tables. Every change goes through an SQL function; clients can only read tables, limited by row level security.
- **A small Go service** does what needs Stripe or a clock: the pay endpoint, the webhook, and a timer for deadlines, captures and refunds.
- **Hold, then capture once.** The full amount is held at checkout. Only the value handed over to the driver is taken, after every shop's part is settled.
- **Events and the ledger are append-only.** Corrections are new rows, and every ledger movement sums to zero.
- **Money is in integer cents**, in USD.

The reasons are in [DECISIONS.md](DECISIONS.md).

## Run it

You need Docker with Compose, and nothing else.

```sh
git clone https://github.com/naman47vyas/OneCart.git
cd OneCart
cp .env.example .env
```

In `.env`, set `STRIPE_SECRET_KEY` to a [Stripe test mode secret key](https://dashboard.stripe.com/test/apikeys). Without a Stripe account, set `DEMO_FAKE_STRIPE=1` instead: a small stand-in then answers in place of Stripe.

```sh
docker compose up --build
```

In a second terminal:

```sh
scripts/demo.sh
```

It places an order from three shops ($5, $3 and $2), has the third one reject its part, delivers the rest, and ends with:

```
Customer paid:     $8.00
Shop A is owed:    $5.00
Shop B is owed:    $3.00
Shop C is owed:    $0.00
Platform loss:     $0.00
Ledger balance:    $0.00
```

It exits with an error if any figure is wrong. Each run is a new order. `docker compose down -v` stops everything and deletes the data. If a port is taken, change it in `.env`.

| What | Where |
| :--- | :--- |
| Logins | `http://localhost:54321/auth/v1` |
| Tables and functions | `http://localhost:54321/rest/v1` |
| Pay endpoint and webhook | `http://localhost:8080` |
| Postgres | `postgresql://postgres:postgres@127.0.0.1:54322/postgres` |

## Test logins

| Role | Emails |
| :--- | :--- |
| Customers | `customer1@onecart.test`, `customer2@onecart.test` |
| Shops | `shop-a@onecart.test`, `shop-b@onecart.test`, `shop-c@onecart.test` |
| Drivers | `driver1@onecart.test`, `driver2@onecart.test` |

All seven share one password, made on the first start and not stored in the repository. To see it:

```sh
docker compose logs seed
```

To choose it yourself, set `SEED_PASSWORD` in `.env`. The keys and passwords in `docker-compose.yml` are made up for local use and protect nothing.

## Tests

740 SQL tests and 60 Go tests, as of 2026-12-31. They need the stack from above to be running. The SQL tests roll back everything they do:

```sh
for f in supabase/tests/*.sql; do docker compose exec -T db psql -U postgres -tAq < "$f"; done | grep -E '^not ok|^# ' || echo "all passed"
```

The Go tests need Go 1.26 and a C compiler. `internal/racetest` runs simultaneous requests in a temporary database. Without `TEST_DATABASE_URL`, the tests that need a database are skipped.

```sh
cd services/api
TEST_DATABASE_URL=postgresql://postgres:postgres@127.0.0.1:54322/postgres go test -race ./...
```

`TestLive` runs only with a Stripe test key in `STRIPE_SECRET_KEY`, and `TestRealToken` only with a login token.

## The four rules, and how they were checked

| Rule | What enforces it | What proves it |
| :--- | :--- | :--- |
| Nobody pays for something they do not receive | `capture_amount_cents` counts only goods handed over and not lost. A capture of zero is refused, and only one can succeed per payment. A failed delivery or an accepted claim creates a refund. | `capture`, `deliveries`, `claims_and_refunds`, `customer_cancellation` |
| Each shop is owed exactly what it handed over | A handover needs both the shop and the driver, and the smaller quantity counts. Only a handover can change `shop_payable` in the ledger. | `handovers`, `driver_dropout`, `shop_owed`, and `racetest` |
| Everyone sees and changes only what is theirs | Row level security on every table, no client writes to any table, and functions that take the caller from the login token | `rls_negative`, `schema_rules` |
| The customer always knows what is coming, what is not, and what they paid | Each change writes its message in the same transaction. `get_my_order` shows every shop's part, the payment and the refunds. | `customer_order_view`, and the exact messages in the test of each step |

The names are files in `supabase/tests`, except `racetest`, which is in `services/api/internal`.

## Stripe

1. `POST /orders/{id}/pay` with a login token and `{"payment_method_id": "pm_card_visa"}` places the hold.
2. The answer is `authorized`, `declined`, or `requires_action` with a `client_secret` for the bank's challenge (3DS).
3. Once the order is on its way, the timer captures what was handed over. Refunds are sent by the timer too.

`POST /webhooks/stripe` handles `payment_intent.amount_capturable_updated`, `payment_intent.payment_failed`, `payment_intent.canceled`, `refund.updated` and `refund.failed`. To receive them locally, run the [Stripe CLI](https://docs.stripe.com/stripe-cli), put the secret it prints into `.env` as `STRIPE_WEBHOOK_SECRET`, and start the stack again:

```sh
stripe listen --forward-to localhost:8080/webhooks/stripe
```

- **Tested with real Stripe test mode:** placing a hold, partial capture, release and refund, and the demo, with `pm_card_visa`.
- **Not tested with real Stripe:** a webhook delivered by Stripe itself, and a 3DS challenge completed in a browser. Both are covered only by tests with signed events and simulated answers.

## Not finished

- **There is no hosted version.** The backend runs locally with the commands above. Hosting can be arranged on request.
- **Claims have no time window.** A customer can open one at any time after delivery, unless the door code confirmed the receipt.
- **Retries have no growing delay.** A failing capture, refund or release is tried again on every pass of the timer.
- **Some refunds need a person.** One that failed twice, or got no answer from Stripe for 23 hours, is listed by `list_refunds_needing_support()`. Support cannot mark it as settled yet.
- **Blocked handovers have no review process**, for example a shop claiming more than it accepted.
- **Payment holds expire after about 7 days.** If a capture never succeeds before that, the platform bears the loss.

The AI chats are sent separately and are not in this repository.
