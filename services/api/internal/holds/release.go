// Package holds releases card holds that will never be captured.
package holds

import (
	"context"
	"errors"
	"fmt"
	"time"

	"github.com/jackc/pgx/v5"

	"github.com/naman47vyas/OneCart/services/api/internal/stripeapi"
)

const releaseTimeout = 15 * time.Second

type queryRower interface {
	QueryRow(ctx context.Context, sql string, args ...any) pgx.Row
}

type stripeClient interface {
	RetrievePaymentIntent(ctx context.Context, piID string) (status string, amountCapturableCents int64, captureBefore time.Time, err error)
	CancelPaymentIntent(ctx context.Context, piID, idempotencyKey string) error
}

// Release cancels a PaymentIntent at Stripe and records the result. The webhook,
// the pay endpoint and the timer all come through here. Do not call it inside a
// transaction.
//
// The key comes from SQL, which records every attempt: the next caller gets the
// same key after no answer, and a new one after a failure.
func Release(ctx context.Context, db queryRower, stripe stripeClient, piID string) error {
	// Finish what was started, even if the caller goes away.
	ctx, cancel := context.WithTimeout(context.WithoutCancel(ctx), releaseTimeout)
	defer cancel()

	var key *string
	if err := db.QueryRow(ctx, "select public.start_cancellation($1)", piID).Scan(&key); err != nil {
		return fmt.Errorf("start cancellation: %w", err)
	}
	if key == nil {
		return nil // already canceled
	}

	if err := stripe.CancelPaymentIntent(ctx, piID, *key); err != nil && !alreadyCanceled(ctx, stripe, piID, err) {
		if code, answered := stripeapi.AnsweredWithError(err); answered {
			var recorded bool
			recordErr := db.QueryRow(ctx, "select public.record_cancellation_failed($1, $2)", *key, code).Scan(&recorded)
			return errors.Join(err, recordErr)
		}
		return err
	}

	var recorded bool
	if err := db.QueryRow(ctx, "select public.record_payment_canceled($1)", piID).Scan(&recorded); err != nil {
		return fmt.Errorf("record cancellation: %w", err)
	}
	return nil
}

// alreadyCanceled reports whether Stripe refused because there is nothing left to
// cancel, for example after the hold expired and we missed the webhook. Without
// this, every later attempt would fail the same way.
func alreadyCanceled(ctx context.Context, stripe stripeClient, piID string, cancelErr error) bool {
	if !stripeapi.IsUnexpectedState(cancelErr) {
		return false
	}
	status, _, _, err := stripe.RetrievePaymentIntent(ctx, piID)
	return err == nil && status == stripeapi.StatusCanceled
}
