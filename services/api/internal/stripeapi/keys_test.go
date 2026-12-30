package stripeapi

import (
	"testing"

	"github.com/google/uuid"
)

// The expected strings are written out in full on purpose: these formats are
// shared with SQL, so a change here has to be deliberate.
func TestKeys(t *testing.T) {
	// Upper case in, lower case out, which is how Postgres prints a uuid.
	id := uuid.MustParse("3F2504E0-4F89-41D3-9A0C-0305E82C3301")

	tests := []struct{ name, got, want string }{
		{"authorize", AuthorizeKey(id, 1), "order-3f2504e0-4f89-41d3-9a0c-0305e82c3301-authorize-1"},
		{"authorize, tenth attempt", AuthorizeKey(id, 10), "order-3f2504e0-4f89-41d3-9a0c-0305e82c3301-authorize-10"},
		{"capture", CaptureKey(id, 1), "order-3f2504e0-4f89-41d3-9a0c-0305e82c3301-capture-1"},
		{"refund", RefundKey(id, 1), "refund-3f2504e0-4f89-41d3-9a0c-0305e82c3301-attempt-1"},
	}
	for _, tt := range tests {
		if tt.got != tt.want {
			t.Errorf("%s: got %s, want %s", tt.name, tt.got, tt.want)
		}
	}
}
