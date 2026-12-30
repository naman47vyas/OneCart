package httpapi

import (
	"context"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net/http"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgconn"

	"github.com/naman47vyas/OneCart/services/api/internal/stripeapi"
)

const (
	maxWebhookBody = 1 << 20
	webhookTimeout = 15 * time.Second
	cancelTimeout  = 15 * time.Second
)

// paymentState is what Stripe says about a PaymentIntent right now. An event can
// be old by the time it arrives.
type paymentState struct {
	status          string
	capturableCents int64
	captureBefore   time.Time
}

// handleStripeWebhook answers 200 once the event is stored, and 500 when Stripe
// should send it again.
func (s *Server) handleStripeWebhook(w http.ResponseWriter, r *http.Request) {
	// The signature covers the exact bytes, so read them before anything else.
	body, err := io.ReadAll(http.MaxBytesReader(w, r.Body, maxWebhookBody))
	if err != nil {
		http.Error(w, "cannot read body", http.StatusBadRequest)
		return
	}
	event, err := stripeapi.ParseEvent(body, r.Header.Get("Stripe-Signature"), s.webhookSecret)
	if err != nil {
		slog.Warn("webhook refused", "err", err)
		http.Error(w, "invalid webhook", http.StatusBadRequest)
		return
	}

	ctx, cancel := context.WithTimeout(r.Context(), webhookTimeout)
	defer cancel()

	// Stripe is never called inside a transaction, so read its state first.
	var state paymentState
	if event.Type == stripeapi.EventHoldPlaced || event.Type == stripeapi.EventPaymentFailed {
		state.status, state.capturableCents, state.captureBefore, err = s.stripe.RetrievePaymentIntent(ctx, event.ObjectID)
		if err != nil {
			s.retryLater(w, event, err)
			return
		}
	}

	cancelHold, err := s.recordAndApply(ctx, event, body, state)
	if err != nil {
		s.retryLater(w, event, err)
		return
	}

	// Committed. From here on Stripe must not resend: it would be a duplicate.
	if cancelHold {
		s.releaseHold(r.Context(), event)
	}
	w.WriteHeader(http.StatusOK)
}

func (s *Server) retryLater(w http.ResponseWriter, event stripeapi.Event, err error) {
	slog.Error("webhook failed, Stripe will retry",
		"event_id", event.ID, "event_type", event.Type, "object_id", event.ObjectID, "err", err)
	http.Error(w, "try again", http.StatusInternalServerError)
}

// recordAndApply stores the event and applies it in one transaction. An error
// means nothing was stored and the event should be sent again.
func (s *Server) recordAndApply(ctx context.Context, event stripeapi.Event, body []byte, state paymentState) (cancelHold bool, err error) {
	tx, err := s.db.Begin(ctx)
	if err != nil {
		return false, fmt.Errorf("begin: %w", err)
	}
	// Does nothing after a commit. Not ctx, which may be what failed.
	defer tx.Rollback(context.WithoutCancel(ctx))

	var isNew bool
	err = tx.QueryRow(ctx, "select public.record_stripe_event($1, $2, $3, $4, $5)",
		event.ID, event.Type, event.OccurredAt, event.ObjectID, string(body)).Scan(&isNew)
	if err != nil {
		return false, fmt.Errorf("record event: %w", err)
	}
	if !isNew {
		return false, nil
	}

	// A Begin inside a transaction is a savepoint. An SQL error aborts everything
	// since the last one, so without it a permanent error would lose the event.
	savepoint, err := tx.Begin(ctx)
	if err != nil {
		return false, fmt.Errorf("savepoint: %w", err)
	}
	cancelHold, err = applyEvent(ctx, savepoint, event, state)
	switch {
	case err == nil:
		if err := savepoint.Commit(ctx); err != nil {
			return false, fmt.Errorf("release savepoint: %w", err)
		}
	case isPermanent(err):
		if err := savepoint.Rollback(ctx); err != nil {
			return false, fmt.Errorf("roll back to savepoint: %w", err)
		}
		// The stored payload is how this gets reprocessed.
		slog.Error("webhook stored but not applied",
			"event_id", event.ID, "event_type", event.Type, "object_id", event.ObjectID, "err", err)
	default:
		return false, err
	}

	if err := tx.Commit(ctx); err != nil {
		return false, fmt.Errorf("commit: %w", err)
	}
	return cancelHold, nil
}

// applyEvent makes the change the event calls for. cancelHold means the hold came
// too late and must be released at Stripe after the commit.
func applyEvent(ctx context.Context, tx pgx.Tx, event stripeapi.Event, state paymentState) (cancelHold bool, err error) {
	switch event.Type {
	case stripeapi.EventHoldPlaced:
		// Sent with or without 3DS; both end up here.
		if state.status != stripeapi.StatusRequiresCapture {
			return false, nil
		}
		var captureBefore *time.Time
		if !state.captureBefore.IsZero() {
			captureBefore = &state.captureBefore
		}
		var result string
		err := tx.QueryRow(ctx, "select public.record_authorization_succeeded($1, $2, $3)",
			event.ObjectID, state.capturableCents, captureBefore).Scan(&result)
		if err != nil {
			return false, fmt.Errorf("record hold: %w", err)
		}
		return result == "cancel_hold", nil

	case stripeapi.EventPaymentFailed:
		if stripeapi.IsAuthorizeKey(event.IdempotencyKey) {
			_, err := tx.Exec(ctx, "select public.record_authorization_failed($1, $2, $3)",
				event.IdempotencyKey, event.ErrorCode, event.DeclineReason)
			if err != nil {
				return false, fmt.Errorf("record decline: %w", err)
			}
			return false, nil
		}
		// Without our key it is a bank challenge finished in the customer's app.
		// Any other status means a newer card is already being tried, and this
		// event must not close that attempt.
		if state.status != stripeapi.StatusRequiresPaymentMethod {
			return false, nil
		}
		_, err := tx.Exec(ctx, "select public.record_open_authorization_failed($1, $2, $3)",
			event.ObjectID, event.ErrorCode, event.DeclineReason)
		if err != nil {
			return false, fmt.Errorf("record failed challenge: %w", err)
		}
		return false, nil

	case stripeapi.EventPaymentCanceled:
		if _, err := tx.Exec(ctx, "select public.record_payment_canceled($1)", event.ObjectID); err != nil {
			return false, fmt.Errorf("record cancellation: %w", err)
		}
		return false, nil
	}
	return false, nil
}

// isPermanent reports whether a retry can never help. P0001 is what our SQL
// functions raise when they refuse: unknown PaymentIntent, unknown attempt, wrong
// amount, already captured. Everything else is retried, unexpected errors
// included, so a bug costs time and not an event.
func isPermanent(err error) bool {
	var pgErr *pgconn.PgError
	return errors.As(err, &pgErr) && pgErr.Code == "P0001"
}

// releaseHold cancels a hold that came too late. If it fails the event is already
// stored, so Stripe's retry would be skipped: the release sweep has to catch it.
// The key comes from SQL, which records every attempt, so the sweep reuses it
// after no answer and gets a new one after a failure.
func (s *Server) releaseHold(ctx context.Context, event stripeapi.Event) {
	// Finish even if Stripe hangs up on the webhook request.
	ctx, cancel := context.WithTimeout(context.WithoutCancel(ctx), cancelTimeout)
	defer cancel()

	err := func() error {
		var key *string
		if err := s.db.QueryRow(ctx, "select public.start_cancellation($1)", event.ObjectID).Scan(&key); err != nil {
			return fmt.Errorf("start cancellation: %w", err)
		}
		if key == nil {
			return nil // already canceled
		}
		if err := s.stripe.CancelPaymentIntent(ctx, event.ObjectID, *key); err != nil {
			if code, answered := stripeapi.AnsweredWithError(err); answered {
				var recorded bool
				recordErr := s.db.QueryRow(ctx, "select public.record_cancellation_failed($1, $2)", *key, code).Scan(&recorded)
				return errors.Join(err, recordErr)
			}
			return err
		}
		var recorded bool
		return s.db.QueryRow(ctx, "select public.record_payment_canceled($1)", event.ObjectID).Scan(&recorded)
	}()
	if err != nil {
		slog.Error("late hold not released",
			"event_id", event.ID, "object_id", event.ObjectID, "err", err)
	}
}
