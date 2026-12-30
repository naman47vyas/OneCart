// Package httpapi holds the HTTP handlers.
package httpapi

import (
	"context"
	"log"
	"net/http"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgconn"
	"github.com/jackc/pgx/v5/pgxpool"
)

const healthTimeout = 2 * time.Second

// database is the part of the pool the handlers use. Tests pass a transaction
// that is rolled back at the end.
type database interface {
	Begin(ctx context.Context) (pgx.Tx, error)
	QueryRow(ctx context.Context, sql string, args ...any) pgx.Row
	Exec(ctx context.Context, sql string, args ...any) (pgconn.CommandTag, error)
}

// stripeClient is the part of stripeapi.Client the handlers use.
type stripeClient interface {
	CreatePaymentIntent(ctx context.Context, amountCents int64, currency string, orderID uuid.UUID, idempotencyKey string) (piID string, err error)
	ConfirmPaymentIntent(ctx context.Context, piID, paymentMethodID, idempotencyKey string) (status, clientSecret string, err error)
	RetrievePaymentIntent(ctx context.Context, piID string) (status string, amountCapturableCents int64, captureBefore time.Time, err error)
	CancelPaymentIntent(ctx context.Context, piID, idempotencyKey string) error
}

// authenticator turns a login token into a user ID. See auth.Verifier.
type authenticator interface {
	UserID(ctx context.Context, token string) (uuid.UUID, error)
}

type Server struct {
	pool          *pgxpool.Pool // for /healthz
	db            database
	auth          authenticator
	stripe        stripeClient
	webhookSecret string
}

func NewServer(pool *pgxpool.Pool, auth authenticator, stripe stripeClient, webhookSecret string) *Server {
	return &Server{pool: pool, db: pool, auth: auth, stripe: stripe, webhookSecret: webhookSecret}
}

func (s *Server) Routes() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("GET /healthz", s.handleHealthz)
	mux.HandleFunc("POST /orders/{id}/pay", s.handlePay)
	mux.HandleFunc("POST /webhooks/stripe", s.handleStripeWebhook)
	return mux
}

func (s *Server) handleHealthz(w http.ResponseWriter, r *http.Request) {
	ctx, cancel := context.WithTimeout(r.Context(), healthTimeout)
	defer cancel()

	if err := s.pool.Ping(ctx); err != nil {
		// The cause goes to the log only; the endpoint is public.
		log.Printf("healthz: %v", err)
		http.Error(w, "database unavailable", http.StatusServiceUnavailable)
		return
	}
	w.Header().Set("Content-Type", "application/json")
	w.Write([]byte(`{"status":"ok"}`))
}
