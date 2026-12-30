// Package auth checks the login tokens that Supabase issues.
package auth

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net/http"
	"strings"
	"sync"
	"time"

	"github.com/MicahParks/jwkset"
	"github.com/MicahParks/keyfunc/v3"
	"github.com/golang-jwt/jwt/v5"
	"github.com/google/uuid"
)

const (
	// At most one fetch in this time, however many tokens name an unknown key.
	fetchCooldown = 30 * time.Second
	// Fetch again after this, so a revoked key stops working.
	keysMaxAge   = 10 * time.Minute
	fetchTimeout = 5 * time.Second
	maxKeysBody  = 1 << 20
)

var (
	ErrInvalidToken = errors.New("invalid token")
	// ErrNoKeys means no token can be checked right now. It says nothing about
	// the token.
	ErrNoKeys = errors.New("signing keys are not available")
)

// Verifier checks tokens locally with Supabase's public keys.
type Verifier struct {
	issuer string
	now    func() time.Time // replaced in tests

	mu        sync.Mutex
	keys      keyfunc.Keyfunc // nil until the first fetch succeeds
	keysAt    time.Time
	lastFetch time.Time
}

func New(supabaseURL string) *Verifier {
	return &Verifier{issuer: strings.TrimRight(supabaseURL, "/") + "/auth/v1", now: time.Now}
}

// UserID returns the user the token was issued to. It fails with ErrInvalidToken
// or ErrNoKeys.
func (v *Verifier) UserID(ctx context.Context, token string) (uuid.UUID, error) {
	var claims jwt.RegisteredClaims
	_, err := jwt.ParseWithClaims(token, &claims,
		func(t *jwt.Token) (any, error) { return v.key(ctx, t) },
		// Public key algorithms only. This refuses alg none and HS256.
		jwt.WithValidMethods([]string{"ES256", "RS256"}),
		jwt.WithIssuer(v.issuer),
		jwt.WithAudience("authenticated"),
		jwt.WithExpirationRequired(),
		jwt.WithTimeFunc(v.now),
	)
	if errors.Is(err, ErrNoKeys) {
		return uuid.Nil, ErrNoKeys
	}
	if err != nil {
		return uuid.Nil, fmt.Errorf("%w: %w", ErrInvalidToken, err)
	}
	id, err := uuid.Parse(claims.Subject)
	if err != nil {
		return uuid.Nil, fmt.Errorf("%w: sub: %w", ErrInvalidToken, err)
	}
	return id, nil
}

func (v *Verifier) key(ctx context.Context, t *jwt.Token) (any, error) {
	keys, stale := v.current()
	if stale && v.Refresh(ctx) {
		keys, _ = v.current()
	}
	if keys == nil {
		return nil, ErrNoKeys
	}
	key, err := keys.Keyfunc(t)
	if errors.Is(err, jwkset.ErrKeyNotFound) && v.Refresh(ctx) {
		// Supabase may have started using a new key.
		keys, _ = v.current()
		key, err = keys.Keyfunc(t)
	}
	return key, err
}

func (v *Verifier) current() (keys keyfunc.Keyfunc, stale bool) {
	v.mu.Lock()
	defer v.mu.Unlock()
	return v.keys, v.keys == nil || v.now().Sub(v.keysAt) > keysMaxAge
}

// Refresh fetches the keys, unless that was already tried within the cooldown. It
// never waits for the cooldown or for another request's fetch. After a failure the
// old keys stay in use. Returns whether new keys were loaded.
func (v *Verifier) Refresh(ctx context.Context) bool {
	v.mu.Lock()
	if !v.lastFetch.IsZero() && v.now().Sub(v.lastFetch) < fetchCooldown {
		v.mu.Unlock()
		return false
	}
	v.lastFetch = v.now()
	v.mu.Unlock()

	// Everyone uses the result, so one caller hanging up must not stop it.
	ctx, cancel := context.WithTimeout(context.WithoutCancel(ctx), fetchTimeout)
	defer cancel()
	keys, err := fetchKeys(ctx, v.issuer+"/.well-known/jwks.json")
	if err != nil {
		slog.Error("cannot fetch signing keys", "err", err)
		return false
	}

	v.mu.Lock()
	defer v.mu.Unlock()
	v.keys, v.keysAt = keys, v.now()
	return true
}

func fetchKeys(ctx context.Context, url string) (keyfunc.Keyfunc, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, url, nil)
	if err != nil {
		return nil, err
	}
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("%s answered %s", url, resp.Status)
	}
	body, err := io.ReadAll(io.LimitReader(resp.Body, maxKeysBody))
	if err != nil {
		return nil, err
	}
	return keyfunc.NewJWKSetJSON(json.RawMessage(body))
}
