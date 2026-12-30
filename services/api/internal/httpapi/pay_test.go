package httpapi

import (
	"context"
	"errors"
	"fmt"
	"net/http/httptest"
	"strings"
	"testing"

	"github.com/google/uuid"
	"github.com/stripe/stripe-go/v87"

	"github.com/naman47vyas/OneCart/services/api/internal/auth"
)

// fakeAuth accepts a user ID as the token.
type fakeAuth struct{ err error }

func (a fakeAuth) UserID(_ context.Context, token string) (uuid.UUID, error) {
	if a.err != nil {
		return uuid.Nil, a.err
	}
	id, err := uuid.Parse(token)
	if err != nil {
		return uuid.Nil, auth.ErrInvalidToken
	}
	return id, nil
}

// answer makes every confirm end the same way.
func answer(status, secret string, err error) func(string, string) (string, string, error) {
	return func(string, string) (string, string, error) { return status, secret, err }
}

var (
	approved  = answer("requires_capture", "", nil)
	challenge = answer("requires_action", "cs_1", nil)
	declined  = answer("", "", &stripe.Error{HTTPStatusCode: 402, Type: stripe.ErrorTypeCard, Code: "card_declined", Msg: "Your card was declined."})
	keyReused = answer("", "", &stripe.Error{HTTPStatusCode: 400, Type: stripe.ErrorTypeIdempotency})
	badCard   = answer("", "", &stripe.Error{HTTPStatusCode: 404, Type: stripe.ErrorTypeInvalidRequest, Code: "resource_missing"})
	noAnswer  = answer("", "", errors.New("timeout"))
)

// newPayFixture is newFixture with a fresh order: no PaymentIntent, no attempt.
func newPayFixture(t *testing.T) *fixture {
	f := newFixture(t)
	f.server.auth = fakeAuth{}
	items := f.str(`select jsonb_build_array(jsonb_build_object('product_id', i.product_id, 'quantity', 2))::text
		from order_items i join order_slices s on s.id = i.slice_id where s.order_id = $1`, f.orderID)
	f.orderID = f.str("select place_order('k2', 'home', 1, 1, $1)::text", items)
	return f
}

// pay sends one request and checks the status code and the exact body.
func (f *fixture) pay(pm string, wantCode int, wantBody string) {
	f.t.Helper()
	f.request(f.orderID, "Bearer "+f.userID, fmt.Sprintf(`{"payment_method_id":%q}`, pm), wantCode, wantBody)
}

func (f *fixture) request(orderID, authorization, body string, wantCode int, wantBody string) {
	f.t.Helper()
	req := httptest.NewRequest("POST", "/orders/"+orderID+"/pay", strings.NewReader(body))
	if authorization != "" {
		req.Header.Set("Authorization", authorization)
	}
	rec := httptest.NewRecorder()
	f.server.Routes().ServeHTTP(rec, req)
	if got := strings.TrimSpace(rec.Body.String()); rec.Code != wantCode || got != wantBody {
		f.t.Fatalf("got %d %s, want %d %s", rec.Code, got, wantCode, wantBody)
	}
}

// wantCalls checks every create and confirm. ORDER stands for the order's ID.
func (f *fixture) wantCalls(want ...string) {
	f.t.Helper()
	got := strings.ReplaceAll(strings.Join(f.stripe.calls, "\n"), f.orderID, "ORDER")
	if got != strings.Join(want, "\n") {
		f.t.Errorf("Stripe calls:\n%s\nwant:\n%s", got, strings.Join(want, "\n"))
	}
}

func (f *fixture) wantAttempts(want string) {
	f.t.Helper()
	f.want("attempts", `select coalesce(string_agg(event_type, ',' order by a.id), '') from payment_attempts a
		join payments p on p.id = a.payment_id where p.order_id = '`+f.orderID+"'", want)
}

const (
	okBody        = `{"status":"authorized"}`
	challengeBody = `{"status":"requires_action","client_secret":"cs_1"}`
	declinedBody  = `{"status":"declined","message":"Your card was declined."}`
	retryBody     = `{"error":"the payment could not be completed right now, try again"}`
	unsettledBody = `{"error":"an earlier payment attempt is still being processed, try again shortly"}`
	notFoundBody  = `{"error":"order not found"}`
	notPayable    = `{"error":"this order is not awaiting payment"}`

	create   = "create 1000 usd order-ORDER-create-1"
	confirm1 = "confirm pi_new pm_a order-ORDER-authorize-1"
	confirm2 = "confirm pi_new pm_b order-ORDER-authorize-2"
)

func TestPayAuthorizes(t *testing.T) {
	f := newPayFixture(t)
	f.stripe.confirm = func(string, string) (string, string, error) {
		f.want("saved before confirming", "select stripe_payment_intent_id from payments where order_id = '"+f.orderID+"'", "pi_new")
		return approved("", "")
	}
	f.pay("pm_a", 200, okBody)
	f.wantCalls(create, confirm1)
	f.wantOrder("open")
	f.want("hold expiry", "select extract(epoch from capture_deadline)::bigint::text from payments where order_id = '"+f.orderID+"'", "1900000000")

	f.send("evt_1", hold, "pi_new", "", 200) // the webhook about the same hold
	f.wantAttempts("started,succeeded")
}

func TestPayChallenge(t *testing.T) {
	f := newPayFixture(t)
	f.stripe.confirm = challenge
	f.pay("pm_a", 200, challengeBody)
	f.wantOrder("awaiting_payment")
	f.wantAttempts("started")

	// The same card again is a replay, not a new attempt.
	f.stripe.state.status = "requires_action"
	f.pay("pm_a", 200, challengeBody)
	f.wantAttempts("started")

	f.stripe.state.status = "requires_capture"
	f.send("evt_1", hold, "pi_new", "", 200) // the customer finishes it
	f.wantOrder("open")
}

func TestPaySwitchesCardDuringChallenge(t *testing.T) {
	f := newPayFixture(t)
	f.stripe.confirm = challenge
	f.pay("pm_a", 200, challengeBody)

	f.stripe.state.status = "requires_action"
	f.stripe.confirm = func(_, key string) (string, string, error) {
		if strings.HasSuffix(key, "-authorize-1") {
			return keyReused("", "")
		}
		f.stripe.state.status = "requires_capture"
		return approved("", "")
	}
	f.pay("pm_b", 200, okBody)
	f.wantCalls(create, confirm1, "confirm pi_new pm_b order-ORDER-authorize-1", confirm2)
	f.wantAttempts("started,failed,started,succeeded")
	f.wantOrder("open")
}

func TestPayWhenTheOldChallengeJustCompleted(t *testing.T) {
	f := newPayFixture(t)
	f.stripe.confirm = challenge
	f.pay("pm_a", 200, challengeBody)
	f.stripe.state.status = "requires_capture"
	f.pay("pm_b", 200, okBody)
	f.wantCalls(create, confirm1) // the new card is not used
	f.wantOrder("awaiting_payment")
	f.send("evt_1", hold, "pi_new", "", 200)
	f.wantOrder("open")
}

func TestPayDeclinedThenAnotherCard(t *testing.T) {
	f := newPayFixture(t)
	f.stripe.confirm = declined
	f.pay("pm_a", 200, declinedBody)
	f.wantOrder("awaiting_payment")
	f.stripe.state.status = "requires_payment_method"
	f.stripe.confirm = func(string, string) (string, string, error) {
		f.stripe.state.status = "requires_capture"
		return approved("", "")
	}
	f.pay("pm_b", 200, okBody)
	f.wantCalls(create, confirm1, confirm2)
	f.wantAttempts("started,failed,started,succeeded")
}

func TestPayRefusedPaymentMethodFreesTheKey(t *testing.T) {
	f := newPayFixture(t)
	f.stripe.confirm = badCard
	f.pay("pm_a", 400, `{"error":"this payment method cannot be used"}`)
	f.stripe.state.status = "requires_payment_method"
	f.stripe.confirm = challenge
	f.pay("pm_b", 200, challengeBody)
	f.wantCalls(create, confirm1, confirm2)
}

func TestPayUnknownOutcomeKeepsTheKey(t *testing.T) {
	f := newPayFixture(t)
	f.stripe.confirm = noAnswer
	f.pay("pm_a", 503, retryBody)
	f.wantAttempts("started")

	// Another card must not close an attempt that may have worked.
	f.stripe.state.status = "requires_payment_method"
	f.stripe.confirm = keyReused
	f.pay("pm_b", 409, unsettledBody)
	f.wantAttempts("started")

	f.stripe.confirm = func(string, string) (string, string, error) {
		f.stripe.state.status = "requires_capture"
		return approved("", "")
	}
	f.pay("pm_a", 200, okBody)
	f.wantCalls(create, confirm1, "confirm pi_new pm_b order-ORDER-authorize-1", confirm1)
	f.wantAttempts("started,succeeded")
}

func TestPayHoldAfterTheDeadlineIsReleased(t *testing.T) {
	tests := []struct {
		name         string
		cancelErr    error
		wantPayment  string
		wantAttempts string
	}{
		{"released", nil, "canceled", "started,succeeded,started,succeeded"},
		// Still 409. The hold stays on record for the release sweep.
		{"release refused", &stripe.Error{HTTPStatusCode: 500, Type: "api_error"}, "requires_capture", "started,succeeded,started,failed"},
		{"release unanswered", errors.New("timeout"), "requires_capture", "started,succeeded,started"},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			f := newPayFixture(t)
			f.stripe.cancelErr = tt.cancelErr
			f.stripe.confirm = func(string, string) (string, string, error) {
				f.exec("update orders set payment_deadline = now() - interval '1 second' where id = $1", f.orderID)
				return approved("", "")
			}
			f.pay("pm_a", 409, notPayable)
			f.wantOrder("awaiting_payment")
			f.want("payment", "select status from payments where order_id = '"+f.orderID+"'", tt.wantPayment)
			f.wantAttempts(tt.wantAttempts)
			if got, want := strings.Join(f.stripe.cancelKeys, " "), "order-"+f.orderID+"-cancel-1"; got != want {
				t.Errorf("cancel keys: got %q, want %q", got, want)
			}
		})
	}
}

func TestPayRefusals(t *testing.T) {
	const good = `{"payment_method_id":"pm_a"}`
	stranger := "Bearer " + uuid.NewString()
	tests := []struct {
		name     string
		setup    func(*fixture)
		order    string // empty for the fixture's order
		auth     string // empty for its customer
		body     string
		wantCode int
		wantBody string
	}{
		{"no token", nil, "", "none", good, 401, `{"error":"a login token is required"}`},
		{"bad token", nil, "", "Bearer x", good, 401, `{"error":"invalid login token"}`},
		{"no signing keys", func(f *fixture) { f.server.auth = fakeAuth{auth.ErrNoKeys} }, "", "", good, 503,
			`{"error":"logins cannot be checked right now, try again shortly"}`},
		{"someone else's order", nil, "", stranger, good, 404, notFoundBody},
		{"unknown order", nil, uuid.NewString(), "", good, 404, notFoundBody},
		{"order id is not a uuid", nil, "1", "", good, 404, notFoundBody},
		{"not JSON", nil, "", "", "x", 400, `{"error":"the body must be JSON"}`},
		{"no payment method", nil, "", "", "{}", 400, `{"error":"payment_method_id is required"}`},
		{"deadline passed", func(f *fixture) {
			f.exec("update orders set payment_deadline = now() - interval '1 second' where id = $1", f.orderID)
		}, "", "", good, 409, notPayable},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			f := newPayFixture(t)
			if tt.setup != nil {
				tt.setup(f)
			}
			order, authorization := f.orderID, "Bearer "+f.userID
			if tt.order != "" {
				order = tt.order
			}
			if tt.auth != "" {
				authorization = strings.TrimPrefix(tt.auth, "none")
			}
			f.request(order, authorization, tt.body, tt.wantCode, tt.wantBody)
			f.wantCalls()
		})
	}
}
