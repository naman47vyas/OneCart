package stripeapi

import (
	"context"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"reflect"
	"strings"
	"testing"

	"github.com/google/uuid"
	"github.com/stripe/stripe-go/v87"
)

type request struct {
	line, key string
	form      url.Values
}

// fakeStripe answers every call with one response and records what was sent.
func fakeStripe(t *testing.T, code int, body string) (*Client, *request) {
	got := &request{}
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		raw, _ := io.ReadAll(r.Body)
		got.line, got.key = r.Method+" "+r.URL.Path, r.Header.Get("Idempotency-Key")
		got.form, _ = url.ParseQuery(string(raw))
		w.WriteHeader(code)
		io.WriteString(w, body)
	}))
	t.Cleanup(srv.Close)
	backends := stripe.NewBackendsWithConfig(&stripe.BackendConfig{
		URL: stripe.String(srv.URL), MaxNetworkRetries: stripe.Int64(0),
	})
	return &Client{sc: stripe.NewClient("sk_test_fake", stripe.WithBackends(backends))}, got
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
		{"confirm", `{"id":"pi_1","status":"requires_capture"}`,
			func(c *Client) ([]any, error) {
				s, err := c.ConfirmPaymentIntent(ctx, "pi_1", "pm_1", "k")
				return []any{s}, err
			},
			request{"POST /v1/payment_intents/pi_1/confirm", "k", url.Values{"payment_method": {"pm_1"}}},
			[]any{"requires_capture"}},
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
		{"retrieve", `{"id":"pi_1","status":"requires_capture","amount_capturable":1000}`,
			func(c *Client) ([]any, error) {
				s, n, err := c.RetrievePaymentIntent(ctx, "pi_1")
				return []any{s, n}, err
			},
			request{"GET /v1/payment_intents/pi_1", "", url.Values{}},
			[]any{"requires_capture", int64(1000)}},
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
	_, err := c.ConfirmPaymentIntent(context.Background(), "pi_1", "pm_1", "k")
	var se *stripe.Error
	if !errors.As(err, &se) || se.Type != stripe.ErrorTypeCard || se.Msg != "Your card was declined." {
		t.Fatalf("decline not readable from %v", err)
	}
}

// Runs against Stripe itself, in test mode, only when a test key is set.
func TestLive(t *testing.T) {
	key := os.Getenv("STRIPE_SECRET_KEY")
	if !strings.HasPrefix(key, "sk_test_") {
		t.Skip("STRIPE_SECRET_KEY is not set to a test mode key")
	}
	ctx, c := context.Background(), New(key)

	// A fresh order ID, so the keys are new on every run.
	newHold := func(t *testing.T) (uuid.UUID, string) {
		id := uuid.New()
		pi, err := c.CreatePaymentIntent(ctx, 1000, "usd", id, "test-create-"+id.String())
		if err != nil {
			t.Fatal(err)
		}
		if s, err := c.ConfirmPaymentIntent(ctx, pi, "pm_card_visa", AuthorizeKey(id, 1)); err != nil || s != "requires_capture" {
			t.Fatalf("confirm: %s, %v", s, err)
		}
		if s, n, err := c.RetrievePaymentIntent(ctx, pi); err != nil || s != "requires_capture" || n != 1000 {
			t.Fatalf("retrieve: %s, %d, %v", s, n, err)
		}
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
		if s, n, err := c.RetrievePaymentIntent(ctx, pi); err != nil || s != "canceled" || n != 0 {
			t.Fatalf("retrieve: %s, %d, %v", s, n, err)
		}
	})
	t.Run("decline, then another card", func(t *testing.T) {
		t.Parallel()
		id := uuid.New()
		pi, err := c.CreatePaymentIntent(ctx, 1000, "usd", id, "test-create-"+id.String())
		if err != nil {
			t.Fatal(err)
		}
		_, err = c.ConfirmPaymentIntent(ctx, pi, "pm_card_chargeDeclined", AuthorizeKey(id, 1))
		var se *stripe.Error
		if !errors.As(err, &se) || se.Type != stripe.ErrorTypeCard {
			t.Fatalf("want a decline, got %v", err)
		}
		if s, err := c.ConfirmPaymentIntent(ctx, pi, "pm_card_visa", AuthorizeKey(id, 2)); err != nil || s != "requires_capture" {
			t.Fatalf("second card: %s, %v", s, err)
		}
	})
}
