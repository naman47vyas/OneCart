package httpapi

import (
	"context"
	"errors"
	"fmt"
	"net/http/httptest"
	"os"
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"
	"github.com/stripe/stripe-go/v87"
	"github.com/stripe/stripe-go/v87/webhook"

	"github.com/naman47vyas/OneCart/services/api/internal/stripeapi"
)

const testSecret = "whsec_test"

// trackedDB is one outer transaction, rolled back after the test, so nothing is
// left in the database. It also knows whether the handler has a transaction open.
type trackedDB struct {
	pgx.Tx
	open bool
}

func (d *trackedDB) Begin(ctx context.Context) (pgx.Tx, error) {
	tx, err := d.Tx.Begin(ctx)
	d.open = err == nil
	return &trackedTx{tx, d}, err
}

type trackedTx struct {
	pgx.Tx
	db *trackedDB
}

func (t *trackedTx) Commit(ctx context.Context) error   { t.db.open = false; return t.Tx.Commit(ctx) }
func (t *trackedTx) Rollback(ctx context.Context) error { t.db.open = false; return t.Tx.Rollback(ctx) }

type fakeStripe struct {
	t           *testing.T
	db          *trackedDB
	state       paymentState
	retrieveErr error
	cancelErr   error
	cancelKeys  []string
	calls       []string // creates and confirms, in order
	confirm     func(pm, key string) (status, secret string, err error)
}

func (f *fakeStripe) CreatePaymentIntent(_ context.Context, cents int64, currency string, _ uuid.UUID, key string) (string, error) {
	f.calls = append(f.calls, fmt.Sprintf("create %d %s %s", cents, currency, key))
	return "pi_new", nil
}

func (f *fakeStripe) ConfirmPaymentIntent(_ context.Context, piID, pm, key string) (string, string, error) {
	f.calls = append(f.calls, fmt.Sprintf("confirm %s %s %s", piID, pm, key))
	return f.confirm(pm, key)
}

func (f *fakeStripe) RetrievePaymentIntent(context.Context, string) (string, int64, time.Time, error) {
	if f.db.open {
		f.t.Error("Stripe was read inside a transaction")
	}
	return f.state.status, f.state.capturableCents, f.state.captureBefore, f.retrieveErr
}

func (f *fakeStripe) CancelPaymentIntent(_ context.Context, _, key string) error {
	if f.db.open {
		f.t.Error("Stripe was asked to cancel inside a transaction")
	}
	f.cancelKeys = append(f.cancelKeys, key)
	return f.cancelErr
}

// fixture is one $10 order with PaymentIntent pi_test and an open first attempt.
type fixture struct {
	t       *testing.T
	db      *trackedDB
	stripe  *fakeStripe
	server  *Server
	orderID string
	userID  string
}

func newFixture(t *testing.T) *fixture {
	url := os.Getenv("TEST_DATABASE_URL")
	if url == "" {
		t.Skip("TEST_DATABASE_URL is not set")
	}
	ctx := context.Background()
	conn, err := pgx.Connect(ctx, url)
	if err != nil {
		t.Fatal(err)
	}
	tx, err := conn.Begin(ctx)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { tx.Rollback(ctx); conn.Close(ctx) })

	db := &trackedDB{Tx: tx}
	stripe := &fakeStripe{t: t, db: db, state: paymentState{"requires_capture", 1000, time.Unix(1900000000, 0)}}
	f := &fixture{t: t, db: db, stripe: stripe, server: &Server{db: db, stripe: stripe, webhookSecret: testSecret}}

	user, shop, product := uuid.NewString(), uuid.NewString(), uuid.NewString()
	f.userID = user
	f.exec("insert into auth.users (id, email) values ($1, $2)", user, user+"@test.local")
	f.exec("insert into customers (user_id, display_name) values ($1, 'A')", user)
	f.exec("insert into shops (id, name, pickup_address) values ($1, 'S', 'x')", shop)
	f.exec("insert into products (id, shop_id, name, price_cents) values ($1, $2, 'P', 500)", product, shop)
	f.exec("select set_config('request.jwt.claims', $1, true)", fmt.Sprintf(`{"sub":%q}`, user))
	f.orderID = f.str("select place_order('k', 'home', 1, 1, $1)::text", fmt.Sprintf(`[{"product_id":%q,"quantity":2}]`, product))
	f.exec("select save_payment_intent(payment_id, 'pi_test') from start_authorization($1, $2)", f.orderID, user)
	return f
}

func (f *fixture) exec(sql string, args ...any) {
	f.t.Helper()
	if _, err := f.db.Exec(context.Background(), sql, args...); err != nil {
		f.t.Fatal(err)
	}
}

func (f *fixture) str(sql string, args ...any) (s string) {
	f.t.Helper()
	if err := f.db.QueryRow(context.Background(), sql, args...).Scan(&s); err != nil {
		f.t.Fatal(err)
	}
	return s
}

func (f *fixture) want(what, sql, want string) {
	f.t.Helper()
	if got := f.str(sql); got != want {
		f.t.Errorf("%s: got %q, want %q", what, got, want)
	}
}

func (f *fixture) wantOrder(want string) {
	f.t.Helper()
	f.want("order", "select status from orders where id = '"+f.orderID+"'", want)
}

func (f *fixture) wantStored(eventID, want string) {
	f.t.Helper()
	f.want("stored events", "select count(*)::text from stripe_events where stripe_event_id = '"+eventID+"'", want)
}

// send delivers a signed event. key is the Stripe request's idempotency key.
func (f *fixture) send(eventID, eventType, piID, key string, wantCode int) {
	f.t.Helper()
	body := fmt.Sprintf(`{"id":%q,"object":"event","api_version":"2020-08-27","created":1790000000,"type":%q,
		"request":{"id":"req_1","idempotency_key":%q},
		"data":{"object":{"id":%q,"object":"payment_intent","metadata":{"order_id":%q},
		"last_payment_error":{"code":"card_declined","message":"Your card was declined."}}}}`,
		eventID, eventType, key, piID, f.orderID)
	signed := webhook.GenerateTestSignedPayload(&webhook.UnsignedPayload{Payload: []byte(body), Secret: testSecret})
	f.deliver(body, signed.Header, wantCode)
}

func (f *fixture) deliver(body, signature string, wantCode int) {
	f.t.Helper()
	req := httptest.NewRequest("POST", "/webhooks/stripe", strings.NewReader(body))
	req.Header.Set("Stripe-Signature", signature)
	rec := httptest.NewRecorder()
	f.server.Routes().ServeHTTP(rec, req)
	if rec.Code != wantCode {
		f.t.Fatalf("got HTTP %d, want %d", rec.Code, wantCode)
	}
}

const hold = "payment_intent.amount_capturable_updated"
const failed = "payment_intent.payment_failed"

const attempts = `select string_agg(event_type, ',' order by a.id) from payment_attempts a
	join payments p on p.id = a.payment_id where p.stripe_payment_intent_id = 'pi_test' and a.action = 'authorize'`

const cancelAttempts = `select string_agg(event_type, ',' order by a.id) from payment_attempts a
	join payments p on p.id = a.payment_id where p.stripe_payment_intent_id = 'pi_test' and a.action = 'cancel'`

func TestWebhookRefusesBadSignature(t *testing.T) {
	f := newFixture(t)
	body := `{"id":"evt_1","type":"payment_intent.canceled","data":{"object":{"id":"pi_test"}}}`
	signed := webhook.GenerateTestSignedPayload(&webhook.UnsignedPayload{Payload: []byte(body), Secret: "whsec_other"})
	f.deliver(body, signed.Header, 400)
	f.deliver(body, "", 400)
	signed = webhook.GenerateTestSignedPayload(&webhook.UnsignedPayload{Payload: []byte(body), Secret: testSecret})
	f.deliver(body+" ", signed.Header, 400) // one byte changed after signing
	f.wantStored("evt_1", "0")
}

func TestWebhookOpensOrderOnce(t *testing.T) {
	f := newFixture(t)
	f.send("evt_1", hold, "pi_test", "", 200)
	f.wantOrder("open")
	f.want("hold expiry", "select extract(epoch from capture_deadline)::bigint::text from payments where stripe_payment_intent_id = 'pi_test'", "1900000000")

	f.send("evt_1", hold, "pi_test", "", 200) // the same event again
	f.wantStored("evt_1", "1")
	f.send("evt_2", hold, "pi_test", "", 200) // another event: already_recorded
	f.wantStored("evt_2", "1")
	f.want("attempts", attempts, "started,succeeded")
	if len(f.stripe.cancelKeys) != 0 {
		t.Error("a good hold was cancelled")
	}
}

func TestWebhookReleasesLateHold(t *testing.T) {
	f := newFixture(t)
	f.exec("update orders set payment_deadline = now() - interval '1 second' where id = $1", f.orderID)
	f.send("evt_1", hold, "pi_test", "", 200)
	f.wantStored("evt_1", "1")
	f.wantOrder("awaiting_payment")
	f.want("payment", "select status from payments where stripe_payment_intent_id = 'pi_test'", "canceled")
	if got, want := strings.Join(f.stripe.cancelKeys, " "), "order-"+f.orderID+"-cancel-1"; got != want {
		t.Errorf("cancel keys: got %q, want %q", got, want)
	}
	f.want("cancel attempts", cancelAttempts, "started,succeeded")

	f.send("evt_2", hold, "pi_test", "", 200) // nothing left to cancel
	if len(f.stripe.cancelKeys) != 1 {
		t.Error("a released hold was cancelled again")
	}
}

// The payment can be canceled between the commit and releaseHold, for example by
// Stripe's own webhook. start_cancellation then returns null.
func TestReleaseHoldSkipsStripeWhenAlreadyCanceled(t *testing.T) {
	f := newFixture(t)
	f.exec("select record_payment_canceled('pi_test')")
	f.server.releaseHold(context.Background(), stripeapi.Event{ID: "evt_1", ObjectID: "pi_test"})
	if len(f.stripe.cancelKeys) != 0 {
		t.Errorf("Stripe was called with keys %q", f.stripe.cancelKeys)
	}
	f.want("cancel attempts", "select count(*)::text from payment_attempts where action = 'cancel' and idempotency_key like 'order-"+f.orderID+"-%'", "0")
}

// After a failed release the next try must not be answered from Stripe's saved
// copy of the failure. Without an answer it must reuse the key.
func TestWebhookReleaseRetryKeys(t *testing.T) {
	tests := []struct {
		name         string
		err          error
		wantKey      string
		wantAttempts string
	}{
		{"Stripe refused", &stripe.Error{HTTPStatusCode: 400, Code: "resource_missing"}, "cancel-2", "started,failed,started,succeeded"},
		{"Stripe server error", &stripe.Error{HTTPStatusCode: 500, Type: "api_error"}, "cancel-2", "started,failed,started,succeeded"},
		{"no answer", context.DeadlineExceeded, "cancel-1", "started,succeeded"},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			f := newFixture(t)
			f.exec("update orders set payment_deadline = now() - interval '1 second' where id = $1", f.orderID)
			f.stripe.cancelErr = fmt.Errorf("cancel: %w", tt.err)
			f.send("evt_1", hold, "pi_test", "", 200)
			f.stripe.cancelErr = nil
			f.send("evt_2", hold, "pi_test", "", 200)

			prefix := "order-" + f.orderID + "-"
			if got, want := strings.Join(f.stripe.cancelKeys, " "), prefix+"cancel-1 "+prefix+tt.wantKey; got != want {
				t.Errorf("cancel keys: got %q, want %q", got, want)
			}
			f.want("cancel attempts", cancelAttempts, tt.wantAttempts)
			f.want("payment", "select status from payments where stripe_payment_intent_id = 'pi_test'", "canceled")
		})
	}
}

func TestWebhookFailedReleaseStillAnswers200(t *testing.T) {
	f := newFixture(t)
	f.stripe.cancelErr = errors.New("stripe is down")
	f.exec("update orders set payment_deadline = now() - interval '1 second' where id = $1", f.orderID)
	f.send("evt_1", hold, "pi_test", "", 200)
	f.wantStored("evt_1", "1")
	f.want("payment, for the sweep to find", "select status from payments where stripe_payment_intent_id = 'pi_test'", "requires_capture")
}

func TestWebhookStoresPermanentErrors(t *testing.T) {
	f := newFixture(t)
	f.send("evt_1", hold, "pi_unknown", "", 200)
	f.send("evt_2", failed, "pi_test", "order-x-authorize-9", 200)
	f.stripe.state.capturableCents = 999
	f.send("evt_3", hold, "pi_test", "", 200)
	for _, id := range []string{"evt_1", "evt_2", "evt_3"} {
		f.wantStored(id, "1")
	}
	f.wantOrder("awaiting_payment")
	f.want("attempts", attempts, "started")

	f.stripe.state.capturableCents = 1000
	f.send("evt_4", hold, "pi_test", "", 200)
	f.exec("update payments set status = 'succeeded', captured_cents = 1000 where stripe_payment_intent_id = 'pi_test'")
	f.send("evt_5", "payment_intent.canceled", "pi_test", "", 200)
	f.wantStored("evt_5", "1")
	f.want("captured payment", "select status from payments where stripe_payment_intent_id = 'pi_test'", "succeeded")
}

func TestWebhookRollsBackRetryableErrors(t *testing.T) {
	for _, code := range []string{"40P01", "40001", "55P03", "XX000"} {
		t.Run(code, func(t *testing.T) {
			f := newFixture(t)
			original := f.str("select pg_get_functiondef('record_payment_canceled(text)'::regprocedure)")
			// It writes before failing, so the test also sees that undone.
			f.exec(fmt.Sprintf(`create or replace function public.record_payment_canceled(p_stripe_payment_intent_id text)
				returns boolean language plpgsql as $$ begin
					update public.payments set status = 'processing' where stripe_payment_intent_id = 'pi_test';
					raise exception 'x' using errcode = '%s';
				end; $$`, code))
			f.send("evt_1", "payment_intent.canceled", "pi_test", "", 500)
			f.wantStored("evt_1", "0")
			f.want("payment", "select status from payments where stripe_payment_intent_id = 'pi_test'", "requires_payment_method")

			f.exec(original)
			f.send("evt_1", "payment_intent.canceled", "pi_test", "", 200) // Stripe's retry
			f.wantStored("evt_1", "1")
			f.want("payment", "select status from payments where stripe_payment_intent_id = 'pi_test'", "canceled")
		})
	}
}

func TestWebhookRetriesWhenStripeCannotBeRead(t *testing.T) {
	f := newFixture(t)
	f.stripe.retrieveErr = errors.New("timeout")
	f.send("evt_1", hold, "pi_test", "", 500)
	f.wantStored("evt_1", "0")
}

func TestWebhookPaymentFailed(t *testing.T) {
	const reason = "select coalesce(decline_reason, '') from payments where stripe_payment_intent_id = 'pi_test'"
	tests := []struct {
		name, key, status        string
		wantAttempts, wantReason string
	}{
		{"with our key", "ours", "requires_payment_method", "started,failed", "Your card was declined."},
		{"failed challenge, app's key", "0b5c1a52-app", "requires_payment_method", "started,failed", "Your card was declined."},
		{"failed challenge, no key", "", "requires_payment_method", "started,failed", "Your card was declined."},
		{"late, a newer card is in a challenge", "", "requires_action", "started", ""},
		{"late, a newer card was approved", "", "requires_capture", "started", ""},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			f := newFixture(t)
			f.stripe.state.status = tt.status
			key := tt.key
			if key == "ours" {
				key = "order-" + f.orderID + "-authorize-1"
			}
			f.send("evt_1", failed, "pi_test", key, 200)
			f.wantStored("evt_1", "1")
			f.wantOrder("awaiting_payment")
			f.want("attempts", attempts, tt.wantAttempts)
			f.want("reason", reason, tt.wantReason)
		})
	}
}

func TestWebhookStoresOtherEvents(t *testing.T) {
	f := newFixture(t)
	f.send("evt_1", "payment_intent.created", "pi_test", "", 200)
	f.wantStored("evt_1", "1")
	f.wantOrder("awaiting_payment")
}

func TestWebhookRefunds(t *testing.T) {
	const status = "select r.status from refunds r join payments p on p.id = r.payment_id where p.stripe_payment_intent_id = 'pi_test'"
	f := newFixture(t)
	refund := func(eventID, eventType, refundID, status string, wantCode int) {
		t.Helper()
		body := fmt.Sprintf(`{"id":%q,"object":"event","created":1790000000,"type":%q,
			"data":{"object":{"id":%q,"object":"refund","status":%q,"failure_reason":"expired_or_canceled_card"}}}`, eventID, eventType, refundID, status)
		signed := webhook.GenerateTestSignedPayload(&webhook.UnsignedPayload{Payload: []byte(body), Secret: testSecret})
		f.deliver(body, signed.Header, wantCode)
	}
	// $10 paid, and a refund that Stripe is working on.
	f.send("evt_1", hold, "pi_test", "", 200)
	f.exec("update payments set status = 'succeeded', captured_cents = 1000 where stripe_payment_intent_id = 'pi_test'")
	f.exec("insert into auth.users (id, email) values ($1, 'driver')", f.orderID)
	f.exec("insert into drivers (user_id, display_name) values ($1, 'D')", f.orderID)
	f.exec("insert into driver_assignments (order_id, driver_id, driver_name_snapshot, status, ended_at) values ($1, $1, 'D', 'dropped_out', now())", f.orderID)
	f.exec("select create_refund($1, 1000, p_dropout_assignment_id => (select id from driver_assignments where order_id = $1))", f.orderID)
	f.exec(`select record_refund_result(r.id, s.refund_key, 're_ours', 'pending', null)
		from refunds r join payments p on p.id = r.payment_id, start_refund(r.id) s where p.order_id = $1`, f.orderID)

	refund("evt_2", "refund.updated", "re_other", "succeeded", 200)
	f.wantStored("evt_2", "1")
	f.want("refund", status, "pending")
	refund("evt_3", "refund.updated", "re_ours", "succeeded", 200)
	f.want("refund", status, "succeeded")
	refund("evt_4", "refund.failed", "re_ours", "failed", 200)
	f.want("refund", status, "failed")
	f.want("reason", "select stripe_error_code from refund_attempts where event_type = 'failed' and stripe_refund_id = 're_ours'", "expired_or_canceled_card")
	refund("evt_5", "refund.updated", "re_ours", "succeeded", 200) // an old one, late
	f.want("refund", status, "failed")
	refund("evt_6", "refund.updated", "re_ours", "exploded", 200) // unknown: kept, and logged as permanent
	f.wantStored("evt_6", "1")
}
