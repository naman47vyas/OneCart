package holds

import (
	"context"
	"errors"
	"strconv"
	"testing"

	"github.com/google/uuid"
	"github.com/stripe/stripe-go/v87"
)

func (f *fakeStripe) CapturePaymentIntent(_ context.Context, piID string, amountCents int64, key string) (string, error) {
	f.captures = append(f.captures, piID+" "+strconv.FormatInt(amountCents, 10)+" "+key[len("order-")+36+1:])
	if f.capture == nil {
		return "succeeded", nil
	}
	return "succeeded", f.capture(piID)
}

// onItsWay adds an order that is out for delivery with cents worth of goods. Free goods
// leave nothing in the ledger.
func (f *fixture) onItsWay(piID string, cents int) {
	f.t.Helper()
	f.order("open", piID, "1 minute")
	shop := uuid.NewString()
	f.exec("insert into shops (id, name, pickup_address) values ($1, 'Shop A', 'x')", shop)
	f.exec(`update orders set status = 'out_for_delivery', delivery_deadline = now() + interval '2 hours'
		where id = (select order_id from payments where stripe_payment_intent_id = $1)`, piID)
	f.exec(`insert into order_slices (order_id, shop_id, shop_name_snapshot, pickup_address_snapshot, response_deadline, status)
		select order_id, $2, 'Shop A', 'x', now(), 'handed_over' from payments where stripe_payment_intent_id = $1`, piID, shop)
	f.exec(`insert into ledger_entries (order_id, slice_id, shop_id, event_type, account, amount_cents, idempotency_key)
		select s.order_id, s.id, case account when 'shop_payable' then s.shop_id end, 'handover', account, sign * $2::int, 'slice-' || s.id || '-handover'
		from order_slices s join payments p on p.order_id = s.order_id
		cross join (values ('shop_payable', -1), ('order_clearing', 1)) x (account, sign)
		where p.stripe_payment_intent_id = $1 and $2::int > 0`, piID, cents)
}

func (f *fixture) wantCaptures(want ...string) {
	f.t.Helper()
	if len(want) != len(f.stripe.captures) {
		f.t.Fatalf("captures: got %q, want %q", f.stripe.captures, want)
	}
	for i := range want {
		if f.stripe.captures[i] != want[i] {
			f.t.Errorf("captures: got %q, want %q", f.stripe.captures, want)
		}
	}
}

func (f *fixture) wantLedger(piID, want string) {
	f.t.Helper()
	f.want("ledger", `select string_agg(account || ' ' || total, ', ' order by account) from (
		select account, sum(amount_cents) as total from ledger_entries l join payments p on p.order_id = l.order_id
		where p.stripe_payment_intent_id = '`+piID+`' group by account having sum(amount_cents) <> 0) x`, want)
}

func TestCaptureInOnePass(t *testing.T) {
	f := newFixture(t)
	f.stripe.status = "requires_capture"
	f.onItsWay("pi_good", 800)
	f.onItsWay("pi_bad", 500)
	f.onItsWay("pi_late", 300)
	f.exec("update payments set capture_deadline = now() - interval '1 minute' where stripe_payment_intent_id = 'pi_late'")
	f.stripe.capture = func(piID string) error {
		if piID == "pi_bad" {
			return &stripe.Error{HTTPStatusCode: 402, Type: stripe.ErrorTypeCard, Code: "card_declined"}
		}
		return nil
	}
	f.timer.pass(context.Background())
	f.wantPayment("pi_good", "succeeded")
	f.wantLedger("pi_good", "shop_payable -800, stripe_cash 800")
	f.wantPayment("pi_bad", "requires_capture")
	f.wantAttempts("pi_bad", "started,failed")
	// The hold has run out: released, and the platform pays the shop.
	f.wantCalls("pi_late cancel-1")
	f.wantPayment("pi_late", "canceled")
	f.wantLedger("pi_late", "platform_loss 300, shop_payable -300")

	f.stripe.capture = nil
	f.stripe.captures = nil
	f.timer.pass(context.Background())
	f.wantCaptures("pi_bad 500 capture-2")
	f.wantLedger("pi_bad", "shop_payable -500, stripe_cash 500")
	f.timer.pass(context.Background())
	f.wantCaptures("pi_bad 500 capture-2") // nothing left to do
}

func TestNothingToChargeReleasesTheHold(t *testing.T) {
	f := newFixture(t)
	f.stripe.status = "requires_capture"
	f.onItsWay("pi_free", 0)
	f.onItsWay("pi_paid", 800)
	f.timer.pass(context.Background())
	f.wantCalls("pi_free cancel-1")
	f.wantPayment("pi_free", "canceled")
	f.wantCaptures("pi_paid 800 capture-1")
	f.wantPayment("pi_paid", "succeeded")

	f.timer.pass(context.Background())
	f.wantCalls("pi_free cancel-1") // once
}

func TestUnknownCaptureKeepsItsKey(t *testing.T) {
	for name, err := range map[string]error{
		"timeout":      errors.New("timeout"),
		"server error": &stripe.Error{HTTPStatusCode: 500, Type: "api_error"},
		"rate limit":   &stripe.Error{HTTPStatusCode: 429, Code: "rate_limit"},
	} {
		t.Run(name, func(t *testing.T) {
			f := newFixture(t)
			f.stripe.status = "requires_capture"
			f.onItsWay("pi_a", 800)
			f.stripe.capture = func(string) error { return err }
			f.timer.pass(context.Background())
			f.timer.pass(context.Background())
			f.wantCaptures("pi_a 800 capture-1", "pi_a 800 capture-1")

			// It had gone through after all. Stripe says so, and nothing is sent again.
			f.stripe.status = "succeeded"
			f.timer.pass(context.Background())
			f.wantCaptures("pi_a 800 capture-1", "pi_a 800 capture-1")
			f.wantPayment("pi_a", "succeeded")
			f.wantAttempts("pi_a", "started,succeeded")
		})
	}
}

func TestOrderEndsDuringCapture(t *testing.T) {
	f := newFixture(t)
	f.stripe.status = "requires_capture"
	f.onItsWay("pi_a", 800)
	f.stripe.capture = func(string) error { return errors.New("timeout") }
	f.timer.pass(context.Background())
	f.exec("update orders set status = 'cancelled' where id = (select order_id from payments where stripe_payment_intent_id = 'pi_a')")

	f.timer.pass(context.Background())
	f.wantCaptures("pi_a 800 capture-1") // not captured again
	f.wantCalls()
	f.timer.pass(context.Background())
	f.wantCalls("pi_a cancel-1") // the hold is released instead
	f.wantPayment("pi_a", "canceled")
}

func TestHoldGoneAtStripe(t *testing.T) {
	f := newFixture(t)
	f.stripe.status = "canceled"
	f.onItsWay("pi_a", 800)
	f.timer.pass(context.Background())
	f.wantCaptures()
	f.wantPayment("pi_a", "canceled")
	f.wantLedger("pi_a", "platform_loss 800, shop_payable -800")
}

// deadlinePassed gives the order a driver, and lets its time to deliver run out.
func (f *fixture) deadlinePassed(piID string) {
	f.t.Helper()
	driver := uuid.NewString()
	f.exec("insert into auth.users (id, email) values ($1, $2)", driver, driver+"@test.local")
	f.exec("insert into drivers (user_id, display_name) values ($1, 'Dana')", driver)
	f.exec(`insert into driver_assignments (order_id, driver_id, driver_name_snapshot)
		select order_id, $2, 'Dana' from payments where stripe_payment_intent_id = $1`, piID, driver)
	f.exec("update orders set delivery_deadline = now() where id = (select order_id from payments where stripe_payment_intent_id = $1)", piID)
}

func TestMissedDelivery(t *testing.T) {
	f := newFixture(t)
	f.stripe.status = "requires_capture"
	f.stripe.refund = func() (string, string, error) { return "re_1", "pending", nil }
	f.onItsWay("pi_paid", 800)
	f.timer.pass(context.Background())
	f.onItsWay("pi_unpaid", 500)
	f.deadlinePassed("pi_paid")
	f.deadlinePassed("pi_unpaid")

	f.timer.pass(context.Background())
	f.want("orders", "select string_agg(status, ',') from orders where customer_id = '"+f.user+"'", "delivery_failed,delivery_failed")
	f.want("refunds", `select string_agg(p.stripe_payment_intent_id || ' ' || r.status || ' ' || r.amount_cents, ',')
		from refunds r join payments p on p.id = r.payment_id where p.stripe_payment_intent_id in ('pi_paid', 'pi_unpaid')`, "pi_paid pending 800")
	f.wantCaptures("pi_paid 800 capture-1") // the other one is not charged any more
	f.wantCalls("pi_unpaid cancel-1")
	f.wantLedger("pi_unpaid", "platform_loss 500, shop_payable -500")
}

func (f *fakeStripe) RefundPaymentIntent(_ context.Context, piID string, amountCents int64, key, _ string) (string, string, error) {
	f.refunds = append(f.refunds, piID+" "+strconv.FormatInt(amountCents, 10)+" "+key[len("refund-")+36+1:])
	if f.refund == nil {
		return "re_1", "succeeded", nil
	}
	return f.refund()
}

func TestRefunds(t *testing.T) {
	type answer struct {
		id, status string
		err        error
	}
	refused := answer{err: &stripe.Error{HTTPStatusCode: 400, Type: stripe.ErrorTypeInvalidRequest, Code: "charge_disputed"}}
	tests := []struct {
		name         string
		answers      []answer // one per pass
		wantKeys     []string
		wantStatus   string
		wantAttempts string
	}{
		{"succeeds", []answer{{"re_1", "succeeded", nil}}, []string{"attempt-1"}, "succeeded", "started,succeeded"},
		{"refused, then succeeds", []answer{refused, {"re_2", "succeeded", nil}}, []string{"attempt-1", "attempt-2"}, "succeeded", "started,failed,started,succeeded"},
		{"refused twice, left to support", []answer{refused, refused}, []string{"attempt-1", "attempt-2"}, "failed", "started,failed,started,failed"},
		{"no answer, then succeeds", []answer{{err: errors.New("timeout")}, {"re_1", "succeeded", nil}}, []string{"attempt-1", "attempt-1"}, "succeeded", "started,succeeded"},
		{"Stripe takes its time", []answer{{"re_1", "pending", nil}}, []string{"attempt-1"}, "pending", "started,pending"},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			f := newFixture(t)
			f.stripe.status = "requires_capture"
			f.onItsWay("pi_a", 800)
			f.timer.pass(context.Background())
			f.deadlinePassed("pi_a")
			f.stripe.refund = func() (string, string, error) {
				a := tt.answers[len(f.stripe.refunds)-1]
				return a.id, a.status, a.err
			}
			for range len(tt.answers) + 2 { // two more passes must not send anything
				f.timer.pass(context.Background())
			}
			if len(f.stripe.refunds) != len(tt.wantKeys) {
				t.Fatalf("refunds sent: %q, want %q", f.stripe.refunds, tt.wantKeys)
			}
			for i, key := range tt.wantKeys {
				if want := "pi_a 800 " + key; f.stripe.refunds[i] != want {
					t.Errorf("refund %d: got %q, want %q", i+1, f.stripe.refunds[i], want)
				}
			}
			f.want("refund", "select r.status from refunds r join payments p on p.id = r.payment_id where p.stripe_payment_intent_id = 'pi_a'", tt.wantStatus)
			f.want("attempts", `select string_agg(a.event_type, ',' order by a.id) from refund_attempts a join refunds r on r.id = a.refund_id
				join payments p on p.id = r.payment_id where p.stripe_payment_intent_id = 'pi_a'`, tt.wantAttempts)
			if tt.wantStatus == "succeeded" {
				f.wantLedger("pi_a", "platform_loss 800, shop_payable -800")
			}
		})
	}
}

func TestUnansweredRefundIsReportedOnce(t *testing.T) {
	f := newFixture(t)
	f.stripe.status = "requires_capture"
	f.onItsWay("pi_a", 800)
	f.timer.pass(context.Background())
	f.deadlinePassed("pi_a")
	f.exec("select expire_deliveries()")
	f.exec(`insert into refund_attempts (refund_id, event_type, idempotency_key, created_at)
		select r.id, 'started', 'refund-' || r.id || '-attempt-1', now() - interval '24 hours'
		from refunds r join payments p on p.id = r.payment_id where p.stripe_payment_intent_id = 'pi_a'`)

	for range 3 {
		f.timer.pass(context.Background())
	}
	if len(f.stripe.refunds) != 0 {
		t.Errorf("sent again: %q", f.stripe.refunds)
	}
	f.want("messages", `select count(*) || ' ' || min(message_snapshot) from notifications n
		join payments p on p.order_id = n.order_id where p.stripe_payment_intent_id = 'pi_a' and n.event_type = 'refund_unanswered'`,
		"1 We are still checking your $8 refund with our payment provider. You do not need to do anything; support will contact you.")
}
