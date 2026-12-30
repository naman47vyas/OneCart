package stripeapi

import (
	"testing"

	"github.com/google/uuid"
)

// The expected strings are written out in full on purpose. SQL stores the same
// keys, so a format can only change in both places together. The SQL side of the
// authorize key is pinned in supabase/tests/payment_authorization.test.sql.

type keyTest struct {
	id      string
	attempt int
	want    string
}

func checkKeys(t *testing.T, build func(uuid.UUID, int) string, tests []keyTest) {
	t.Helper()
	for _, tt := range tests {
		if got := build(uuid.MustParse(tt.id), tt.attempt); got != tt.want {
			t.Errorf("attempt %d: got %s, want %s", tt.attempt, got, tt.want)
		}
	}
}

// No attempt number: it is always 1.
func TestCreateKey(t *testing.T) {
	tests := []struct{ id, want string }{
		{"3f2504e0-4f89-41d3-9a0c-0305e82c3301", "order-3f2504e0-4f89-41d3-9a0c-0305e82c3301-create-1"},
		{"A1B2C3D4-0000-4000-8000-00000000000F", "order-a1b2c3d4-0000-4000-8000-00000000000f-create-1"},
	}
	for _, tt := range tests {
		if got := CreateKey(uuid.MustParse(tt.id)); got != tt.want {
			t.Errorf("got %s, want %s", got, tt.want)
		}
	}
}

func TestAuthorizeKey(t *testing.T) {
	checkKeys(t, AuthorizeKey, []keyTest{
		{"3f2504e0-4f89-41d3-9a0c-0305e82c3301", 1, "order-3f2504e0-4f89-41d3-9a0c-0305e82c3301-authorize-1"},
		{"3f2504e0-4f89-41d3-9a0c-0305e82c3301", 2, "order-3f2504e0-4f89-41d3-9a0c-0305e82c3301-authorize-2"},
		{"3f2504e0-4f89-41d3-9a0c-0305e82c3301", 10, "order-3f2504e0-4f89-41d3-9a0c-0305e82c3301-authorize-10"},
		// Upper case in, lower case out, which is how Postgres prints a uuid.
		{"A1B2C3D4-0000-4000-8000-00000000000F", 1, "order-a1b2c3d4-0000-4000-8000-00000000000f-authorize-1"},
	})
}

func TestCaptureKey(t *testing.T) {
	checkKeys(t, CaptureKey, []keyTest{
		{"3f2504e0-4f89-41d3-9a0c-0305e82c3301", 1, "order-3f2504e0-4f89-41d3-9a0c-0305e82c3301-capture-1"},
		{"3f2504e0-4f89-41d3-9a0c-0305e82c3301", 2, "order-3f2504e0-4f89-41d3-9a0c-0305e82c3301-capture-2"},
		{"3f2504e0-4f89-41d3-9a0c-0305e82c3301", 10, "order-3f2504e0-4f89-41d3-9a0c-0305e82c3301-capture-10"},
		{"A1B2C3D4-0000-4000-8000-00000000000F", 1, "order-a1b2c3d4-0000-4000-8000-00000000000f-capture-1"},
	})
}

func TestCancelKey(t *testing.T) {
	checkKeys(t, CancelKey, []keyTest{
		{"3f2504e0-4f89-41d3-9a0c-0305e82c3301", 1, "order-3f2504e0-4f89-41d3-9a0c-0305e82c3301-cancel-1"},
		{"3f2504e0-4f89-41d3-9a0c-0305e82c3301", 2, "order-3f2504e0-4f89-41d3-9a0c-0305e82c3301-cancel-2"},
		{"3f2504e0-4f89-41d3-9a0c-0305e82c3301", 10, "order-3f2504e0-4f89-41d3-9a0c-0305e82c3301-cancel-10"},
		{"A1B2C3D4-0000-4000-8000-00000000000F", 1, "order-a1b2c3d4-0000-4000-8000-00000000000f-cancel-1"},
	})
}

func TestRefundKey(t *testing.T) {
	checkKeys(t, RefundKey, []keyTest{
		{"3f2504e0-4f89-41d3-9a0c-0305e82c3301", 1, "refund-3f2504e0-4f89-41d3-9a0c-0305e82c3301-attempt-1"},
		{"3f2504e0-4f89-41d3-9a0c-0305e82c3301", 2, "refund-3f2504e0-4f89-41d3-9a0c-0305e82c3301-attempt-2"},
		{"3f2504e0-4f89-41d3-9a0c-0305e82c3301", 10, "refund-3f2504e0-4f89-41d3-9a0c-0305e82c3301-attempt-10"},
		{"A1B2C3D4-0000-4000-8000-00000000000F", 1, "refund-a1b2c3d4-0000-4000-8000-00000000000f-attempt-1"},
	})
}
