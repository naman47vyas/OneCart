package stripeapi

import (
	"encoding/json"
	"fmt"
	"strings"
	"time"

	"github.com/stripe/stripe-go/v87/webhook"
)

// The events the service acts on. Others are stored and ignored.
const (
	EventHoldPlaced      = "payment_intent.amount_capturable_updated"
	EventPaymentFailed   = "payment_intent.payment_failed"
	EventPaymentCanceled = "payment_intent.canceled"
	EventRefundUpdated   = "refund.updated"
	EventRefundFailed    = "refund.failed"
)

// PaymentIntent statuses the service checks for.
const (
	StatusRequiresPaymentMethod = "requires_payment_method"
	StatusRequiresAction        = "requires_action"
	StatusRequiresCapture       = "requires_capture"
	StatusCanceled              = "canceled"
	StatusSucceeded             = "succeeded"
)

// Event is the part of a Stripe webhook this service uses.
type Event struct {
	ID         string
	Type       string
	OccurredAt time.Time
	// The PaymentIntent's or refund's ID.
	ObjectID string
	// The object's status when the event was made.
	Status string
	// The key of the API request that caused the event. Not ours if the
	// customer's app made that request, and empty if no request did.
	IdempotencyKey string
	// Why the payment or refund failed.
	ErrorCode     string
	DeclineReason string
}

// ParseEvent checks the signature on the raw body, then reads the event.
func ParseEvent(body []byte, signatureHeader, secret string) (Event, error) {
	// The endpoint's API version is set at Stripe and can differ from the SDK's.
	// The few fields read here do not depend on it, and current state is always
	// fetched through the SDK.
	raw, err := webhook.ConstructEventWithOptions(body, signatureHeader, secret,
		webhook.ConstructEventOptions{IgnoreAPIVersionMismatch: true})
	if err != nil {
		return Event{}, fmt.Errorf("verify webhook: %w", err)
	}

	event := Event{ID: raw.ID, Type: string(raw.Type), OccurredAt: time.Unix(raw.Created, 0)}
	if raw.Request != nil {
		event.IdempotencyKey = raw.Request.IdempotencyKey
	}
	if raw.Data == nil {
		return event, nil
	}

	var object struct {
		ID               string `json:"id"`
		Status           string `json:"status"`
		FailureReason    string `json:"failure_reason"`
		LastPaymentError struct {
			Code    string `json:"code"`
			Message string `json:"message"`
		} `json:"last_payment_error"`
	}
	if err := json.Unmarshal(raw.Data.Raw, &object); err != nil {
		return Event{}, fmt.Errorf("read event %s: %w", event.ID, err)
	}
	event.ObjectID = object.ID
	event.Status = object.Status
	event.ErrorCode = object.LastPaymentError.Code
	if object.FailureReason != "" {
		event.ErrorCode = object.FailureReason
	}
	event.DeclineReason = object.LastPaymentError.Message
	return event, nil
}

// IsAuthorizeKey tells our own authorize keys from ones the customer's app made.
func IsAuthorizeKey(key string) bool {
	return strings.HasPrefix(key, "order-") && strings.Contains(key, "-authorize-")
}
