// Package racetest runs simultaneous requests against the SQL functions. Each needs
// its own committed transaction, so the tests work in a temporary database built from
// the migrations, and drop it at the end.
package racetest

import (
	"context"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgconn"
	"github.com/jackc/pgx/v5/pgxpool"
)

// supabaseStub is the little of Supabase that the migrations need. The roles belong
// to the whole server and exist already.
const supabaseStub = `
create schema auth;
create table auth.users (id uuid primary key, email text);
create function auth.uid() returns uuid language sql stable as
	$$ select (nullif(current_setting('request.jwt.claims', true), '')::jsonb ->> 'sub')::uuid $$;
grant usage on schema auth, public to authenticated, service_role;`

func newDatabase(t *testing.T) *pgxpool.Pool {
	url := os.Getenv("TEST_DATABASE_URL")
	if url == "" {
		t.Skip("TEST_DATABASE_URL is not set")
	}
	ctx := context.Background()
	admin, err := pgx.Connect(ctx, url)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { admin.Close(ctx) })
	name := "racetest_" + strings.ReplaceAll(uuid.NewString(), "-", "")
	if _, err := admin.Exec(ctx, "create database "+name); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		if _, err := admin.Exec(ctx, "drop database "+name+" with (force)"); err != nil {
			t.Errorf("temporary database left behind: %v", err)
		}
	})

	cfg, err := pgxpool.ParseConfig(url)
	if err != nil {
		t.Fatal(err)
	}
	cfg.ConnConfig.Database = name
	cfg.MaxConns = 8
	pool, err := pgxpool.NewWithConfig(ctx, cfg)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(pool.Close)

	script(t, pool, supabaseStub)
	files, _ := filepath.Glob("../../../../supabase/migrations/*.sql")
	if len(files) == 0 {
		t.Fatal("no migrations found")
	}
	sort.Strings(files)
	for _, file := range files {
		sql, err := os.ReadFile(file)
		if err != nil {
			t.Fatal(err)
		}
		script(t, pool, string(sql))
	}
	return pool
}

// script runs several statements at once, which pool.Exec cannot.
func script(t *testing.T, pool *pgxpool.Pool, sql string) {
	t.Helper()
	conn, err := pool.Acquire(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Release()
	if _, err := conn.Conn().PgConn().Exec(context.Background(), sql).ReadAll(); err != nil {
		t.Fatal(err)
	}
}

func newDriver(t *testing.T, pool *pgxpool.Pool) string {
	id := uuid.NewString()
	script(t, pool, fmt.Sprintf(`insert into auth.users values ('%[1]s', '%[1]s');
		insert into drivers (user_id, display_name) values ('%[1]s', 'D')`, id))
	return id
}

// newOffers adds n orders that are waiting for a driver.
func newOffers(t *testing.T, pool *pgxpool.Pool, n int) []string {
	customer, shop := uuid.NewString(), uuid.NewString()
	script(t, pool, fmt.Sprintf(`insert into auth.users values ('%[1]s', '%[1]s');
		insert into customers (user_id, display_name) values ('%[1]s', 'C');
		insert into shops (id, name, pickup_address) values ('%[2]s', 'S', 'x')`, customer, shop))
	var ids []string
	for range n {
		id := uuid.NewString()
		script(t, pool, fmt.Sprintf(`insert into orders (id, customer_id, status, delivery_address_snapshot, delivery_latitude,
				delivery_longitude, idempotency_key, driver_deadline)
			values ('%[1]s', '%[2]s', 'open', 'home', 1, 1, '%[1]s', now() + interval '30 minutes');
			insert into payments (order_id, status, authorized_cents, capture_deadline)
			values ('%[1]s', 'requires_capture', 100, now() + interval '7 days');
			insert into order_slices (order_id, shop_id, shop_name_snapshot, pickup_address_snapshot, response_deadline, status)
			values ('%[1]s', '%[3]s', 'S', 'x', now(), 'accepted')`, id, customer, shop))
		ids = append(ids, id)
	}
	return ids
}

func claim(pool *pgxpool.Pool, driver, order string) error {
	return call(pool, driver, "select public.claim_delivery($1)", order)
}

// call is one request by a logged-in user, in its own transaction.
func call(pool *pgxpool.Pool, user, sql string, args ...any) error {
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	return pgx.BeginFunc(ctx, pool, func(tx pgx.Tx) error {
		if _, err := tx.Exec(ctx, "select set_config('request.jwt.claims', $1, true)", fmt.Sprintf(`{"sub":%q}`, user)); err != nil {
			return err
		}
		if _, err := tx.Exec(ctx, "set local role authenticated"); err != nil {
			return err
		}
		_, err := tx.Exec(ctx, sql, args...)
		return err
	})
}

// together starts all calls at the same moment and counts the successes. Every
// other call must have been refused with this code and message.
func together(t *testing.T, code, message string, calls ...func() error) (succeeded int) {
	t.Helper()
	start := make(chan struct{})
	errs := make([]error, len(calls))
	var wg sync.WaitGroup
	for i, call := range calls {
		wg.Go(func() { <-start; errs[i] = call() })
	}
	close(start)
	wg.Wait()
	for _, err := range errs {
		var pgErr *pgconn.PgError
		switch {
		case err == nil:
			succeeded++
		case !errors.As(err, &pgErr) || pgErr.Code != code || pgErr.Message != message:
			t.Errorf("unexpected error: %v", err)
		}
	}
	return succeeded
}

func TestClaims(t *testing.T) {
	pool := newDatabase(t)

	t.Run("fourth claim by one driver loses", func(t *testing.T) {
		for range 15 {
			driver := newDriver(t, pool)
			var calls []func() error
			for _, order := range newOffers(t, pool, 4) {
				calls = append(calls, func() error { return claim(pool, driver, order) })
			}
			if n := together(t, "PT409", "you already have 3 active deliveries", calls...); n != 3 {
				t.Fatalf("%d claims succeeded, want 3", n)
			}
			var active int
			if err := pool.QueryRow(context.Background(), "select count(*) from driver_assignments where driver_id = $1 and status = 'active'", driver).Scan(&active); err != nil || active != 3 {
				t.Fatalf("%d active assignments, want 3 (%v)", active, err)
			}
		}
	})

	t.Run("one of many drivers gets the order", func(t *testing.T) {
		for range 15 {
			order := newOffers(t, pool, 1)[0]
			var calls []func() error
			for range 5 {
				driver := newDriver(t, pool)
				calls = append(calls, func() error { return claim(pool, driver, order) })
			}
			if n := together(t, "PT409", "this delivery is no longer available", calls...); n != 1 {
				t.Fatalf("%d claims succeeded, want 1", n)
			}
		}
	})
}
