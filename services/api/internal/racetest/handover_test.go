package racetest

import (
	"context"
	"fmt"
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5/pgxpool"
)

// handover is one claimed order with a single $5 slice: 2 items of $2.50.
type handover struct{ order, shopUser, driver, slice, item string }

func newHandover(t *testing.T, pool *pgxpool.Pool) handover {
	order := newOffers(t, pool, 1)[0]
	h := handover{order: order, shopUser: uuid.NewString(), driver: newDriver(t, pool), item: uuid.NewString()}
	product := uuid.NewString()
	script(t, pool, fmt.Sprintf(`insert into auth.users values ('%[1]s', '%[1]s');
		insert into shop_members (shop_id, user_id) select shop_id, '%[1]s' from order_slices where order_id = '%[2]s';
		insert into products (id, shop_id, name, price_cents) select '%[3]s', shop_id, 'P', 250 from order_slices where order_id = '%[2]s';
		insert into order_items (id, slice_id, shop_id, product_id, product_name_snapshot, quantity, accepted_quantity, unit_price_cents)
		select '%[4]s', id, shop_id, '%[3]s', 'P', 2, 2, 250 from order_slices where order_id = '%[2]s'`,
		h.shopUser, order, product, h.item))
	if err := claim(pool, h.driver, order); err != nil {
		t.Fatal(err)
	}
	if err := pool.QueryRow(context.Background(), "select id from order_slices where order_id = $1", order).Scan(&h.slice); err != nil {
		t.Fatal(err)
	}
	return h
}

// addSlice gives the order a second shop, with the same goods.
func (h handover) addSlice(t *testing.T, pool *pgxpool.Pool) handover {
	second := handover{order: h.order, driver: h.driver, shopUser: uuid.NewString(), slice: uuid.NewString(), item: uuid.NewString()}
	script(t, pool, fmt.Sprintf(`insert into auth.users values ('%[1]s', '%[1]s');
		insert into shops (id, name, pickup_address) values ('%[1]s', 'S2', 'x');
		insert into shop_members (shop_id, user_id) values ('%[1]s', '%[1]s');
		insert into products (id, shop_id, name, price_cents) values ('%[1]s', '%[1]s', 'P', 250);
		insert into order_slices (id, order_id, shop_id, shop_name_snapshot, pickup_address_snapshot, response_deadline, status, handover_deadline)
		values ('%[2]s', '%[3]s', '%[1]s', 'S2', 'x', now(), 'accepted', now() + interval '2 hours');
		insert into order_items (id, slice_id, shop_id, product_id, product_name_snapshot, quantity, accepted_quantity, unit_price_cents)
		values ('%[4]s', '%[2]s', '%[1]s', '%[1]s', 'P', 2, 2, 250)`, second.shopUser, second.slice, h.order, second.item))
	return second
}

func (h handover) confirm(pool *pgxpool.Pool, user, function string, quantity int) func() error {
	return func() error {
		return call(pool, user, "select public."+function+"($1, $2)", h.slice,
			fmt.Sprintf(`[{"order_item_id":%q,"quantity":%d}]`, h.item, quantity))
	}
}

// outcome sums up where an order ended. events counts the ways it left "open".
func outcome(t *testing.T, pool *pgxpool.Pool, order string) (s string) {
	t.Helper()
	if err := pool.QueryRow(context.Background(), `select o.status
		|| ' ' || (select string_agg(status, ',') from order_slices where order_id = o.id)
		|| ' owed ' || (select coalesce(-sum(amount_cents), 0) from ledger_entries where order_id = o.id and account = 'shop_payable')
		|| ' events ' || (select count(*) from order_events where order_id = o.id and event_type in ('order_out_for_delivery', 'order_cancelled'))
		from orders o where o.id = $1`, order).Scan(&s); err != nil {
		t.Fatal(err)
	}
	return s
}

func TestHandovers(t *testing.T) {
	pool := newDatabase(t)

	// Without the locks each side could miss the other, and the shop would never be
	// owed anything.
	t.Run("both sides at once", func(t *testing.T) {
		for range 15 {
			h := newHandover(t, pool)
			if n := together(t, "", "", h.confirm(pool, h.shopUser, "mark_shop_handover", 2), h.confirm(pool, h.driver, "mark_driver_received", 1)); n != 2 {
				t.Fatalf("%d sides recorded, want 2", n)
			}
			var status string
			var lines, owed int
			if err := pool.QueryRow(context.Background(), `select s.status, count(l.*), coalesce(-sum(l.amount_cents) filter (where l.account = 'shop_payable'), 0)
				from order_slices s left join ledger_entries l on l.slice_id = s.id where s.id = $1 group by s.id`, h.slice).Scan(&status, &lines, &owed); err != nil {
				t.Fatal(err)
			}
			if status != "handed_over" || lines != 2 || owed != 250 {
				t.Fatalf("%s, %d ledger lines, owed %d; want handed_over, 2, 250", status, lines, owed)
			}
		}
	})

	// Without the order lock each would see the other slice as unfinished, and the
	// order would never go out.
	t.Run("the last two slices at once", func(t *testing.T) {
		for range 15 {
			h := newHandover(t, pool)
			second := h.addSlice(t, pool)
			if n := together(t, "", "", h.confirm(pool, h.shopUser, "mark_shop_handover", 2), second.confirm(pool, second.shopUser, "mark_shop_handover", 2)); n != 2 {
				t.Fatal("the shops could not confirm")
			}
			if n := together(t, "", "", h.confirm(pool, h.driver, "mark_driver_received", 2), second.confirm(pool, h.driver, "mark_driver_received", 2)); n != 2 {
				t.Fatal("the driver could not confirm")
			}
			if got := outcome(t, pool, h.order); got != "out_for_delivery handed_over,handed_over owed 1000 events 1" {
				t.Fatal(got)
			}
		}
	})

	t.Run("second side against the deadline", func(t *testing.T) {
		seen := map[string]int{}
		for i := range 30 {
			h := newHandover(t, pool)
			if err := h.confirm(pool, h.shopUser, "mark_shop_handover", 2)(); err != nil {
				t.Fatal(err)
			}
			// The deadline falls in the middle of the race.
			script(t, pool, "update order_slices set handover_deadline = clock_timestamp() + interval '3 ms' where id = '"+h.slice+"'")
			time.Sleep(time.Duration(i%6) * time.Millisecond)
			together(t, "P0001", "this slice is not awaiting a handover",
				h.confirm(pool, h.driver, "mark_driver_received", 2),
				func() error {
					_, err := pool.Exec(context.Background(), "select * from expire_handovers()")
					return err
				})
			if _, err := pool.Exec(context.Background(), "select * from expire_handovers()"); err != nil { // the next tick
				t.Fatal(err)
			}
			seen[outcome(t, pool, h.order)]++
		}
		for got := range seen {
			if got != "out_for_delivery handed_over owed 500 events 1" && got != "cancelled not_handed_over owed 0 events 1" {
				t.Errorf("mixed outcome: %s", got)
			}
		}
		t.Log(seen)
	})

	// Either the goods were collected and are lost, or they never left the shop.
	t.Run("the shop confirms while the driver drops out", func(t *testing.T) {
		seen := map[string]int{}
		for range 30 {
			h := newHandover(t, pool)
			h.addSlice(t, pool)
			if err := h.confirm(pool, h.driver, "mark_driver_received", 2)(); err != nil {
				t.Fatal(err)
			}
			together(t, "P0001", "this slice is not awaiting a handover",
				h.confirm(pool, h.shopUser, "mark_shop_handover", 2),
				func() error { return call(pool, h.driver, "select public.drop_out_delivery($1)", h.order) })
			var got string
			if err := pool.QueryRow(context.Background(), `select s.status || ' owed ' || coalesce(-sum(l.amount_cents) filter (where l.account = 'shop_payable'), 0)
				|| ' loss ' || coalesce(sum(l.amount_cents) filter (where l.account = 'platform_loss'), 0)
				from order_slices s left join ledger_entries l on l.slice_id = s.id where s.id = $1 group by s.id`, h.slice).Scan(&got); err != nil {
				t.Fatal(err)
			}
			seen[got]++
		}
		for got := range seen {
			if got != "lost owed 500 loss 500" && got != "accepted owed 0 loss 0" {
				t.Errorf("mixed outcome: %s", got)
			}
		}
		t.Log(seen)
	})

	t.Run("one side twice at once", func(t *testing.T) {
		for range 15 {
			h := newHandover(t, pool)
			shop := h.confirm(pool, h.shopUser, "mark_shop_handover", 2)
			if n := together(t, "P0001", "you have already confirmed this handover", shop, shop, shop); n != 1 {
				t.Fatalf("%d confirmations recorded, want 1", n)
			}
		}
	})
}
