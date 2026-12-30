package config

import "testing"

func TestStandInNeedsATestKey(t *testing.T) {
	t.Setenv("DATABASE_URL", "postgres://x")
	t.Setenv("SUPABASE_URL", "http://x")
	t.Setenv("STRIPE_WEBHOOK_SECRET", "whsec_x")
	t.Setenv("STRIPE_API_URL", "http://fake-stripe:12111")
	for key, ok := range map[string]bool{"sk_test_x": true, "sk_" + "live_x": false, "rk_x": false} {
		t.Setenv("STRIPE_SECRET_KEY", key)
		if _, err := Load(); (err == nil) != ok {
			t.Errorf("%s: %v", key, err)
		}
	}
}
