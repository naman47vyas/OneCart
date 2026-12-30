package racetest

import (
	"context"
	"fmt"
	"testing"

	"github.com/google/uuid"
)

func TestRefunds(t *testing.T) {
	pool := newDatabase(t)
	run := func(sql string, args ...any) func() error {
		return func() error {
			_, err := pool.Exec(context.Background(), sql, args...)
			return err
		}
	}
	operator := uuid.NewString()
	script(t, pool, fmt.Sprintf("insert into auth.users values ('%[1]s', 'support')", operator))

	// A claim and two other causes, all for the full $5, at the same moment.
	t.Run("refunds never exceed the charge", func(t *testing.T) {
		for range 15 {
			h := newDelivery(t, pool, true)
			script(t, pool, fmt.Sprintf(`update orders set status = 'delivered' where id = '%[1]s';
				insert into deliveries (order_id, driver_assignment_id, event_type, proof_at, latitude, longitude, photo_url)
				select order_id, id, 'delivered', now(), 1, 1, 'x' from driver_assignments where order_id = '%[1]s';
				insert into claims (id, order_id, slice_id, event_type, actor_user_id)
				select '%[1]s', id, '%[2]s', 'opened', customer_id from orders where id = '%[1]s'`, h.order, h.slice))
			if n := together(t, "", "",
				run("select decide_claim($1, true, 'x', $2)", h.order, operator),
				run("select create_refund($1, 500, p_dropout_assignment_id => (select id from driver_assignments where order_id = $1))", h.order),
				run("select create_refund($1, 500, p_delivery_id => (select id from deliveries where order_id = $1))", h.order),
			); n != 3 {
				t.Fatal("a call failed")
			}
			if got := query(t, pool, `select count(*) || ' refund of ' || sum(r.amount_cents)
				from refunds r join payments p on p.id = r.payment_id where p.order_id = $1`, h.order); got != "1 refund of 500" {
				t.Fatal(got)
			}
		}
	})

	t.Run("a claim is decided once", func(t *testing.T) {
		for range 15 {
			h := newDelivery(t, pool, true)
			if err := h.deliver(pool, "123456")(); err != nil {
				t.Fatal(err)
			}
			script(t, pool, fmt.Sprintf(`insert into claims (id, order_id, slice_id, event_type, actor_user_id)
				select '%[1]s', id, '%[2]s', 'opened', customer_id from orders where id = '%[1]s'`, h.order, h.slice))
			accept := run("select decide_claim($1, true, 'x', $2)", h.order, operator)
			reject := run("select decide_claim($1, false, 'x', $2)", h.order, operator)
			if n := together(t, "P0001", "this claim is already decided", accept, reject, accept, reject); n != 1 {
				t.Fatalf("%d decisions, want 1", n)
			}
		}
	})
}
