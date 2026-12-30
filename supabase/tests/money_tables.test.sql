-- Everything runs in one transaction and is rolled back.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path = public, extensions;

-- a, b: customers. c: member of shop 1. d: delivering driver. e: other driver.
insert into auth.users (id, email)
select ('00000000-0000-0000-0000-00000000000' || c)::uuid, c || '@test.local'
from unnest(array['a','b','c','d','e']) c;
insert into customers (user_id, display_name) values
  ('00000000-0000-0000-0000-00000000000a', 'A'), ('00000000-0000-0000-0000-00000000000b', 'B');
insert into drivers (user_id, display_name) values
  ('00000000-0000-0000-0000-00000000000d', 'D'), ('00000000-0000-0000-0000-00000000000e', 'E');
insert into shops (id, name, pickup_address) values
  ('10000000-0000-0000-0000-000000000001', 'S1', 'x'), ('10000000-0000-0000-0000-000000000002', 'S2', 'y');
insert into shop_members (shop_id, user_id) values
  ('10000000-0000-0000-0000-000000000001', '00000000-0000-0000-0000-00000000000c');
insert into products (id, shop_id, name, price_cents) values
  ('20000000-0000-0000-0000-000000000001', '10000000-0000-0000-0000-000000000001', 'P1', 500),
  ('20000000-0000-0000-0000-000000000002', '10000000-0000-0000-0000-000000000002', 'P2', 300),
  ('20000000-0000-0000-0000-000000000003', '10000000-0000-0000-0000-000000000001', 'P3', 400);
insert into orders (id, customer_id, status, delivery_address_snapshot, delivery_latitude, delivery_longitude, idempotency_key)
  values ('30000000-0000-0000-0000-000000000001', '00000000-0000-0000-0000-00000000000a', 'open', 'home', 1, 1, 'k1');
insert into order_slices (id, order_id, shop_id, status, shop_name_snapshot, pickup_address_snapshot, response_deadline)
  values ('40000000-0000-0000-0000-000000000001', '30000000-0000-0000-0000-000000000001',
          '10000000-0000-0000-0000-000000000001', 'accepted', 'S1', 'x', now());
-- Two units at $5.
insert into order_items (id, slice_id, shop_id, product_id, product_name_snapshot, quantity, accepted_quantity, unit_price_cents)
  values ('60000000-0000-0000-0000-000000000001', '40000000-0000-0000-0000-000000000001',
          '10000000-0000-0000-0000-000000000001', '20000000-0000-0000-0000-000000000001', 'P1', 2, 2, 500);
-- E dropped out, D is active.
insert into driver_assignments (id, order_id, driver_id, driver_name_snapshot, status, ended_at) values
  ('70000000-0000-0000-0000-00000000000e', '30000000-0000-0000-0000-000000000001', '00000000-0000-0000-0000-00000000000e', 'E', 'dropped_out', now()),
  ('70000000-0000-0000-0000-00000000000d', '30000000-0000-0000-0000-000000000001', '00000000-0000-0000-0000-00000000000d', 'D', 'active', null);

select plan(25);

insert into deliveries (id, order_id, driver_assignment_id, event_type, failure_reason)
  values ('80000000-0000-0000-0000-000000000001', '30000000-0000-0000-0000-000000000001', '70000000-0000-0000-0000-00000000000d', 'failed', 'undeliverable');
insert into claims (id, order_id, slice_id, event_type, actor_user_id) values
  ('90000000-0000-0000-0000-000000000001', '30000000-0000-0000-0000-000000000001', '40000000-0000-0000-0000-000000000001', 'opened', '00000000-0000-0000-0000-00000000000a');
insert into payments (id, order_id, status, authorized_cents, captured_cents, stripe_payment_intent_id)
  values ('a0000000-0000-0000-0000-000000000001', '30000000-0000-0000-0000-000000000001', 'succeeded', 1000, 1000, 'pi_1');
insert into refunds (id, payment_id, delivery_id, amount_cents)
  values ('b0000000-0000-0000-0000-000000000001', 'a0000000-0000-0000-0000-000000000001', '80000000-0000-0000-0000-000000000001', 1000);

-- Payments and refunds
select throws_ok('update payments set captured_cents = 1001', '23514', null, 'cannot capture more than was authorized');
select throws_ok($$insert into payments (order_id) values ('30000000-0000-0000-0000-000000000001')$$, '23505', null, 'one payment per order');
select throws_ok($$insert into refunds (payment_id, delivery_id, amount_cents)
  values ('a0000000-0000-0000-0000-000000000001', '80000000-0000-0000-0000-000000000001', 1)$$, '23505', null, 'a failed delivery refunds once');
select throws_ok($$insert into refunds (payment_id, amount_cents) values ('a0000000-0000-0000-0000-000000000001', 1)$$,
  '23514', null, 'a refund needs a cause');
select throws_ok($$insert into refunds (payment_id, delivery_id, claim_id, amount_cents)
  values ('a0000000-0000-0000-0000-000000000001', '80000000-0000-0000-0000-000000000001', '90000000-0000-0000-0000-000000000001', 1)$$,
  '23514', null, 'a refund has only one cause');

-- Attempts
insert into payment_attempts (payment_id, action, event_type, amount_cents, idempotency_key) values
  ('a0000000-0000-0000-0000-000000000001', 'capture', 'started', 1000, 'c1'),
  ('a0000000-0000-0000-0000-000000000001', 'capture', 'succeeded', 1000, 'c1');
select throws_ok($$insert into payment_attempts (payment_id, action, event_type, amount_cents, idempotency_key)
  values ('a0000000-0000-0000-0000-000000000001', 'capture', 'succeeded', 1000, 'c2')$$, '23505', null, 'one successful capture per payment');
select throws_ok($$insert into payment_attempts (payment_id, action, event_type, amount_cents, idempotency_key)
  values ('a0000000-0000-0000-0000-000000000001', 'capture', 'started', 1000, 'c1')$$, '23505', null, 'one start per key');
select throws_ok($$insert into payment_attempts (payment_id, action, event_type, amount_cents, idempotency_key)
  values ('a0000000-0000-0000-0000-000000000001', 'capture', 'failed', 1000, 'c1')$$, '23505', null, 'one result per payment key');
select throws_ok($$insert into payment_attempts (payment_id, action, event_type, amount_cents, idempotency_key)
  values ('a0000000-0000-0000-0000-000000000001', 'capture', 'started', 0, 'c3')$$, '23514', null, 'a capture cannot be zero');
select lives_ok($$insert into refund_attempts (refund_id, event_type, idempotency_key) values
  ('b0000000-0000-0000-0000-000000000001', 'succeeded', 'r1'), ('b0000000-0000-0000-0000-000000000001', 'failed', 'r1')$$,
  'a refund can succeed and fail later');

-- Webhooks
insert into stripe_events values ('evt_1', 'refund.updated', now(), 're_1', '{}');
select throws_ok($$insert into stripe_events values ('evt_1', 'refund.updated', now(), 're_1', '{}')$$, '23505', null, 'a repeated webhook counts once');

-- Ledger
select lives_ok($$insert into ledger_entries (order_id, slice_id, shop_id, event_type, account, amount_cents, idempotency_key) values
  ('30000000-0000-0000-0000-000000000001', '40000000-0000-0000-0000-000000000001', '10000000-0000-0000-0000-000000000001', 'handover', 'shop_payable', -1000, 'l1'),
  ('30000000-0000-0000-0000-000000000001', '40000000-0000-0000-0000-000000000001', null, 'handover', 'order_clearing', 1000, 'l1');
  set constraints all immediate; set constraints all deferred$$, 'a balanced movement is accepted');
select throws_ok($$insert into ledger_entries (order_id, event_type, account, amount_cents, idempotency_key)
  values ('30000000-0000-0000-0000-000000000001', 'capture', 'stripe_cash', 1000, 'l2'); set constraints all immediate$$,
  'P0001', 'ledger movement l2 does not sum to zero', 'an unbalanced movement is refused');
select throws_ok($$insert into ledger_entries (order_id, slice_id, event_type, account, amount_cents, idempotency_key)
  values ('30000000-0000-0000-0000-000000000001', '40000000-0000-0000-0000-000000000001', 'handover', 'order_clearing', 1000, 'l1')$$,
  '23505', null, 'a retried movement cannot post twice');
select throws_ok($$insert into ledger_entries (order_id, slice_id, shop_id, event_type, account, amount_cents, idempotency_key)
  values ('30000000-0000-0000-0000-000000000001', '40000000-0000-0000-0000-000000000001', '10000000-0000-0000-0000-000000000001', 'refund', 'shop_payable', 1000, 'l3')$$,
  '23514', null, 'a refund cannot change what a shop is owed');
select throws_ok($$insert into ledger_entries (order_id, slice_id, shop_id, event_type, account, amount_cents, idempotency_key)
  values ('30000000-0000-0000-0000-000000000001', '40000000-0000-0000-0000-000000000001', '10000000-0000-0000-0000-000000000002', 'handover', 'shop_payable', -1000, 'l4')$$,
  '23503', null, 'the shop owed must own the slice');

-- Append-only, even for the table owner
select throws_ok('update ledger_entries set amount_cents = 1', 'P0001', 'ledger_entries is append-only', 'the ledger cannot be edited');
select throws_ok('delete from ledger_entries', 'P0001', 'ledger_entries is append-only', 'the ledger cannot be deleted from');
select throws_ok('truncate ledger_entries', 'P0001', 'ledger_entries is append-only', 'the ledger cannot be truncated');

-- Access
set local role authenticated;
select set_config('request.jwt.claims', '{"sub":"00000000-0000-0000-0000-00000000000a"}', true);
select results_eq('select captured_cents, amount_cents from payments p join refunds r on r.payment_id = p.id',
  $$values (1000, 1000)$$, 'customer A sees what they paid and the refund');
select throws_ok('select stripe_payment_intent_id from payments', '42501', null, 'Stripe IDs are not readable');
select throws_ok('select * from ledger_entries', '42501', null, 'the ledger is closed to clients');

select set_config('request.jwt.claims', '{"sub":"00000000-0000-0000-0000-00000000000b"}', true);
select is((select count(id)::int from payments) + (select count(id)::int from refunds), 0, 'customer B sees none of it');
select set_config('request.jwt.claims', '{"sub":"00000000-0000-0000-0000-00000000000c"}', true);
select is((select count(id)::int from payments), 0, 'shop cannot read the payment');
select set_config('request.jwt.claims', '{"sub":"00000000-0000-0000-0000-00000000000d"}', true);
select is((select count(id)::int from payments), 0, 'driver cannot read the payment');

reset role;
select * from finish();
rollback;
