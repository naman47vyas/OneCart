package racetest

import (
	"errors"
	"testing"

	"github.com/jackc/pgx/v5/pgconn"
)

// Either the goods were handed over first and keep coming, or the order was cancelled
// first and the shop is owed nothing.
func TestCancelAgainstTheLastHandover(t *testing.T) {
	pool := newDatabase(t)
	// The two sides are refused in different words.
	refused := func(f func() error) func() error {
		return func() error {
			err := f()
			var pgErr *pgconn.PgError
			if errors.As(err, &pgErr) && pgErr.Code == "P0001" {
				return &pgconn.PgError{Code: "P0001", Message: "refused"}
			}
			return err
		}
	}
	seen := map[string]int{}
	for range 30 {
		h := newHandover(t, pool)
		if err := h.confirm(pool, h.shopUser, "mark_shop_handover", 2)(); err != nil {
			t.Fatal(err)
		}
		customer := query(t, pool, "select customer_id::text from orders where id = $1", h.order)
		n := together(t, "P0001", "refused",
			refused(h.confirm(pool, h.driver, "mark_driver_received", 2)),
			refused(func() error { return call(pool, customer, "select public.cancel_order($1)", h.order) }))
		if n != 1 {
			t.Fatalf("%d of the two went through, want 1", n)
		}
		seen[outcome(t, pool, h.order)]++
	}
	for got := range seen {
		if got != "out_for_delivery handed_over owed 500 events 1" && got != "cancelled cancelled owed 0 events 1" {
			t.Errorf("mixed outcome: %s", got)
		}
	}
	t.Log(seen)
}
