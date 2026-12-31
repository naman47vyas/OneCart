package holds

import (
	"context"
	"fmt"
	"log/slog"
	"time"

	"github.com/jackc/pgx/v5"
)

const queryTimeout = 30 * time.Second

type database interface {
	queryRower
	Query(ctx context.Context, sql string, args ...any) (pgx.Rows, error)
}

// timerStripe is what the timer needs from Stripe on top of releasing holds.
type timerStripe interface {
	stripeClient
	CapturePaymentIntent(ctx context.Context, piID string, amountCents int64, idempotencyKey string) (status string, err error)
	RefundPaymentIntent(ctx context.Context, piID string, amountCents int64, idempotencyKey, reason string) (refundID, status string, err error)
}

// Timer cancels unpaid orders at their deadline, times out shops and customers that
// did not respond, cancels orders no driver claimed, ends handovers that did not
// happen in time, releases holds that are still waiting to be released, and takes the
// money for orders that are on their way, and sends refunds.
type Timer struct {
	db       database
	stripe   timerStripe
	interval time.Duration
}

func NewTimer(db database, stripe timerStripe, interval time.Duration) *Timer {
	return &Timer{db: db, stripe: stripe, interval: interval}
}

// Run makes one pass right away and then one per interval, until ctx is cancelled.
// A pass that takes longer than the interval delays the next one; two never overlap.
func (t *Timer) Run(ctx context.Context) {
	ticker := time.NewTicker(t.interval)
	defer ticker.Stop()
	first := true
	for {
		t.pass(ctx)
		if first {
			slog.Info("timer made its first pass", "interval", t.interval.String())
			first = false
		}
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
		}
	}
}

func (t *Timer) pass(ctx context.Context) {
	t.releaseHolds(ctx)
	t.captureAll(ctx)
	t.refundAll(ctx)
	t.expire(ctx, "notify_unanswered_refunds")
}

func (t *Timer) releaseHolds(ctx context.Context) {
	// Each PaymentIntent is tried once per pass. The sweep also lists the ones
	// that just failed; those wait for the next pass.
	tried := map[string]bool{}
	for _, source := range []string{"expire_unpaid_orders", "list_unreleased_holds"} {
		if source == "list_unreleased_holds" {
			// Before the sweep: an order with nothing left to deliver is cancelled
			// here, and its hold is then released in the same pass.
			t.expire(ctx, "expire_slice_responses")
			t.expire(ctx, "expire_confirmations")
			t.expire(ctx, "expire_driver_search")
			t.expire(ctx, "expire_handovers")
			t.expire(ctx, "expire_replacement_search")
			t.expire(ctx, "expire_deliveries")
		}
		piIDs, err := t.paymentIntents(ctx, source)
		if err != nil {
			slog.Error("timer query failed", "function", source, "err", err)
			continue
		}
		for _, piID := range piIDs {
			if ctx.Err() != nil {
				return // shutting down; the next start sweeps the rest
			}
			if tried[piID] {
				continue
			}
			tried[piID] = true
			if err := Release(ctx, t.db, t.stripe, piID); err != nil {
				slog.Error("hold not released, will retry", "object_id", piID, "source", source, "err", err)
			}
		}
	}
}

// expire runs a timeout job that needs nothing from Stripe.
func (t *Timer) expire(ctx context.Context, function string) {
	ctx, cancel := context.WithTimeout(ctx, queryTimeout)
	defer cancel()
	var expired int
	if err := t.db.QueryRow(ctx, "select count(*) from public."+function+"()").Scan(&expired); err != nil {
		slog.Error("timer query failed", "function", function, "err", err)
	}
}

// paymentIntents runs one of the two functions. It is committed when this returns,
// before any call to Stripe. An order that never got a PaymentIntent has nothing
// to cancel and is left out.
func (t *Timer) paymentIntents(ctx context.Context, function string) ([]string, error) {
	ctx, cancel := context.WithTimeout(ctx, queryTimeout)
	defer cancel()

	rows, err := t.db.Query(ctx, "select stripe_payment_intent_id from public."+function+"()")
	if err != nil {
		return nil, err
	}
	all, err := pgx.CollectRows(rows, pgx.RowTo[*string])
	if err != nil {
		return nil, fmt.Errorf("read rows: %w", err)
	}
	var piIDs []string
	for _, id := range all {
		if id != nil {
			piIDs = append(piIDs, *id)
		}
	}
	return piIDs, nil
}
