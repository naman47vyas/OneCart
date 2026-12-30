package holds

import (
	"context"
	"fmt"
	"log/slog"

	"github.com/jackc/pgx/v5"

	"github.com/naman47vyas/OneCart/services/api/internal/stripeapi"
)

func (t *Timer) refundAll(ctx context.Context) {
	queryCtx, cancel := context.WithTimeout(ctx, queryTimeout)
	defer cancel()
	rows, err := t.db.Query(queryCtx, "select refund_id::text from public.list_pending_refunds()")
	if err != nil {
		slog.Error("timer query failed", "function", "list_pending_refunds", "err", err)
		return
	}
	refundIDs, err := pgx.CollectRows(rows, pgx.RowTo[string])
	if err != nil {
		slog.Error("timer query failed", "function", "list_pending_refunds", "err", err)
		return
	}
	for _, id := range refundIDs {
		if ctx.Err() != nil {
			return
		}
		if err := t.refund(ctx, id); err != nil {
			slog.Error("refund not settled", "refund_id", id, "err", err)
		}
	}
}

// refund sends one refund to Stripe and records the answer. Without an answer the
// attempt stays open, and the next pass asks again with the same key.
func (t *Timer) refund(ctx context.Context, refundID string) error {
	// Finish what was started, even when shutting down.
	ctx, cancel := context.WithTimeout(context.WithoutCancel(ctx), releaseTimeout)
	defer cancel()

	var key, piID string
	var amount int64
	err := t.db.QueryRow(ctx, "select refund_key, amount_cents, stripe_payment_intent_id from public.start_refund($1)", refundID).
		Scan(&key, &amount, &piID)
	if err != nil {
		return fmt.Errorf("start refund: %w", err)
	}

	const record = "select public.record_refund_result($1, $2, $3, $4, $5)"
	stripeRefundID, status, err := t.stripe.RefundPaymentIntent(ctx, piID, amount, key, "")
	if err != nil {
		if code, ok := stripeapi.DefiniteFailure(err); ok {
			if recordErr := t.exec(ctx, record, refundID, key, nil, "failed", code); recordErr != nil {
				return recordErr
			}
		}
		return err
	}
	return t.exec(ctx, record, refundID, key, stripeRefundID, status, nil)
}
