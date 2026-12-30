package holds

import (
	"context"
	"errors"
	"os"
	"reflect"
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"
	"github.com/stripe/stripe-go/v87"
)

type fakeStripe struct {
	status string
	calls  []string // "<PaymentIntent> <attempt>"
	cancel func(piID string) error

	captures []string // "<PaymentIntent> <cents> <attempt>"
	capture  func(piID string) error

	refunds []string // "<PaymentIntent> <cents> <attempt>"
	refund  func() (id, status string, err error)
}

func (f *fakeStripe) RetrievePaymentIntent(context.Context, string) (string, int64, time.Time, error) {
	return f.status, 0, time.Time{}, nil
}

func (f *fakeStripe) CancelPaymentIntent(_ context.Context, piID, key string) error {
	f.calls = append(f.calls, piID+" "+key[strings.Index(key, "cancel-"):])
	if f.cancel == nil {
		return nil
	}
	return f.cancel(piID)
}

// fixture is one transaction, rolled back after the test.
type fixture struct {
	t      *testing.T
	tx     pgx.Tx
	stripe *fakeStripe
	timer  *Timer
	user   string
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

	stripe := &fakeStripe{}
	f := &fixture{t, tx, stripe, NewTimer(tx, stripe, time.Millisecond), uuid.NewString()}
	// Orders already in this database must not show up in the results.
	f.exec("update payments set status = 'canceled' where captured_cents = 0")
	f.exec("update refunds set status = 'canceled'")
	f.exec("update orders set payment_deadline = now() + interval '1 day' where status = 'awaiting_payment'")
	f.exec("update order_slices set response_deadline = now() + interval '1 day' where status = 'pending'")
	f.exec("update orders set replacement_deadline = now() + interval '1 day' where status = 'open' and replacement_deadline is not null")
	f.exec("update orders set delivery_deadline = now() + interval '1 day' where status = 'out_for_delivery'")
	f.exec("update order_slices set handover_deadline = now() + interval '1 day' where status = 'accepted' and handover_deadline is not null")
	f.exec("update customer_confirmations set response_deadline = now() + interval '1 day' where status = 'pending'")
	f.exec("update orders set driver_deadline = now() + interval '1 day' where status = 'open' and driver_deadline is not null")
	f.exec("insert into auth.users (id, email) values ($1, $2)", f.user, f.user+"@test.local")
	f.exec("insert into customers (user_id, display_name) values ($1, 'A')", f.user)
	return f
}

func (f *fixture) exec(sql string, args ...any) {
	f.t.Helper()
	if _, err := f.tx.Exec(context.Background(), sql, args...); err != nil {
		f.t.Fatal(err)
	}
}

// order adds an order. An empty piID means it never got a PaymentIntent.
func (f *fixture) order(status, piID, deadline string) {
	f.t.Helper()
	id := uuid.NewString()
	f.exec(`insert into orders (id, customer_id, status, delivery_address_snapshot, delivery_latitude,
		delivery_longitude, idempotency_key, payment_deadline) values ($1, $2, $3, 'home', 1, 1, gen_random_uuid()::text, now() + $4::interval)`,
		id, f.user, status, deadline)
	f.exec("insert into payments (order_id, status, authorized_cents, stripe_payment_intent_id) values ($1, 'requires_capture', 1000, nullif($2, ''))", id, piID)
}

func (f *fixture) want(what, sql, want string) {
	f.t.Helper()
	var got string
	if err := f.tx.QueryRow(context.Background(), sql).Scan(&got); err != nil {
		f.t.Fatal(err)
	}
	if got != want {
		f.t.Errorf("%s: got %q, want %q", what, got, want)
	}
}

func (f *fixture) wantPayment(piID, want string) {
	f.t.Helper()
	f.want(piID, "select status from payments where stripe_payment_intent_id = '"+piID+"'", want)
}

func (f *fixture) wantAttempts(piID, want string) {
	f.t.Helper()
	f.want("attempts", `select coalesce(string_agg(event_type, ',' order by a.id), '') from payment_attempts a
		join payments p on p.id = a.payment_id where p.stripe_payment_intent_id = '`+piID+"'", want)
}

func (f *fixture) wantCalls(want ...string) {
	f.t.Helper()
	if len(f.stripe.calls)+len(want) > 0 && !reflect.DeepEqual(f.stripe.calls, want) {
		f.t.Errorf("cancels: got %q, want %q", f.stripe.calls, want)
	}
}

func TestPass(t *testing.T) {
	f := newFixture(t)
	f.order("awaiting_payment", "pi_expired", "-1 minute")
	f.order("awaiting_payment", "", "-1 minute") // expired without a PaymentIntent
	f.order("awaiting_payment", "pi_in_time", "1 minute")
	f.order("cancelled", "pi_leftover", "-1 day")
	f.order("open", "pi_open", "-1 minute")

	f.timer.pass(context.Background())
	f.wantCalls("pi_expired cancel-1", "pi_leftover cancel-1")
	f.want("orders", "select string_agg(status, ',' order by status) from orders where customer_id = '"+f.user+"'",
		"awaiting_payment,cancelled,cancelled,cancelled,open")
	f.wantPayment("pi_expired", "canceled")
	f.wantPayment("pi_leftover", "canceled")
	f.wantPayment("pi_in_time", "requires_capture")
	f.wantPayment("pi_open", "requires_capture")

	f.timer.pass(context.Background())
	f.wantCalls("pi_expired cancel-1", "pi_leftover cancel-1") // nothing left to do
}

func TestSilentShopsCancelAndReleaseInOnePass(t *testing.T) {
	f := newFixture(t)
	f.order("open", "pi_silent", "1 minute")
	f.order("open", "pi_waiting", "1 minute")
	shop := uuid.NewString()
	f.exec("insert into shops (id, name, pickup_address) values ($1, 'S', 'x')", shop)
	f.exec(`insert into order_slices (order_id, shop_id, shop_name_snapshot, pickup_address_snapshot, response_deadline)
		select order_id, $1, 'S', 'x', now() + case stripe_payment_intent_id when 'pi_silent' then interval '0' else interval '1 minute' end
		from payments where stripe_payment_intent_id in ('pi_silent', 'pi_waiting')`, shop)

	f.timer.pass(context.Background())
	f.wantCalls("pi_silent cancel-1")
	f.wantPayment("pi_silent", "canceled")
	f.want("orders", "select string_agg(status, ',' order by status) from orders where customer_id = '"+f.user+"'", "cancelled,open")
}

func TestSilentCustomerCancelsAndReleasesInOnePass(t *testing.T) {
	f := newFixture(t)
	f.order("open", "pi_silent", "1 minute")
	shop := uuid.NewString()
	f.exec("insert into shops (id, name, pickup_address) values ($1, 'S', 'x')", shop)
	f.exec(`insert into order_slices (order_id, shop_id, shop_name_snapshot, pickup_address_snapshot, response_deadline, status)
		select order_id, $1, 'S', 'x', now(), 'awaiting_customer_confirmation' from payments where stripe_payment_intent_id = 'pi_silent'`, shop)
	f.exec(`insert into customer_confirmations (order_id, response_deadline)
		select order_id, now() from payments where stripe_payment_intent_id = 'pi_silent'`)

	f.timer.pass(context.Background())
	f.wantCalls("pi_silent cancel-1")
	f.wantPayment("pi_silent", "canceled")
}

func TestUnclaimedOrderIsCancelledAndReleasedInOnePass(t *testing.T) {
	f := newFixture(t)
	f.order("open", "pi_unclaimed", "1 minute")
	f.exec(`update orders set driver_deadline = now() where id =
		(select order_id from payments where stripe_payment_intent_id = 'pi_unclaimed')`)

	f.timer.pass(context.Background())
	f.wantCalls("pi_unclaimed cancel-1")
	f.wantPayment("pi_unclaimed", "canceled")
}

func TestMissedHandoverCancelsAndReleasesInOnePass(t *testing.T) {
	f := newFixture(t)
	f.order("open", "pi_missed", "1 minute")
	shop := uuid.NewString()
	f.exec("insert into shops (id, name, pickup_address) values ($1, 'S', 'x')", shop)
	f.exec(`insert into order_slices (order_id, shop_id, shop_name_snapshot, pickup_address_snapshot, response_deadline, status, handover_deadline)
		select order_id, $1, 'S', 'x', now(), 'accepted', now() from payments where stripe_payment_intent_id = 'pi_missed'`, shop)

	f.timer.pass(context.Background())
	f.wantCalls("pi_missed cancel-1")
	f.wantPayment("pi_missed", "canceled")
}

func TestNoReplacementDriverCancelsAndReleasesInOnePass(t *testing.T) {
	f := newFixture(t)
	f.order("open", "pi_dropped", "1 minute")
	f.exec(`update orders set replacement_deadline = now() where id =
		(select order_id from payments where stripe_payment_intent_id = 'pi_dropped')`)

	f.timer.pass(context.Background())
	f.wantCalls("pi_dropped cancel-1")
	f.wantPayment("pi_dropped", "canceled")
}

func TestFailedCancelIsRetriedNextPass(t *testing.T) {
	tests := []struct {
		name         string
		err          error
		wantRetry    string
		wantAttempts string
	}{
		{"refused", &stripe.Error{HTTPStatusCode: 500, Type: "api_error"}, "pi_a cancel-2", "started,failed,started,succeeded"},
		{"no answer", errors.New("timeout"), "pi_a cancel-1", "started,succeeded"},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			f := newFixture(t)
			f.order("awaiting_payment", "pi_a", "-1 minute")
			f.order("cancelled", "pi_b", "-1 day")
			f.stripe.cancel = func(piID string) error {
				if piID == "pi_a" {
					return tt.err
				}
				return nil
			}
			f.timer.pass(context.Background())
			f.wantCalls("pi_a cancel-1", "pi_b cancel-1") // once each, and one failure does not stop the rest
			f.wantPayment("pi_a", "requires_capture")

			f.stripe.cancel = nil
			f.timer.pass(context.Background())
			f.wantCalls("pi_a cancel-1", "pi_b cancel-1", tt.wantRetry)
			f.wantPayment("pi_a", "canceled")
			f.wantAttempts("pi_a", tt.wantAttempts)
		})
	}
}

func TestAlreadyCanceledAtStripe(t *testing.T) {
	refused := &stripe.Error{HTTPStatusCode: 400, Type: stripe.ErrorTypeInvalidRequest, Code: stripe.ErrorCodePaymentIntentUnexpectedState}
	for status, want := range map[string][2]string{
		"canceled":  {"canceled", "started,succeeded"},
		"succeeded": {"requires_capture", "started,failed"}, // captured at Stripe: not ours to call canceled
	} {
		t.Run(status, func(t *testing.T) {
			f := newFixture(t)
			f.order("cancelled", "pi_a", "-1 day")
			f.stripe.status = status
			f.stripe.cancel = func(string) error { return refused }
			f.timer.pass(context.Background())
			f.wantPayment("pi_a", want[0])
			f.wantAttempts("pi_a", want[1])
		})
	}
}

func TestRun(t *testing.T) {
	f := newFixture(t)
	f.order("cancelled", "pi_a", "-1 day")
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()

	// The first pass fails, the next tick succeeds, and then we shut down.
	f.stripe.cancel = func(string) error {
		if len(f.stripe.calls) == 1 {
			return errors.New("timeout")
		}
		cancel()
		return nil
	}
	f.timer.Run(ctx)
	f.wantCalls("pi_a cancel-1", "pi_a cancel-1")
	f.wantPayment("pi_a", "canceled") // recorded although ctx was cancelled halfway
}

func TestRunStartsAtOnce(t *testing.T) {
	f := newFixture(t)
	f.order("cancelled", "pi_a", "-1 day")
	f.timer.interval = time.Hour
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	f.stripe.cancel = func(string) error { cancel(); return nil }
	f.timer.Run(ctx)
	f.wantCalls("pi_a cancel-1")
}
