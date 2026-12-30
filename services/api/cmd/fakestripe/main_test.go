package main

import (
	"context"
	"net/http/httptest"
	"testing"

	"github.com/google/uuid"

	"github.com/naman47vyas/OneCart/services/api/internal/stripeapi"
)

// Through the real client, so the stand-in answers what the service reads.
func TestPaymentThroughTheRealClient(t *testing.T) {
	srv := httptest.NewServer(newServer())
	defer srv.Close()
	c, ctx := stripeapi.New("sk_test_x", srv.URL), context.Background()
	must := func(err error) {
		t.Helper()
		if err != nil {
			t.Fatal(err)
		}
	}

	pi, err := c.CreatePaymentIntent(ctx, 1000, "usd", uuid.New(), "create")
	must(err)
	again, err := c.CreatePaymentIntent(ctx, 1000, "usd", uuid.New(), "create")
	must(err)
	if again != pi {
		t.Error("the same key made a second PaymentIntent")
	}
	_, _, err = c.ConfirmPaymentIntent(ctx, pi, "pm_card_visa", "authorize")
	must(err)
	status, capturable, before, err := c.RetrievePaymentIntent(ctx, pi)
	must(err)
	if status != stripeapi.StatusRequiresCapture || capturable != 1000 || before.IsZero() {
		t.Errorf("after confirm: %s %d %v", status, capturable, before)
	}
	_, err = c.CapturePaymentIntent(ctx, pi, 800, "capture")
	must(err)
	if _, err = c.CapturePaymentIntent(ctx, pi, 100, "capture-2"); !stripeapi.IsUnexpectedState(err) {
		t.Errorf("second capture: %v", err)
	}
	if _, _, err = c.RefundPaymentIntent(ctx, pi, 900, "refund-1", ""); err == nil {
		t.Error("refunded more than was captured")
	}
	_, status, err = c.RefundPaymentIntent(ctx, pi, 800, "refund-2", "")
	must(err)
	if status != "succeeded" {
		t.Errorf("refund is %s", status)
	}

	pi, err = c.CreatePaymentIntent(ctx, 500, "usd", uuid.New(), "create-b")
	must(err)
	must(c.CancelPaymentIntent(ctx, pi, "cancel"))
	if status, _, _, _ = c.RetrievePaymentIntent(ctx, pi); status != stripeapi.StatusCanceled {
		t.Errorf("after cancel: %s", status)
	}
}
