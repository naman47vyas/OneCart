package auth

import (
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"encoding/base64"
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/golang-jwt/jwt/v5"
	"github.com/google/uuid"
)

const userID = "00000000-0000-4000-8000-00000000000a"

// supabase serves public keys the way Supabase Auth does and signs tokens.
type supabase struct {
	*httptest.Server
	mu      sync.Mutex
	keys    map[string]*ecdsa.PrivateKey
	down    bool
	fetches atomic.Int32
}

func newSupabase(t *testing.T) *supabase {
	s := &supabase{keys: map[string]*ecdsa.PrivateKey{}}
	s.addKey(t, "k1")
	s.Server = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		s.fetches.Add(1)
		s.mu.Lock()
		defer s.mu.Unlock()
		if s.down || r.URL.Path != "/auth/v1/.well-known/jwks.json" {
			http.Error(w, "down", 500)
			return
		}
		var out []string
		for kid, k := range s.keys {
			p, _ := k.PublicKey.Bytes() // 0x04, X, Y
			b64 := base64.RawURLEncoding.EncodeToString
			out = append(out, fmt.Sprintf(`{"kty":"EC","crv":"P-256","alg":"ES256","use":"sig","kid":%q,"x":%q,"y":%q}`,
				kid, b64(p[1:33]), b64(p[33:])))
		}
		fmt.Fprintf(w, `{"keys":[%s]}`, strings.Join(out, ","))
	}))
	t.Cleanup(s.Close)
	return s
}

func (s *supabase) addKey(t *testing.T, kid string) {
	k, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	s.keys[kid] = k
}

func (s *supabase) claims() jwt.MapClaims {
	return jwt.MapClaims{"iss": s.URL + "/auth/v1", "aud": "authenticated", "sub": userID,
		"exp": time.Now().Add(time.Hour).Unix()}
}

func (s *supabase) sign(t *testing.T, kid string, claims jwt.MapClaims) string {
	return sign(t, jwt.SigningMethodES256, kid, s.keys[kid], claims)
}

func sign(t *testing.T, method jwt.SigningMethod, kid string, key any, claims jwt.MapClaims) string {
	t.Helper()
	token := jwt.NewWithClaims(method, claims)
	token.Header["kid"] = kid
	signed, err := token.SignedString(key)
	if err != nil {
		t.Fatal(err)
	}
	return signed
}

func TestUserID(t *testing.T) {
	s := newSupabase(t)
	with := func(name string, value any) string {
		c := s.claims()
		if value == nil {
			delete(c, name)
		} else {
			c[name] = value
		}
		return s.sign(t, "k1", c)
	}
	other, _ := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	good := s.sign(t, "k1", s.claims())

	tests := []struct {
		name, token string
		ok          bool
	}{
		{"valid", good, true},
		{"expired", with("exp", time.Now().Add(-time.Minute).Unix()), false},
		{"no expiry", with("exp", nil), false},
		{"another project", with("iss", "https://other.supabase.co/auth/v1"), false},
		{"issuer with a trailing slash", with("iss", s.URL+"/auth/v1/"), false},
		{"no issuer", with("iss", nil), false},
		{"wrong audience", with("aud", "anon"), false},
		{"no audience", with("aud", nil), false},
		{"sub is not a uuid", with("sub", "me"), false},
		{"no sub", with("sub", nil), false},
		{"signed by someone else", sign(t, jwt.SigningMethodES256, "k1", other, s.claims()), false},
		{"alg none", sign(t, jwt.SigningMethodNone, "k1", jwt.UnsafeAllowNoneSignatureType, s.claims()), false},
		{"HS256", sign(t, jwt.SigningMethodHS256, "k1", []byte("secret"), s.claims()), false},
		{"signature cut off", good[:strings.LastIndex(good, ".")+1], false},
		{"garbage", "x", false},
		{"empty", "", false},
	}
	v := New(s.URL + "/")
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			id, err := v.UserID(context.Background(), tt.token)
			if tt.ok && (err != nil || id != uuid.MustParse(userID)) {
				t.Errorf("got %s, %v", id, err)
			}
			if !tt.ok && !errors.Is(err, ErrInvalidToken) {
				t.Errorf("not refused: %s, %v", id, err)
			}
		})
	}
}

func TestUnknownKeyCooldown(t *testing.T) {
	s, ctx := newSupabase(t), context.Background()
	v, now := New(s.URL), time.Now()
	v.now = func() time.Time { return now }
	v.Refresh(ctx)

	s.addKey(t, "k2")
	rotated := s.sign(t, "k2", s.claims())
	for range 50 {
		if _, err := v.UserID(ctx, rotated); !errors.Is(err, ErrInvalidToken) {
			t.Fatalf("within the cooldown: %v", err)
		}
	}
	if n := s.fetches.Load(); n != 1 {
		t.Errorf("%d fetches within the cooldown, want 1", n)
	}

	now = now.Add(fetchCooldown)
	if _, err := v.UserID(ctx, rotated); err != nil {
		t.Errorf("after the cooldown the new key works: %v", err)
	}
	// A burst of tokens with a made-up key, all at once.
	now = now.Add(fetchCooldown)
	fake := sign(t, jwt.SigningMethodES256, "made-up", s.keys["k1"], s.claims())
	var wg sync.WaitGroup
	for range 50 {
		wg.Go(func() { v.UserID(ctx, fake) })
	}
	wg.Wait()
	if n := s.fetches.Load(); n != 3 {
		t.Errorf("%d fetches in total, want 3", n)
	}
}

func TestKeysUnavailable(t *testing.T) {
	s, ctx := newSupabase(t), context.Background()
	v, now := New(s.URL), time.Now()
	v.now = func() time.Time { return now }
	good := s.sign(t, "k1", s.claims())

	s.down = true
	if _, err := v.UserID(ctx, good); !errors.Is(err, ErrNoKeys) {
		t.Errorf("no keys yet: %v", err)
	}
	s.down = false
	now = now.Add(fetchCooldown)
	if _, err := v.UserID(ctx, good); err != nil {
		t.Errorf("recovered: %v", err)
	}

	s.down = true
	now = now.Add(keysMaxAge + time.Second)
	if _, err := v.UserID(ctx, good); err != nil {
		t.Errorf("old keys stay in use during an outage: %v", err)
	}
	// The key is revoked, and the next fetch works.
	s.down = false
	delete(s.keys, "k1")
	s.addKey(t, "k2")
	now = now.Add(fetchCooldown)
	if _, err := v.UserID(ctx, good); !errors.Is(err, ErrInvalidToken) {
		t.Errorf("a revoked key still works: %v", err)
	}
}

// Checks a token from a real Supabase, when one is given.
func TestRealToken(t *testing.T) {
	url, token := os.Getenv("TEST_SUPABASE_URL"), os.Getenv("TEST_ACCESS_TOKEN")
	if url == "" || token == "" {
		t.Skip("TEST_SUPABASE_URL and TEST_ACCESS_TOKEN are not set")
	}
	id, err := New(url).UserID(context.Background(), token)
	if err != nil {
		t.Fatal(err)
	}
	t.Logf("user %s", id)
}
