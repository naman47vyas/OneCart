package racetest

import (
	"context"
	"fmt"
	"testing"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5/pgxpool"
)

// handover is one claimed order with a single $5 slice: 2 items of $2.50.
type handover struct{ shopUser, driver, slice, item string }

func newHandover(t *testing.T, pool *pgxpool.Pool) handover {
	order := newOffers(t, pool, 1)[0]
	h := handover{shopUser: uuid.NewString(), driver: newDriver(t, pool), item: uuid.NewString()}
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

func (h handover) confirm(pool *pgxpool.Pool, user, function string, quantity int) func() error {
	return func() error {
		return call(pool, user, "select public."+function+"($1, $2)", h.slice,
			fmt.Sprintf(`[{"order_item_id":%q,"quantity":%d}]`, h.item, quantity))
	}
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
