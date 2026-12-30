// Package stripeapi wraps the calls this service makes to Stripe.
package stripeapi

import (
	"fmt"

	"github.com/google/uuid"
)

// Idempotency keys, one format per action. N is the attempt number, from 1:
//
//	order-<order id>-create-1
//	order-<order id>-authorize-<N>
//	order-<order id>-capture-<N>
//	order-<order id>-cancel-<N>
//	refund-<refund id>-attempt-<N>
//
// An unknown outcome is retried with the same N. Only a definite failure moves
// on to N+1, because Stripe replays its saved answer for a key it has seen.
//
// SQL writes the same keys into payment_attempts and refund_attempts, so a
// format can only change in both places together.

// CreateKey is fixed: an order gets one PaymentIntent, for good. It is not an
// attempt, so nothing is written to payment_attempts for it.
func CreateKey(orderID uuid.UUID) string {
	return fmt.Sprintf("order-%s-create-1", orderID)
}

// AuthorizeKey must match the key built by start_authorization in SQL.
func AuthorizeKey(orderID uuid.UUID, attempt int) string {
	return fmt.Sprintf("order-%s-authorize-%d", orderID, attempt)
}

func CaptureKey(orderID uuid.UUID, attempt int) string {
	return fmt.Sprintf("order-%s-capture-%d", orderID, attempt)
}

func CancelKey(orderID uuid.UUID, attempt int) string {
	return fmt.Sprintf("order-%s-cancel-%d", orderID, attempt)
}

// RefundKey uses the refund's ID, not the order's: one order can have several
// refunds, and each has its own attempts.
func RefundKey(refundID uuid.UUID, attempt int) string {
	return fmt.Sprintf("refund-%s-attempt-%d", refundID, attempt)
}
