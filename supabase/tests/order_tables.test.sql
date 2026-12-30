-- Everything runs in one transaction and is rolled back.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path = public, extensions;
select plan(18);

-- a, b: customers. c: member of shop 1. d: member of shop 2.
insert into auth.users (id, email)
select ('00000000-0000-0000-0000-00000000000' || c)::uuid, c || '@test.local'
from unnest(array['a','b','c','d']) c;
insert into customers (user_id, display_name) values
  ('00000000-0000-0000-0000-00000000000a', 'A'), ('00000000-0000-0000-0000-00000000000b', 'B');
insert into shops (id, name, pickup_address) values
  ('10000000-0000-0000-0000-000000000001', 'S1', 'x'), ('10000000-0000-0000-0000-000000000002', 'S2', 'y');
insert into shop_members (shop_id, user_id) values
  ('10000000-0000-0000-0000-000000000001', '00000000-0000-0000-0000-00000000000c'),
  ('10000000-0000-0000-0000-000000000002', '00000000-0000-0000-0000-00000000000d');
insert into products (id, shop_id, name, price_cents) values
  ('20000000-0000-0000-0000-000000000001', '10000000-0000-0000-0000-000000000001', 'P1', 500),
  ('20000000-0000-0000-0000-000000000002', '10000000-0000-0000-0000-000000000002', 'P2', 300);

-- Customer A orders from both shops. Shop 1's slice is authorized, shop 2's is not.
insert into orders (id, customer_id, delivery_address_snapshot, delivery_latitude, delivery_longitude, idempotency_key)
  values ('30000000-0000-0000-0000-000000000001', '00000000-0000-0000-0000-00000000000a', 'home', 1, 1, 'k1');
insert into order_slices (id, order_id, shop_id, shop_name_snapshot, pickup_address_snapshot, response_deadline) values
  ('40000000-0000-0000-0000-000000000001', '30000000-0000-0000-0000-000000000001', '10000000-0000-0000-0000-000000000001', 'S1', 'x', now()),
  ('40000000-0000-0000-0000-000000000002', '30000000-0000-0000-0000-000000000001', '10000000-0000-0000-0000-000000000002', 'S2', 'y', null);
insert into order_items (slice_id, shop_id, product_id, product_name_snapshot, quantity, unit_price_cents) values
  ('40000000-0000-0000-0000-000000000001', '10000000-0000-0000-0000-000000000001', '20000000-0000-0000-0000-000000000001', 'P1', 2, 500),
  ('40000000-0000-0000-0000-000000000002', '10000000-0000-0000-0000-000000000002', '20000000-0000-0000-0000-000000000002', 'P2', 1, 300);

-- Constraints
select throws_ok($$insert into orders (customer_id, delivery_address_snapshot, delivery_latitude, delivery_longitude, idempotency_key)
  values ('00000000-0000-0000-0000-00000000000a', 'home', 1, 1, 'k1')$$, '23505', null, 'same checkout key cannot make a second order');
select throws_ok($$update orders set status = 'out_for_delivery'$$, '23514', null, 'out_for_delivery needs a delivery deadline');
select throws_ok($$insert into order_slices (order_id, shop_id, shop_name_snapshot, pickup_address_snapshot)
  values ('30000000-0000-0000-0000-000000000001', '10000000-0000-0000-0000-000000000001', 'S1', 'x')$$, '23505', null, 'one slice per shop per order');
select throws_ok($$insert into order_items (slice_id, shop_id, product_id, product_name_snapshot, quantity, unit_price_cents)
  values ('40000000-0000-0000-0000-000000000001', '10000000-0000-0000-0000-000000000001', '20000000-0000-0000-0000-000000000002', 'P2', 1, 300)$$,
  '23503', null, 'item cannot use another shop''s product');
select throws_ok($$insert into order_items (slice_id, shop_id, product_id, product_name_snapshot, quantity, unit_price_cents)
  values ('40000000-0000-0000-0000-000000000001', '10000000-0000-0000-0000-000000000002', '20000000-0000-0000-0000-000000000002', 'P2', 1, 300)$$,
  '23503', null, 'item cannot sit in another shop''s slice');
select throws_ok($$update order_items set accepted_quantity = quantity + 1$$, '23514', null, 'cannot accept more than was ordered');
select throws_ok($$update order_items set quantity = 0$$, '23514', null, 'quantity must be positive');

set local role authenticated;

select set_config('request.jwt.claims', '{"sub":"00000000-0000-0000-0000-00000000000a"}', true);
select is((select count(*)::int from orders), 1, 'customer A reads their order');
select is((select count(id)::int from order_slices), 2, 'customer A reads both slices');
select is((select count(*)::int from order_items), 2, 'customer A reads both items');
select throws_ok('select pickup_address_snapshot from order_slices', '42501', null, 'pickup address is not readable');
select throws_ok($$update orders set status = 'delivered'$$, '42501', null, 'customer cannot update an order directly');

select set_config('request.jwt.claims', '{"sub":"00000000-0000-0000-0000-00000000000b"}', true);
select is((select count(*)::int from orders) + (select count(id)::int from order_slices) + (select count(*)::int from order_items),
  0, 'customer B reads nothing of A''s order');

select set_config('request.jwt.claims', '{"sub":"00000000-0000-0000-0000-00000000000c"}', true);
select is((select count(*)::int from orders), 0, 'shop 1 cannot read the order row');
select results_eq('select shop_name_snapshot from order_slices', array['S1'], 'shop 1 reads only its own slice');
select results_eq('select product_name_snapshot from order_items', array['P1'], 'shop 1 reads only its own items');

select set_config('request.jwt.claims', '{"sub":"00000000-0000-0000-0000-00000000000d"}', true);
select is((select count(id)::int from order_slices) + (select count(*)::int from order_items),
  0, 'shop 2 reads nothing before authorization');

set local role anon;
select throws_ok('select id from orders', '42501', null, 'anon is denied');

reset role;
select * from finish();
rollback;
