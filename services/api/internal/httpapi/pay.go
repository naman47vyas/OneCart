package httpapi

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"log/slog"
	"net/http"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5/pgconn"

	"github.com/naman47vyas/OneCart/services/api/internal/auth"
	"github.com/naman47vyas/OneCart/services/api/internal/stripeapi"
)

const (
	maxPayBody = 4 << 10
	payTimeout = 45 * time.Second
	currency   = "usd"
)

type payResponse struct {
	Status       string `json:"status"` // authorized, requires_action or declined
	ClientSecret string `json:"client_secret,omitempty"`
	Message      string `json:"message,omitempty"`
}

// httpError is a refusal the caller is told about.
type httpError struct {
	code    int
	message string
}

func (e *httpError) Error() string { return e.message }

var (
	errOrderNotFound    = &httpError{http.StatusNotFound, "order not found"}
	errNotPayable       = &httpError{http.StatusConflict, "this order is not awaiting payment"}
	errUnsettled        = &httpError{http.StatusConflict, "an earlier payment attempt is still being processed, try again shortly"}
	errBadPaymentMethod = &httpError{http.StatusBadRequest, "this payment method cannot be used"}
)

func (s *Server) handlePay(w http.ResponseWriter, r *http.Request) {
	token, ok := strings.CutPrefix(r.Header.Get("Authorization"), "Bearer ")
	if !ok {
		writeError(w, http.StatusUnauthorized, "a login token is required")
		return
	}
	userID, err := s.auth.UserID(r.Context(), token)
	if errors.Is(err, auth.ErrNoKeys) {
		writeError(w, http.StatusServiceUnavailable, "logins cannot be checked right now, try again shortly")
		return
	}
	if err != nil {
		writeError(w, http.StatusUnauthorized, "invalid login token")
		return
	}

	orderID, err := uuid.Parse(r.PathValue("id"))
	if err != nil {
		writeError(w, http.StatusNotFound, errOrderNotFound.message)
		return
	}
	var body struct {
		PaymentMethodID string `json:"payment_method_id"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, maxPayBody)).Decode(&body); err != nil {
		writeError(w, http.StatusBadRequest, "the body must be JSON")
		return
	}
	if !strings.HasPrefix(body.PaymentMethodID, "pm_") {
		writeError(w, http.StatusBadRequest, "payment_method_id is required")
		return
	}

	// Once started, finish even if the customer hangs up, so the result is recorded.
	ctx, cancel := context.WithTimeout(context.WithoutCancel(r.Context()), payTimeout)
	defer cancel()

	result, err := s.pay(ctx, orderID, userID, body.PaymentMethodID)
	var refusal *httpError
	switch {
	case err == nil:
		writeJSON(w, http.StatusOK, result)
	case errors.As(err, &refusal):
		writeError(w, refusal.code, refusal.message)
	default:
		// The outcome may be unknown. The attempt keeps its key, so trying again
		// cannot place a second hold.
		slog.Error("payment not settled", "order_id", orderID, "err", err)
		writeError(w, http.StatusServiceUnavailable, "the payment could not be completed right now, try again")
	}
}

// attempt is what start_authorization hands out.
type attempt struct {
	paymentID   string
	amountCents int64
	key         string
	piID        *string // nil until the PaymentIntent exists
}

func (s *Server) startAuthorization(ctx context.Context, orderID, userID uuid.UUID) (attempt, error) {
	var a attempt
	err := s.db.QueryRow(ctx, `select payment_id::text, amount_cents, idempotency_key, stripe_payment_intent_id
		from public.start_authorization($1, $2)`, orderID.String(), userID.String()).
		Scan(&a.paymentID, &a.amountCents, &a.key, &a.piID)

	var pgErr *pgconn.PgError
	if errors.As(err, &pgErr) {
		switch pgErr.Code {
		case "42501": // no such order, or someone else's: the caller cannot tell which
			return a, errOrderNotFound
		case "P0001":
			return a, errNotPayable
		}
	}
	if err != nil {
		return a, fmt.Errorf("start authorization: %w", err)
	}
	return a, nil
}

// pay places the hold for an order. Every step can be repeated after a crash or a
// timeout without placing a second one.
func (s *Server) pay(ctx context.Context, orderID, userID uuid.UUID, paymentMethodID string) (payResponse, error) {
	a, err := s.startAuthorization(ctx, orderID, userID)
	if err != nil {
		return payResponse{}, err
	}

	var piStatus string
	if a.piID == nil {
		piID, err := s.stripe.CreatePaymentIntent(ctx, a.amountCents, currency, orderID, stripeapi.CreateKey(orderID))
		if err != nil {
			return payResponse{}, err
		}
		// Saved before confirming, or a hold could exist that we know nothing about.
		if _, err := s.db.Exec(ctx, "select public.save_payment_intent($1, $2)", a.paymentID, piID); err != nil {
			return payResponse{}, fmt.Errorf("save PaymentIntent: %w", err)
		}
		a.piID = &piID
	} else {
		piStatus, _, _, err = s.stripe.RetrievePaymentIntent(ctx, *a.piID)
		if err != nil {
			return payResponse{}, err
		}
		switch piStatus {
		case stripeapi.StatusRequiresCapture:
			// An earlier attempt went through. The webhook opens the order.
			return payResponse{Status: "authorized"}, nil
		case stripeapi.StatusCanceled:
			return payResponse{}, errNotPayable
		}
	}

	status, secret, err := s.stripe.ConfirmPaymentIntent(ctx, *a.piID, paymentMethodID, a.key)
	if stripeapi.IsKeyReused(err) {
		// Same key, different card. The earlier attempt may only be closed if it
		// is a bank challenge the customer left; otherwise its result is unknown.
		if piStatus != stripeapi.StatusRequiresAction {
			return payResponse{}, errUnsettled
		}
		if _, err := s.db.Exec(ctx, "select public.abandon_authorization($1)", a.key); err != nil {
			return payResponse{}, fmt.Errorf("abandon challenge: %w", err)
		}
		if a, err = s.startAuthorization(ctx, orderID, userID); err != nil {
			return payResponse{}, err
		}
		status, secret, err = s.stripe.ConfirmPaymentIntent(ctx, *a.piID, paymentMethodID, a.key)
	}
	if err != nil {
		return s.confirmFailed(ctx, a, err)
	}

	switch status {
	case stripeapi.StatusRequiresCapture:
		return s.holdPlaced(ctx, *a.piID)
	case stripeapi.StatusRequiresAction:
		return payResponse{Status: "requires_action", ClientSecret: secret}, nil
	}
	return payResponse{}, fmt.Errorf("PaymentIntent %s is unexpectedly %s", *a.piID, status)
}

// confirmFailed records a definite failure, which frees the next attempt number.
// After anything else the outcome is unknown and the attempt stays open.
func (s *Server) confirmFailed(ctx context.Context, a attempt, err error) (payResponse, error) {
	fail := func(code, reason string) error {
		if _, err := s.db.Exec(ctx, "select public.record_authorization_failed($1, $2, $3)", a.key, code, reason); err != nil {
			return fmt.Errorf("record failure: %w", err)
		}
		return nil
	}
	if code, message, ok := stripeapi.Decline(err); ok {
		if err := fail(code, message); err != nil {
			return payResponse{}, err
		}
		return payResponse{Status: "declined", Message: message}, nil
	}
	if code, ok := stripeapi.Refused(err); ok {
		slog.Warn("payment method refused", "key", a.key, "err", err)
		if err := fail(code, errBadPaymentMethod.message); err != nil {
			return payResponse{}, err
		}
		return payResponse{}, errBadPaymentMethod
	}
	if stripeapi.IsConflict(err) {
		return payResponse{}, errUnsettled
	}
	return payResponse{}, err
}

// holdPlaced opens the order. The webhook does the same; whichever is second
// changes nothing.
func (s *Server) holdPlaced(ctx context.Context, piID string) (payResponse, error) {
	_, capturable, captureBefore, err := s.stripe.RetrievePaymentIntent(ctx, piID)
	if err != nil {
		return payResponse{}, err
	}
	var result string
	err = s.db.QueryRow(ctx, "select public.record_authorization_succeeded($1, $2, $3)",
		piID, capturable, timeOrNil(captureBefore)).Scan(&result)
	if err != nil {
		return payResponse{}, fmt.Errorf("record hold: %w", err)
	}
	if result == "cancel_hold" {
		// The payment deadline passed while the bank was answering.
		s.releaseHold(ctx, stripeapi.Event{ObjectID: piID})
		return payResponse{}, errNotPayable
	}
	return payResponse{Status: "authorized"}, nil
}

func timeOrNil(t time.Time) *time.Time {
	if t.IsZero() {
		return nil
	}
	return &t
}

func writeJSON(w http.ResponseWriter, code int, v any) {
	w.Header().Set("Content-Type", "application/json")
	w.Header().Set("Cache-Control", "no-store")
	w.WriteHeader(code)
	json.NewEncoder(w).Encode(v)
}

func writeError(w http.ResponseWriter, code int, message string) {
	writeJSON(w, code, map[string]string{"error": message})
}
