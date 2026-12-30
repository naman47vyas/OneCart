package holds

import (
	"context"
	"fmt"
	"log/slog"
	"time"

	"github.com/jackc/pgx/v5"

	"github.com/naman47vyas/OneCart/services/api/internal/stripeapi"
)

type pendingCapture struct {
	OrderID       string
	PiID          string
	Deadline      *time.Time
	PaymentStatus string
	StillDue      bool
}

func (t *Timer) captureAll(ctx context.Context) {
	queryCtx, cancel := context.WithTimeout(ctx, queryTimeout)
	defer cancel()
	rows, err := t.db.Query(queryCtx, `select order_id::text, stripe_payment_intent_id, capture_deadline, payment_status, still_due
		from public.orders_awaiting_capture()`)
	if err != nil {
		slog.Error("timer query failed", "function", "orders_awaiting_capture", "err", err)
		return
	}
	pending, err := pgx.CollectRows(rows, pgx.RowToStructByPos[pendingCapture])
	if err != nil {
		slog.Error("timer query failed", "function", "orders_awaiting_capture", "err", err)
		return
	}
	for _, p := range pending {
		if ctx.Err() != nil {
			return
		}
		if err := t.capture(ctx, p); err != nil {
			slog.Error("payment not captured, will retry", "order_id", p.OrderID, "object_id", p.PiID, "err", err)
		}
	}
}

// capture brings one order's payment to its end, as far as that is possible now. It
// asks Stripe first, because an earlier attempt may have gone through unnoticed.
func (t *Timer) capture(ctx context.Context, p pendingCapture) error {
	// Finish what was started, even when shutting down.
	ctx, cancel := context.WithTimeout(context.WithoutCancel(ctx), releaseTimeout)
	defer cancel()

	status := p.PaymentStatus
	if status != stripeapi.StatusCanceled {
		var err error
		if status, _, _, err = t.stripe.RetrievePaymentIntent(ctx, p.PiID); err != nil {
			return err
		}
	}

	switch {
	case status == stripeapi.StatusCanceled:
		if err := t.exec(ctx, "select public.record_payment_canceled($1)", p.PiID); err != nil {
			return err
		}
		return t.settleExpired(ctx, p)

	case status == stripeapi.StatusSucceeded:
		key, amount, err := t.startCapture(ctx, p.OrderID)
		if err != nil {
			return err
		}
		return t.exec(ctx, "select public.record_capture_succeeded($1, $2)", key, amount)

	case status != stripeapi.StatusRequiresCapture:
		return fmt.Errorf("PaymentIntent is unexpectedly %s", status)

	case !p.StillDue:
		// The order ended and the money was not taken. Close the attempt; the sweep
		// releases the hold on the next pass.
		key, _, err := t.startCapture(ctx, p.OrderID)
		if err != nil {
			return err
		}
		return t.exec(ctx, "select public.record_capture_failed($1, 'order_ended')", key)

	case p.Deadline != nil && !time.Now().Before(*p.Deadline):
		if err := Release(ctx, t.db, t.stripe, p.PiID); err != nil {
			return err
		}
		return t.settleExpired(ctx, p)
	}

	key, amount, err := t.startCapture(ctx, p.OrderID)
	if err != nil {
		return err
	}
	if _, err := t.stripe.CapturePaymentIntent(ctx, p.PiID, amount, key); err != nil {
		if code, ok := stripeapi.DefiniteFailure(err); ok {
			if recordErr := t.exec(ctx, "select public.record_capture_failed($1, $2)", key, code); recordErr != nil {
				return recordErr
			}
		}
		return err
	}
	return t.exec(ctx, "select public.record_capture_succeeded($1, $2)", key, amount)
}

func (t *Timer) startCapture(ctx context.Context, orderID string) (key string, amountCents int64, err error) {
	err = t.db.QueryRow(ctx, "select capture_key, amount_cents from public.start_capture($1)", orderID).Scan(&key, &amountCents)
	if err != nil {
		return "", 0, fmt.Errorf("start capture: %w", err)
	}
	return key, amountCents, nil
}

// settleExpired books the loss when the hold is gone. An order that already ended has
// nothing to settle.
func (t *Timer) settleExpired(ctx context.Context, p pendingCapture) error {
	if !p.StillDue {
		return nil
	}
	return t.exec(ctx, "select public.settle_expired_hold($1)", p.OrderID)
}

// exec calls a function that returns whether it changed anything.
func (t *Timer) exec(ctx context.Context, sql string, args ...any) error {
	var changed bool
	return t.db.QueryRow(ctx, sql, args...).Scan(&changed)
}
