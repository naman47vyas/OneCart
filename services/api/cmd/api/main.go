package main

import (
	"context"
	"errors"
	"fmt"
	"log"
	"net"
	"net/http"
	"os/signal"
	"syscall"
	"time"

	"github.com/naman47vyas/OneCart/services/api/internal/auth"
	"github.com/naman47vyas/OneCart/services/api/internal/config"
	"github.com/naman47vyas/OneCart/services/api/internal/db"
	"github.com/naman47vyas/OneCart/services/api/internal/holds"
	"github.com/naman47vyas/OneCart/services/api/internal/httpapi"
	"github.com/naman47vyas/OneCart/services/api/internal/stripeapi"
)

const (
	readHeaderTimeout = 5 * time.Second
	shutdownTimeout   = 10 * time.Second
)

func main() {
	if err := run(); err != nil {
		log.Fatal(err)
	}
}

// run is separate from main so its defers still happen on an error: log.Fatal
// exits without running them.
func run() error {
	cfg, err := config.Load()
	if err != nil {
		return fmt.Errorf("load config: %w", err)
	}

	// ctx is cancelled on the first SIGINT or SIGTERM.
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()

	pool, err := db.Connect(ctx, cfg.DatabaseURL)
	if err != nil {
		return fmt.Errorf("connect to database: %w", err)
	}
	defer pool.Close()

	// Start even if this fails: webhooks do not need it, and it is tried again
	// when a token arrives.
	verifier := auth.New(cfg.SupabaseURL)
	verifier.Refresh(ctx)

	stripe := stripeapi.New(cfg.StripeSecretKey, cfg.StripeAPIURL)
	srv := &http.Server{
		Handler:           httpapi.NewServer(pool, verifier, stripe, cfg.StripeWebhookSecret).Routes(),
		ReadHeaderTimeout: readHeaderTimeout,
	}

	// Listen separately from Serve, so the log line is only printed once the
	// port is really ours.
	listener, err := net.Listen("tcp", fmt.Sprintf(":%d", cfg.Port))
	if err != nil {
		return fmt.Errorf("listen: %w", err)
	}
	log.Printf("listening on port %d", cfg.Port)

	timerDone := make(chan struct{})
	go func() {
		defer close(timerDone)
		holds.NewTimer(pool, stripe, cfg.TimerInterval).Run(ctx)
	}()

	serveErr := make(chan error, 1)
	go func() { serveErr <- srv.Serve(listener) }()

	select {
	case err := <-serveErr:
		// The server stopped without being asked to.
		return fmt.Errorf("serve: %w", err)
	case <-ctx.Done():
	}

	// A second signal now kills the process instead of waiting.
	stop()
	log.Print("shutting down")

	// ctx is already cancelled, so the shutdown needs a fresh one.
	shutdownCtx, cancel := context.WithTimeout(context.Background(), shutdownTimeout)
	defer cancel()
	if err := srv.Shutdown(shutdownCtx); err != nil {
		return fmt.Errorf("shut down: %w", err)
	}
	if err := <-serveErr; !errors.Is(err, http.ErrServerClosed) {
		return fmt.Errorf("serve: %w", err)
	}
	// Let the timer record the cancel it is in the middle of. If this runs out,
	// the attempt stays open and the next start picks it up.
	select {
	case <-timerDone:
	case <-shutdownCtx.Done():
		log.Print("timer did not finish in time")
	}
	return nil
}
