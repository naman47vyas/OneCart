-- Everything runs in one transaction and is rolled back.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path = public, extensions;
select plan(27);

-- a, b: customers. c: member of the shop. d: driver who dropped out.
-- e: replacement driver. f: driver on a different order.
insert into auth.users (id, email)
select ('00000000-0000-0000-0000-00000000000' || c)::uuid, c || '@test.local'
from unnest(array['a','b','c','d','e','f']) c;
insert into customers (user_id, display_name) values
  ('00000000-0000-0000-0000-00000000000a', 'A'), ('00000000-0000-0000-0000-00000000000b', 'B');
insert into drivers (user_id, display_name) values
  ('00000000-0000-0000-0000-00000000000d', 'D'), ('00000000-0000-0000-0000-00000000000e', 'E'),
  ('00000000-0000-0000-0000-00000000000f', 'F');
insert into shops (id, name, pickup_address) values ('10000000-0000-0000-0000-000000000001', 'S1', 'pickup');
insert into shop_members (shop_id, user_id) values
  ('10000000-0000-0000-0000-000000000001', '00000000-0000-0000-0000-00000000000c');
insert into products (id, shop_id, name, price_cents) values
  ('20000000-0000-0000-0000-000000000001', '10000000-0000-0000-0000-000000000001', 'P1', 500);
insert into orders (id, customer_id, status, delivery_address_snapshot, delivery_latitude, delivery_longitude, idempotency_key)
  values ('30000000-0000-0000-0000-000000000001', '00000000-0000-0000-0000-00000000000a', 'open', 'home', 1, 1, 'k1');
insert into order_slices (id, order_id, shop_id, status, shop_name_snapshot, pickup_address_snapshot, response_deadline, handover_deadline)
  values ('40000000-0000-0000-0000-000000000001', '30000000-0000-0000-0000-000000000001',
          '10000000-0000-0000-0000-000000000001', 'accepted', 'S1', 'pickup', now(), now());
insert into order_items (slice_id, shop_id, product_id, product_name_snapshot, quantity, accepted_quantity, unit_price_cents)
  values ('40000000-0000-0000-0000-000000000001', '10000000-0000-0000-0000-000000000001',
          '20000000-0000-0000-0000-000000000001', 'P1', 2, 2, 500);
insert into driver_assignments (order_id, driver_id, driver_name_snapshot, status, ended_at) values
  ('30000000-0000-0000-0000-000000000001', '00000000-0000-0000-0000-00000000000d', 'D', 'dropped_out', now()),
  ('30000000-0000-0000-0000-000000000001', '00000000-0000-0000-0000-00000000000e', 'E', 'active', null);
insert into customer_confirmations (id, order_id, response_deadline)
  values ('50000000-0000-0000-0000-000000000001', '30000000-0000-0000-0000-000000000001', now());
insert into customer_confirmation_slices values
  ('50000000-0000-0000-0000-000000000001', '40000000-0000-0000-0000-000000000001', 1000, 500);

-- A second shop that rejected its part.
insert into shops (id, name, pickup_address) values ('10000000-0000-0000-0000-000000000002', 'S2', 'pickup 2');
insert into products (id, shop_id, name, price_cents) values
  ('20000000-0000-0000-0000-000000000002', '10000000-0000-0000-0000-000000000002', 'P2', 300);
insert into orders (id, customer_id, status, delivery_address_snapshot, delivery_latitude, delivery_longitude, idempotency_key)
  values ('30000000-0000-0000-0000-000000000002', '00000000-0000-0000-0000-00000000000a', 'open', 'home', 1, 1, 'k2');
insert into order_slices (id, order_id, shop_id, status, shop_name_snapshot, pickup_address_snapshot, response_deadline)
  values ('40000000-0000-0000-0000-000000000002', '30000000-0000-0000-0000-000000000002',
          '10000000-0000-0000-0000-000000000002', 'rejected', 'S2', 'pickup 2', now());
insert into order_items (slice_id, shop_id, product_id, product_name_snapshot, quantity, unit_price_cents)
  values ('40000000-0000-0000-0000-000000000002', '10000000-0000-0000-0000-000000000002',
          '20000000-0000-0000-0000-000000000002', 'P2', 1, 300);
insert into driver_assignments (order_id, driver_id, driver_name_snapshot, status, ended_at) values
  ('30000000-0000-0000-0000-000000000002', '00000000-0000-0000-0000-00000000000f', 'F', 'active', null);

-- Constraints
select throws_ok($$insert into driver_assignments (order_id, driver_id, driver_name_snapshot)
  values ('30000000-0000-0000-0000-000000000001', '00000000-0000-0000-0000-00000000000f', 'F')$$,
  '23505', null, 'one active driver per order');
select throws_ok($$update driver_assignments set status = 'completed' where status = 'active'$$,
  '23514', null, 'an ended assignment needs ended_at');
select throws_ok($$insert into customer_confirmations (order_id, response_deadline)
  values ('30000000-0000-0000-0000-000000000001', now())$$, '23505', null, 'one confirmation per order');
select throws_ok($$update customer_confirmations set status = 'timed_out', responded_at = now()$$,
  '23514', null, 'a timeout has no responded_at');
select throws_ok($$update customer_confirmations set status = 'confirmed'$$,
  '23514', null, 'an answer needs responded_at');
select throws_ok($$update customer_confirmation_slices set amended_value_cents = 1001$$,
  '23514', null, 'an amendment cannot cost more');

set local role authenticated;

select set_config('request.jwt.claims', '{"sub":"00000000-0000-0000-0000-00000000000e"}', true);
select results_eq('select driver_name_snapshot from driver_assignments', array['E'], 'active driver reads only their own assignment');
select results_eq('select delivery_address, pickup_address, slice_status from get_my_deliveries()',
  $$values ('home', 'pickup', 'accepted')$$, 'active driver sees addresses and live slice status');
select results_eq('select product_name, accepted_quantity from get_my_delivery_items()',
  $$values ('P1', 2)$$, 'active driver sees what to collect');
select throws_ok('select driver_id from driver_assignments', '42501', null, 'driver login IDs are not readable');
select is((select count(*)::int from orders) + (select count(id)::int from order_slices) + (select count(*)::int from order_items),
  0, 'driver cannot read the order tables directly');
select is((select count(*)::int from customer_confirmations) + (select count(*)::int from customer_confirmation_slices),
  0, 'driver cannot read confirmations');
select throws_ok($$update driver_assignments set status = 'dropped_out', ended_at = now()$$,
  '42501', null, 'driver cannot update an assignment directly');

select set_config('request.jwt.claims', '{"sub":"00000000-0000-0000-0000-00000000000d"}', true);
select results_eq('select driver_name_snapshot from driver_assignments', array['D'], 'dropped-out driver does not see the replacement');
select results_eq('select delivery_address, pickup_address from get_my_deliveries()',
  $$values (null::text, 'pickup')$$, 'dropped-out driver keeps the pickup address, not the customer''s');
select ok((select delivery_latitude is null and delivery_longitude is null from get_my_deliveries()),
  'dropped-out driver loses the customer''s location');
select ok((select slice_status is null and handover_deadline is null and delivery_deadline is null from get_my_deliveries()),
  'dropped-out driver sees no later activity');

select set_config('request.jwt.claims', '{"sub":"00000000-0000-0000-0000-00000000000f"}', true);
select results_eq('select order_id from get_my_deliveries()', array['30000000-0000-0000-0000-000000000002'::uuid],
  'driver F sees only the order they were assigned');
select is((select count(*)::int from get_my_delivery_items()), 0, 'active driver: items of a rejected slice are not listed');
reset role;
update driver_assignments set status = 'completed', ended_at = now() where driver_name_snapshot = 'F';
set local role authenticated;
select results_eq('select product_name from get_my_delivery_items()', array['P2'], 'past driver: every slice stays listed');

select set_config('request.jwt.claims', '{"sub":"00000000-0000-0000-0000-00000000000a"}', true);
select is((select count(*)::int from customer_confirmations) + (select count(*)::int from customer_confirmation_slices),
  2, 'customer A reads their confirmation and its slices');
select results_eq('select driver_name_snapshot, status from driver_assignments order by 1',
  $$values ('D', 'dropped_out'), ('E', 'active'), ('F', 'completed')$$, 'customer A sees their drivers and each status');
select throws_ok($$update customer_confirmations set status = 'confirmed', responded_at = now()$$,
  '42501', null, 'customer cannot confirm by direct update');

select set_config('request.jwt.claims', '{"sub":"00000000-0000-0000-0000-00000000000b"}', true);
select is((select count(id)::int from driver_assignments), 0, 'customer B does not see A''s driver');
select is((select count(*)::int from customer_confirmations) + (select count(*)::int from customer_confirmation_slices),
  0, 'customer B reads nothing of A''s confirmation');

set local role anon;
select throws_ok('select * from get_my_deliveries()', '42501', null, 'anon cannot call get_my_deliveries');
select throws_ok('select * from get_my_delivery_items()', '42501', null, 'anon cannot call get_my_delivery_items');

reset role;
select * from finish();
rollback;
