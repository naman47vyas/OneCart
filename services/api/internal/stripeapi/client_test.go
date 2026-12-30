package stripeapi

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"reflect"
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/stripe/stripe-go/v87"
)

type request struct {
	line, key string
	form      url.Values // query string and body together
}

// fakeStripe answers every call with one response and records what was sent.
func fakeStripe(t *testing.T, code int, body string) (*Client, *request) {
	got := &request{}
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		raw, _ := io.ReadAll(r.Body)
		got.line, got.key = r.Method+" "+r.URL.Path, r.Header.Get("Idempotency-Key")
		got.form, _ = url.ParseQuery(strings.Trim(r.URL.RawQuery+"&"+string(raw), "&"))
		w.Header().Set("Request-Id", "req_1")
		w.WriteHeader(code)
		io.WriteString(w, body)
	}))
	t.Cleanup(srv.Close)
	return newClient("sk_test_fake", stripe.BackendConfig{
		URL: stripe.String(srv.URL), MaxNetworkRetries: stripe.Int64(0),
	}), got
}

// The whole form is compared, so an extra or missing parameter fails too.
func TestRequests(t *testing.T) {
	ctx := context.Background()
	orderID := uuid.MustParse("3f2504e0-4f89-41d3-9a0c-0305e82c3301")

	tests := []struct {
		name, reply string
		call        func(*Client) ([]any, error)
		want        request
		result      []any
	}{
		{"create", `{"id":"pi_1"}`,
			func(c *Client) ([]any, error) {
				id, err := c.CreatePaymentIntent(ctx, 1000, "usd", orderID, "k")
				return []any{id}, err
			},
			request{"POST /v1/payment_intents", "k", url.Values{
				"amount": {"1000"}, "currency": {"usd"}, "capture_method": {"manual"},
				"allowed_payment_method_types[0]": {"card"}, "metadata[order_id]": {orderID.String()}}},
			[]any{"pi_1"}},
		{"confirm", `{"id":"pi_1","status":"requires_action","client_secret":"cs_1"}`,
			func(c *Client) ([]any, error) {
				s, secret, err := c.ConfirmPaymentIntent(ctx, "pi_1", "pm_1", "k")
				return []any{s, secret}, err
			},
			request{"POST /v1/payment_intents/pi_1/confirm", "k", url.Values{"payment_method": {"pm_1"}}},
			[]any{"requires_action", "cs_1"}},
		{"capture", `{"id":"pi_1","status":"succeeded"}`,
			func(c *Client) ([]any, error) {
				s, err := c.CapturePaymentIntent(ctx, "pi_1", 800, "k")
				return []any{s}, err
			},
			request{"POST /v1/payment_intents/pi_1/capture", "k", url.Values{"amount_to_capture": {"800"}}},
			[]any{"succeeded"}},
		{"cancel", `{"id":"pi_1","status":"canceled"}`,
			func(c *Client) ([]any, error) { return nil, c.CancelPaymentIntent(ctx, "pi_1", "k") },
			request{"POST /v1/payment_intents/pi_1/cancel", "k", url.Values{}}, nil},
		{"refund", `{"id":"re_1","status":"pending"}`,
			func(c *Client) ([]any, error) {
				id, s, err := c.RefundPaymentIntent(ctx, "pi_1", 300, "k", "requested_by_customer")
				return []any{id, s}, err
			},
			request{"POST /v1/refunds", "k", url.Values{
				"payment_intent": {"pi_1"}, "amount": {"300"}, "reason": {"requested_by_customer"}}},
			[]any{"re_1", "pending"}},
		{"refund without a reason", `{"id":"re_1","status":"succeeded"}`,
			func(c *Client) ([]any, error) {
				id, s, err := c.RefundPaymentIntent(ctx, "pi_1", 300, "k", "")
				return []any{id, s}, err
			},
			request{"POST /v1/refunds", "k", url.Values{"payment_intent": {"pi_1"}, "amount": {"300"}}},
			[]any{"re_1", "succeeded"}},
		{"retrieve", `{"id":"pi_1","status":"requires_capture","amount_capturable":1000,
			"latest_charge":{"id":"ch_1","payment_method_details":{"card":{"capture_before":1800000000}}}}`,
			func(c *Client) ([]any, error) {
				s, n, before, err := c.RetrievePaymentIntent(ctx, "pi_1")
				return []any{s, n, before}, err
			},
			request{"GET /v1/payment_intents/pi_1", "", url.Values{"expand[0]": {"latest_charge"}}},
			[]any{"requires_capture", int64(1000), time.Unix(1800000000, 0)}},
		{"retrieve before any hold", `{"id":"pi_1","status":"requires_action","latest_charge":null}`,
			func(c *Client) ([]any, error) {
				s, n, before, err := c.RetrievePaymentIntent(ctx, "pi_1")
				return []any{s, n, before}, err
			},
			request{"GET /v1/payment_intents/pi_1", "", url.Values{"expand[0]": {"latest_charge"}}},
			[]any{"requires_action", int64(0), time.Time{}}},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			c, got := fakeStripe(t, 200, tt.reply)
			result, err := tt.call(c)
			if err != nil {
				t.Fatal(err)
			}
			if !reflect.DeepEqual(*got, tt.want) {
				t.Errorf("sent %+v, want %+v", *got, tt.want)
			}
			if !reflect.DeepEqual(result, tt.result) {
				t.Errorf("returned %v, want %v", result, tt.result)
			}
		})
	}
}

func TestDeclineIsReadable(t *testing.T) {
	c, _ := fakeStripe(t, 402, `{"error":{"type":"card_error","code":"card_declined","message":"Your card was declined."}}`)
	_, _, err := c.ConfirmPaymentIntent(context.Background(), "pi_1", "pm_1", "k")
	var se *stripe.Error
	if !errors.As(err, &se) || se.Type != stripe.ErrorTypeCard || se.Msg != "Your card was declined." {
		t.Fatalf("decline not readable from %v", err)
	}
}

// Stripe's errors carry the card and the customer's details. None of it may reach
// the logs, neither through our own error text nor through Stripe's library.
func TestErrorsLeaveOutCustomerDetails(t *testing.T) {
	const details = `"payment_method":{"id":"pm_SECRET","card":{"last4":"SECRET"}},
		"payment_intent":{"id":"pi_1","client_secret":"SECRET","last_payment_error":{"payment_method":{
			"billing_details":{"name":"SECRET","email":"SECRET"},"card":{"last4":"SECRET","fingerprint":"SECRET"}}}}`
	tests := []struct {
		name string
		code int
		body string
		want string
	}{
		{"declined", 402, `"type":"card_error","code":"card_declined","message":"Your card was declined."`,
			"card_declined: Your card was declined."},
		// The library prints these at its default level, but not declines.
		{"refused", 400, `"type":"invalid_request_error","code":"resource_missing","message":"No such PaymentMethod"`,
			"resource_missing: No such PaymentMethod"},
		{"no code", 500, `"type":"api_error","message":"Something went wrong"`, "api_error: Something went wrong"},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			c, _ := fakeStripe(t, tt.code, `{"error":{`+tt.body+`,`+details+`}}`)
			r, w, err := os.Pipe()
			if err != nil {
				t.Fatal(err)
			}
			stdout, stderr := os.Stdout, os.Stderr
			os.Stdout, os.Stderr = w, w
			_, _, callErr := c.ConfirmPaymentIntent(context.Background(), "pi_1", "pm_1", "k")
			os.Stdout, os.Stderr = stdout, stderr
			w.Close()
			if printed, _ := io.ReadAll(r); len(printed) > 0 {
				t.Errorf("the library printed %s", printed)
			}

			// Wrapped and joined, the way the callers log it.
			got := errors.Join(fmt.Errorf("pay: %w", callErr)).Error()
			if want := "pay: confirm PaymentIntent pi_1: " + tt.want + " (request req_1)"; got != want {
				t.Errorf("got  %s\nwant %s", got, want)
			}
			var se *stripe.Error
			if !errors.As(callErr, &se) {
				t.Error("callers can no longer read the Stripe error")
			}
		})
	}
}

func TestAnsweredWithError(t *testing.T) {
	tests := []struct {
		name     string
		status   int
		body     string
		code     string
		answered bool
	}{
		{"refused", 400, `{"error":{"type":"invalid_request_error","code":"payment_intent_unexpected_state"}}`, "payment_intent_unexpected_state", true},
		{"server error", 500, `{"error":{"type":"api_error"}}`, "api_error", true},
		{"same key still running", 409, `{"error":{"type":"idempotency_error","code":"idempotency_key_in_use"}}`, "", false},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			c, _ := fakeStripe(t, tt.status, tt.body)
			code, answered := AnsweredWithError(c.CancelPaymentIntent(context.Background(), "pi_1", "k"))
			if code != tt.code || answered != tt.answered {
				t.Errorf("got %q, %t, want %q, %t", code, answered, tt.code, tt.answered)
			}
		})
	}
	if _, answered := AnsweredWithError(context.DeadlineExceeded); answered {
		t.Error("a timeout is not an answer")
	}
}

// Runs against Stripe itself, in test mode, only when a test key is set.
func TestLive(t *testing.T) {
	key := os.Getenv("STRIPE_SECRET_KEY")
	if !strings.HasPrefix(key, "sk_test_") {
		t.Skip("STRIPE_SECRET_KEY is not set to a test mode key")
	}
	ctx, c := context.Background(), New(key, "")

	// A fresh order ID, so the keys are new on every run.
	newHold := func(t *testing.T) (uuid.UUID, string) {
		id := uuid.New()
		pi, err := c.CreatePaymentIntent(ctx, 1000, "usd", id, "test-create-"+id.String())
		if err != nil {
			t.Fatal(err)
		}
		if s, _, err := c.ConfirmPaymentIntent(ctx, pi, "pm_card_visa", AuthorizeKey(id, 1)); err != nil || s != "requires_capture" {
			t.Fatalf("confirm: %s, %v", s, err)
		}
		s, n, before, err := c.RetrievePaymentIntent(ctx, pi)
		if err != nil || s != "requires_capture" || n != 1000 || !before.After(time.Now()) {
			t.Fatalf("retrieve: %s, %d, %v, %v", s, n, before, err)
		}
		t.Logf("hold expires in %s", time.Until(before).Round(time.Hour))
		return id, pi
	}

	t.Run("capture part, then refund", func(t *testing.T) {
		t.Parallel()
		id, pi := newHold(t)
		// Twice with one key: the second is a replay, not a second capture.
		for range 2 {
			if s, err := c.CapturePaymentIntent(ctx, pi, 800, CaptureKey(id, 1)); err != nil || s != "succeeded" {
				t.Fatalf("capture: %s, %v", s, err)
			}
		}
		if _, s, err := c.RefundPaymentIntent(ctx, pi, 300, RefundKey(uuid.New(), 1), ""); err != nil || s != "succeeded" {
			t.Fatalf("refund: %s, %v", s, err)
		}
	})
	t.Run("cancel", func(t *testing.T) {
		t.Parallel()
		id, pi := newHold(t)
		if err := c.CancelPaymentIntent(ctx, pi, "test-cancel-"+id.String()); err != nil {
			t.Fatal(err)
		}
		// What the release sweep sees when a cancel was never recorded.
		if err := c.CancelPaymentIntent(ctx, pi, "test-cancel-again-"+id.String()); !IsUnexpectedState(err) {
			t.Fatalf("cancelling twice: %v", err)
		}
		if s, n, _, err := c.RetrievePaymentIntent(ctx, pi); err != nil || s != "canceled" || n != 0 {
			t.Fatalf("retrieve: %s, %d, %v", s, n, err)
		}
	})
	t.Run("3DS card, then another card", func(t *testing.T) {
		t.Parallel()
		id := uuid.New()
		pi, err := c.CreatePaymentIntent(ctx, 1000, "usd", id, "test-create-"+id.String())
		if err != nil {
			t.Fatal(err)
		}
		s, secret, err := c.ConfirmPaymentIntent(ctx, pi, "pm_card_threeDSecure2Required", AuthorizeKey(id, 1))
		if err != nil || s != "requires_action" || secret == "" {
			t.Fatalf("confirm: %s, has secret: %t, %v", s, secret != "", err)
		}
		if s, n, before, err := c.RetrievePaymentIntent(ctx, pi); err != nil || s != "requires_action" || n != 0 || !before.IsZero() {
			t.Fatalf("retrieve: %s, %d, %v, %v", s, n, before, err)
		}
		// The same card and key again is a replay. Another card is refused.
		if s, _, err := c.ConfirmPaymentIntent(ctx, pi, "pm_card_threeDSecure2Required", AuthorizeKey(id, 1)); err != nil || s != "requires_action" {
			t.Fatalf("replay: %s, %v", s, err)
		}
		if _, _, err := c.ConfirmPaymentIntent(ctx, pi, "pm_card_visa", AuthorizeKey(id, 1)); !IsKeyReused(err) {
			t.Fatalf("another card with the same key: %v", err)
		}
		// The customer leaves the challenge unfinished and switches cards.
		if s, _, err := c.ConfirmPaymentIntent(ctx, pi, "pm_card_visa", AuthorizeKey(id, 2)); err != nil || s != "requires_capture" {
			t.Fatalf("switch card: %s, %v", s, err)
		}
	})
	t.Run("decline, then another card", func(t *testing.T) {
		t.Parallel()
		id := uuid.New()
		pi, err := c.CreatePaymentIntent(ctx, 1000, "usd", id, "test-create-"+id.String())
		if err != nil {
			t.Fatal(err)
		}
		_, _, err = c.ConfirmPaymentIntent(ctx, pi, "pm_card_chargeDeclined", AuthorizeKey(id, 1))
		if _, _, ok := Decline(err); !ok {
			t.Fatalf("want a decline, got %v", err)
		}
		if _, _, err := c.ConfirmPaymentIntent(ctx, pi, "pm_does_not_exist", AuthorizeKey(id, 2)); err == nil {
			t.Fatal("a made-up payment method was accepted")
		} else if _, ok := Refused(err); !ok {
			t.Fatalf("made-up payment method: %v", err)
		}
		if s, _, err := c.ConfirmPaymentIntent(ctx, pi, "pm_card_visa", AuthorizeKey(id, 3)); err != nil || s != "requires_capture" {
			t.Fatalf("second card: %s, %v", s, err)
		}
	})
}
