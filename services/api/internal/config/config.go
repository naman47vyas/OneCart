// Package config reads the service's settings from environment variables.
package config

import (
	"errors"
	"fmt"
	"os"
	"strconv"
	"strings"
	"time"
)

const (
	defaultPort          = 8080
	defaultTimerInterval = time.Minute
)

type Config struct {
	DatabaseURL         string
	Port                int
	SupabaseURL         string // no trailing slash, exactly as in the tokens' iss
	StripeSecretKey     string
	StripeAPIURL        string // empty for Stripe itself; the demo's stand-in otherwise
	StripeWebhookSecret string
	TimerInterval       time.Duration
}

func Load() (Config, error) {
	cfg := Config{
		DatabaseURL:         os.Getenv("DATABASE_URL"),
		Port:                defaultPort,
		SupabaseURL:         strings.TrimRight(os.Getenv("SUPABASE_URL"), "/"),
		StripeSecretKey:     os.Getenv("STRIPE_SECRET_KEY"),
		StripeAPIURL:        os.Getenv("STRIPE_API_URL"),
		StripeWebhookSecret: os.Getenv("STRIPE_WEBHOOK_SECRET"),
		TimerInterval:       defaultTimerInterval,
	}

	if cfg.DatabaseURL == "" {
		return Config{}, errors.New("DATABASE_URL is required")
	}
	if cfg.SupabaseURL == "" {
		return Config{}, errors.New("SUPABASE_URL is required")
	}
	if cfg.StripeSecretKey == "" {
		return Config{}, errors.New("STRIPE_SECRET_KEY is required")
	}
	// A stand-in says yes to everything, so it must never sit behind a live key.
	if cfg.StripeAPIURL != "" && !strings.HasPrefix(cfg.StripeSecretKey, "sk_test_") {
		return Config{}, errors.New("STRIPE_API_URL needs a test mode STRIPE_SECRET_KEY")
	}
	if cfg.StripeWebhookSecret == "" {
		return Config{}, errors.New("STRIPE_WEBHOOK_SECRET is required")
	}

	if raw := os.Getenv("PORT"); raw != "" {
		port, err := strconv.Atoi(raw)
		if err != nil || port < 1 || port > 65535 {
			return Config{}, fmt.Errorf("PORT must be a number from 1 to 65535, got %q", raw)
		}
		cfg.Port = port
	}

	if raw := os.Getenv("TIMER_INTERVAL"); raw != "" {
		interval, err := time.ParseDuration(raw)
		if err != nil || interval < time.Second {
			return Config{}, fmt.Errorf("TIMER_INTERVAL must be a duration of at least 1s, such as 60s, got %q", raw)
		}
		cfg.TimerInterval = interval
	}

	return cfg, nil
}
