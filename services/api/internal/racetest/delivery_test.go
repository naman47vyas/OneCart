package racetest

import (
	"context"
	"fmt"
	"testing"
	"time"

	"github.com/jackc/pgx/v5/pgxpool"
)

// newDelivery is an order of $5 that has just gone out, with door code 123456. If paid,
// the $5 was captured.
func newDelivery(t *testing.T, pool *pgxpool.Pool, paid bool) handover {
	t.Helper()
	h := newHandover(t, pool)
	if n := together(t, "", "", h.confirm(pool, h.shopUser, "mark_shop_handover", 2), h.confirm(pool, h.driver, "mark_driver_received", 2)); n != 2 {
		t.Fatal("the handover failed")
	}
	script(t, pool, fmt.Sprintf(`insert into order_otps (order_id, code) values ('%[1]s', '123456');
		update payments set authorized_cents = 500, stripe_payment_intent_id = 'pi_' || order_id where order_id = '%[1]s'`, h.order))
	if paid {
		script(t, pool, fmt.Sprintf(`select record_capture_succeeded(capture_key, amount_cents) from start_capture('%s')`, h.order))
	}
	return h
}

func (h handover) deliver(pool *pgxpool.Pool, code string) func() error {
	return func() error {
		return call(pool, h.driver, "select public.record_delivery($1, $2, 1, 1, 'photo')", h.order, code)
	}
}

func query(t *testing.T, pool *pgxpool.Pool, sql string, args ...any) (s string) {
	t.Helper()
	if err := pool.QueryRow(context.Background(), sql, args...).Scan(&s); err != nil {
		t.Fatal(err)
	}
	return s
}

func TestDeliveries(t *testing.T) {
	pool := newDatabase(t)

	t.Run("delivery against the deadline", func(t *testing.T) {
		seen := map[string]int{}
		for i := range 30 {
			h := newDelivery(t, pool, true)
			script(t, pool, "update orders set delivery_deadline = clock_timestamp() + interval '3 ms' where id = '"+h.order+"'")
			time.Sleep(time.Duration(i%6) * time.Millisecond)
			expire := func() error {
				_, err := pool.Exec(context.Background(), "select * from expire_deliveries()")
				return err
			}
			together(t, "P0001", "this order is not out for delivery", h.deliver(pool, "123456"), expire)
			if err := expire(); err != nil { // the next tick
				t.Fatal(err)
			}
			seen[query(t, pool, `select o.status || ' ' || (select count(*) from deliveries where order_id = o.id) || ' outcome, refunded '
				|| (select coalesce(sum(r.amount_cents), 0) from refunds r join payments p on p.id = r.payment_id where p.order_id = o.id)
				from orders o where o.id = $1`, h.order)]++
		}
		for got := range seen {
			if got != "delivered 1 outcome, refunded 0" && got != "delivery_failed 1 outcome, refunded 500" {
				t.Errorf("mixed outcome: %s", got)
			}
		}
		t.Log(seen)
	})

	// Each guess is its own committed request, so a count that is rolled back shows.
	t.Run("the code locks after five guesses", func(t *testing.T) {
		h := newDelivery(t, pool, false)
		guess := func(code string) string {
			tx, err := pool.Begin(context.Background())
			if err != nil {
				t.Fatal(err)
			}
			defer tx.Rollback(context.Background())
			var answer string
			if err := tx.QueryRow(context.Background(), `with login as materialized (select set_config('request.jwt.claims', $1, true))
				select public.record_delivery($2, $3, 1, 1, 'photo') from login`, fmt.Sprintf(`{"sub":%q}`, h.driver), h.order, code).Scan(&answer); err != nil {
				t.Fatal(err)
			}
			if err := tx.Commit(context.Background()); err != nil {
				t.Fatal(err)
			}
			return answer
		}
		for i := range 5 {
			if got := guess("000000"); got != "wrong_code" {
				t.Fatalf("guess %d: %s", i+1, got)
			}
		}
		if got := guess("123456"); got != "code_locked" {
			t.Fatalf("the right code after five guesses: %s", got)
		}
		if got := query(t, pool, "select failed_attempts::text from order_otps where order_id = $1", h.order); got != "5" {
			t.Fatalf("%s failed attempts on record, want 5", got)
		}
	})

	t.Run("many guesses at once count each", func(t *testing.T) {
		h := newDelivery(t, pool, false)
		var calls []func() error
		for range 8 {
			calls = append(calls, h.deliver(pool, "000000"))
		}
		if n := together(t, "", "", calls...); n != 8 {
			t.Fatal("a guess failed")
		}
		if got := query(t, pool, "select failed_attempts::text from order_otps where order_id = $1", h.order); got != "5" {
			t.Fatalf("%s failed attempts on record, want 5", got)
		}
	})
}
