package stripeapi

import (
	"context"
	"errors"
	"fmt"
	"net/http"
	"time"

	"github.com/google/uuid"
	"github.com/stripe/stripe-go/v87"
)

// Client makes the Stripe calls. It never builds an idempotency key: the caller
// passes the one recorded in the database, so a retry reuses it.
//
// When Stripe answers with an error it is wrapped as *stripe.Error, so callers can
// read the decline code with errors.As. Only a card_error is a definite decline.
// After a timeout or a Stripe server error the outcome is unknown: Stripe may
// have done the work.
type Client struct {
	sc *stripe.Client
}

// New talks to Stripe, or to apiURL if it is not empty.
func New(secretKey, apiURL string) *Client {
	var cfg stripe.BackendConfig
	if apiURL != "" {
		cfg.URL = stripe.String(apiURL)
	}
	return newClient(secretKey, cfg)
}

func newClient(secretKey string, cfg stripe.BackendConfig) *Client {
	// Stripe's library would print every error in full, card and billing details
	// included. The caller logs what callError keeps.
	cfg.LeveledLogger = &stripe.LeveledLogger{Level: stripe.LevelNull}
	return &Client{sc: stripe.NewClient(secretKey, stripe.WithBackends(stripe.NewBackendsWithConfig(&cfg)))}
}

// callError is what every failed call returns. The text of a *stripe.Error is the
// whole response: the PaymentIntent, the card and the billing details. This one is
// safe to log, and errors.As still finds the *stripe.Error behind it.
type callError struct {
	action string
	piID   string // empty while there is none yet
	err    error
}

func (e *callError) Unwrap() error { return e.err }

func (e *callError) Error() string {
	where := e.action
	if e.piID != "" {
		where += " " + e.piID
	}
	var se *stripe.Error
	if !errors.As(e.err, &se) {
		return where + ": " + e.err.Error() // no answer from Stripe, for example a timeout
	}
	code := string(se.Code)
	if code == "" {
		code = string(se.Type)
	}
	return fmt.Sprintf("%s: %s: %s (request %s)", where, code, se.Msg, se.RequestID)
}

// CreatePaymentIntent makes an unconfirmed PaymentIntent. Nothing is held on the
// card until it is confirmed, and nothing is charged until it is captured.
func (c *Client) CreatePaymentIntent(ctx context.Context, amountCents int64, currency string, orderID uuid.UUID, idempotencyKey string) (piID string, err error) {
	params := &stripe.PaymentIntentCreateParams{
		Amount:        stripe.Int64(amountCents),
		Currency:      stripe.String(currency),
		CaptureMethod: stripe.String(string(stripe.PaymentIntentCaptureMethodManual)),
		// Without this Stripe offers every method enabled in the dashboard,
		// including ones that cannot place a hold.
		AllowedPaymentMethodTypes: []*string{stripe.String("card")},
		Metadata:                  map[string]string{"order_id": orderID.String()},
	}
	params.SetIdempotencyKey(idempotencyKey)

	pi, err := c.sc.V1PaymentIntents.Create(ctx, params)
	if err != nil {
		return "", &callError{"create PaymentIntent", "", err}
	}
	return pi.ID, nil
}

// ConfirmPaymentIntent asks the bank for the hold on the given card. The hold is
// in place only when the status is requires_capture. A decline is an error.
//
// requires_action means the bank wants the customer to approve the payment (3DS)
// and there is no hold yet. The customer's app finishes it with clientSecret,
// which must only go to that customer and never into a log.
func (c *Client) ConfirmPaymentIntent(ctx context.Context, piID, paymentMethodID, idempotencyKey string) (status, clientSecret string, err error) {
	params := &stripe.PaymentIntentConfirmParams{
		PaymentMethod: stripe.String(paymentMethodID),
	}
	params.SetIdempotencyKey(idempotencyKey)

	pi, err := c.sc.V1PaymentIntents.Confirm(ctx, piID, params)
	if err != nil {
		return "", "", &callError{"confirm PaymentIntent", piID, err}
	}
	return string(pi.Status), pi.ClientSecret, nil
}

// CapturePaymentIntent takes the money. It works once per PaymentIntent: Stripe
// releases whatever part of the hold is not captured.
func (c *Client) CapturePaymentIntent(ctx context.Context, piID string, amountCents int64, idempotencyKey string) (status string, err error) {
	params := &stripe.PaymentIntentCaptureParams{
		// Always sent. Without it Stripe captures the full hold.
		AmountToCapture: stripe.Int64(amountCents),
	}
	params.SetIdempotencyKey(idempotencyKey)

	pi, err := c.sc.V1PaymentIntents.Capture(ctx, piID, params)
	if err != nil {
		return "", &callError{"capture PaymentIntent", piID, err}
	}
	return string(pi.Status), nil
}

// Decline reports whether the bank said no, with Stripe's code and its message for
// the customer.
func Decline(err error) (code, message string, ok bool) {
	var se *stripe.Error
	if !errors.As(err, &se) || se.Type != stripe.ErrorTypeCard {
		return "", "", false
	}
	return string(se.Code), se.Msg, true
}

// Refused reports whether Stripe rejected the request itself, for example because
// the payment method does not exist. No bank was asked.
func Refused(err error) (code string, ok bool) {
	var se *stripe.Error
	if !errors.As(err, &se) || se.Type != stripe.ErrorTypeInvalidRequest ||
		(se.HTTPStatusCode != http.StatusBadRequest && se.HTTPStatusCode != http.StatusNotFound) ||
		se.Code == stripe.ErrorCodePaymentIntentUnexpectedState {
		return "", false
	}
	if se.Code != "" {
		return string(se.Code), true
	}
	return string(se.Type), true
}

// IsKeyReused reports whether the key was already used with other parameters.
func IsKeyReused(err error) bool {
	var se *stripe.Error
	return errors.As(err, &se) && se.Type == stripe.ErrorTypeIdempotency && se.HTTPStatusCode == http.StatusBadRequest
}

// IsUnexpectedState reports whether the PaymentIntent is in a status that does not
// allow the call, for example cancelling one that is already canceled.
func IsUnexpectedState(err error) bool {
	var se *stripe.Error
	return errors.As(err, &se) && se.Code == stripe.ErrorCodePaymentIntentUnexpectedState
}

// IsConflict reports whether another request got there first: the same key is
// still running, or the PaymentIntent has moved on.
func IsConflict(err error) bool {
	var se *stripe.Error
	return errors.As(err, &se) &&
		(se.HTTPStatusCode == http.StatusConflict || IsUnexpectedState(err) || IsKeyReused(err))
}

// AnsweredWithError reports whether Stripe itself answered with an error, and its
// code. Stripe saves that answer and replays it for the same key, server errors
// included. False means no answer, or that the first request with this key is
// still running, so the key has to be kept.
//
// Use it only where a repeat under a new key is harmless, such as a cancel. After
// a server error on a capture or refund, a new key could move the money twice.
func AnsweredWithError(err error) (code string, answered bool) {
	var se *stripe.Error
	if !errors.As(err, &se) || se.HTTPStatusCode == http.StatusConflict {
		return "", false
	}
	if se.Code != "" {
		return string(se.Code), true
	}
	return string(se.Type), true
}

// DefiniteFailure reports whether Stripe refused a call that moves money, so that
// nothing happened and a new key is safe. After a server error or a rate limit, while
// the first request is still running, or when the PaymentIntent has moved on, the
// outcome is unknown and the key has to be kept.
func DefiniteFailure(err error) (code string, ok bool) {
	var se *stripe.Error
	if !errors.As(err, &se) || se.HTTPStatusCode < 400 || se.HTTPStatusCode > 499 ||
		se.HTTPStatusCode == http.StatusTooManyRequests || IsConflict(err) {
		return "", false
	}
	if se.Code != "" {
		return string(se.Code), true
	}
	return string(se.Type), true
}

// CancelPaymentIntent releases the hold, if there is one.
func (c *Client) CancelPaymentIntent(ctx context.Context, piID, idempotencyKey string) error {
	params := &stripe.PaymentIntentCancelParams{}
	params.SetIdempotencyKey(idempotencyKey)

	if _, err := c.sc.V1PaymentIntents.Cancel(ctx, piID, params); err != nil {
		return &callError{"cancel PaymentIntent", piID, err}
	}
	return nil
}

// RefundPaymentIntent returns captured money. Stripe only accepts duplicate,
// fraudulent or requested_by_customer as the reason; an empty one is not sent.
// The status can still change later, from succeeded to failed included.
func (c *Client) RefundPaymentIntent(ctx context.Context, piID string, amountCents int64, idempotencyKey, reason string) (refundID, status string, err error) {
	params := &stripe.RefundCreateParams{
		PaymentIntent: stripe.String(piID),
		// Always sent. Without it Stripe refunds everything that is left.
		Amount: stripe.Int64(amountCents),
	}
	if reason != "" {
		params.Reason = stripe.String(reason)
	}
	params.SetIdempotencyKey(idempotencyKey)

	refund, err := c.sc.V1Refunds.Create(ctx, params)
	if err != nil {
		return "", "", &callError{"refund PaymentIntent", piID, err}
	}
	return refund.ID, string(refund.Status), nil
}

// RetrievePaymentIntent reads the current state, to settle an unknown outcome.
// captureBefore is when the hold expires, and is the zero time if Stripe reports
// none, for example before any hold. It changes nothing, so it takes no
// idempotency key.
func (c *Client) RetrievePaymentIntent(ctx context.Context, piID string) (status string, amountCapturableCents int64, captureBefore time.Time, err error) {
	params := &stripe.PaymentIntentRetrieveParams{}
	// The expiry is on the charge, which Stripe sends as a bare ID unless asked.
	params.AddExpand("latest_charge")

	pi, err := c.sc.V1PaymentIntents.Retrieve(ctx, piID, params)
	if err != nil {
		return "", 0, time.Time{}, &callError{"retrieve PaymentIntent", piID, err}
	}
	if ch := pi.LatestCharge; ch != nil && ch.PaymentMethodDetails != nil &&
		ch.PaymentMethodDetails.Card != nil && ch.PaymentMethodDetails.Card.CaptureBefore > 0 {
		captureBefore = time.Unix(ch.PaymentMethodDetails.Card.CaptureBefore, 0)
	}
	return string(pi.Status), pi.AmountCapturable, captureBefore, nil
}
