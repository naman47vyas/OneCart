-- Everything runs in one transaction and is rolled back.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path = public, extensions;
select plan(19);

-- a, b: customers. c: member of shop 1, not a customer.
insert into auth.users (id, email)
select ('00000000-0000-0000-0000-00000000000' || c)::uuid, c || '@test.local'
from unnest(array['a','b','c']) c;
insert into customers (user_id, display_name) values
  ('00000000-0000-0000-0000-00000000000a', 'A'), ('00000000-0000-0000-0000-00000000000b', 'B');
insert into shops (id, name, pickup_address) values
  ('10000000-0000-0000-0000-000000000001', 'S1', 'x'), ('10000000-0000-0000-0000-000000000002', 'S2', 'y');
insert into shop_members (shop_id, user_id) values
  ('10000000-0000-0000-0000-000000000001', '00000000-0000-0000-0000-00000000000c');
insert into products (id, shop_id, name, price_cents) values
  ('20000000-0000-0000-0000-000000000001', '10000000-0000-0000-0000-000000000001', 'P1', 500),
  ('20000000-0000-0000-0000-000000000002', '10000000-0000-0000-0000-000000000002', 'P2', 300);

set local role authenticated;
select set_config('request.jwt.claims', '{"sub":"00000000-0000-0000-0000-00000000000a"}', true);

-- P1 is listed twice, and the caller tries to set its price.
select lives_ok($$select place_order('k1', 'home', 1, 2,
  '[{"product_id":"20000000-0000-0000-0000-000000000001","quantity":1,"price_cents":1,"unit_price_cents":1},
    {"product_id":"20000000-0000-0000-0000-000000000001","quantity":1},
    {"product_id":"20000000-0000-0000-0000-000000000002","quantity":1}]')$$, 'a customer places an order from two shops');
select results_eq('select shop_name_snapshot, status from order_slices order by 1',
  $$values ('S1', 'pending'), ('S2', 'pending')$$, 'one pending slice per shop');
select results_eq('select product_name_snapshot, quantity, unit_price_cents from order_items order by 1',
  $$values ('P1', 2, 500), ('P2', 1, 300)$$, 'repeated product merged, prices from the catalogue');
select results_eq($$select status, payment_deadline - created_at from orders$$,
  $$values ('awaiting_payment', interval '30 minutes')$$, 'awaiting payment, for 30 minutes');
select results_eq('select status, authorized_cents, captured_cents from payments',
  $$values ('requires_payment_method', 0, 0)$$, 'an empty payment is ready');

-- Retry
select is(place_order('k1', 'home', 1, 2,
  '[{"product_id":"20000000-0000-0000-0000-000000000002","quantity":1},
    {"product_id":"20000000-0000-0000-0000-000000000001","quantity":2}]'), (select id from orders), 'same key and basket returns the same order');
select is((select count(*)::int from orders) + (select count(*)::int from order_items), 3, 'the retry created nothing');
select throws_ok($$select place_order('k1', 'home', 1, 2, '[{"product_id":"20000000-0000-0000-0000-000000000001","quantity":3}]')$$,
  'P0001', 'this checkout key was used for a different order; start a new checkout', 'same key with a changed basket is refused');
select throws_ok($$select place_order('k1', 'work', 1, 2,
  '[{"product_id":"20000000-0000-0000-0000-000000000001","quantity":2},{"product_id":"20000000-0000-0000-0000-000000000002","quantity":1}]')$$,
  'P0001', 'this checkout key was used for a different order; start a new checkout', 'same key with a changed address is refused');

-- Bad input
select throws_ok($$select place_order('k2', 'home', 1, 2, '[]')$$, 'P0001', 'an order needs at least one item', 'empty basket');
select throws_ok($$select place_order('k2', 'home', 1, 2, null)$$, 'P0001', 'an order needs at least one item', 'no basket');
select throws_ok($$select place_order('k2', 'home', 1, 2, '[{"product_id":"20000000-0000-0000-0000-000000000001","quantity":-1}]')$$,
  'P0001', 'every item needs a product and a quantity above zero', 'negative quantity');
select throws_ok($$select place_order('k2', 'home', 1, 2, '[{"product_id":"20000000-0000-0000-0000-000000000009","quantity":1}]')$$,
  'P0001', 'unknown product', 'unknown product');
select throws_ok($$select place_order(' ', 'home', 1, 2, '[{"product_id":"20000000-0000-0000-0000-000000000001","quantity":1}]')$$,
  'P0001', 'an idempotency key is required', 'blank key');

-- Other people
select set_config('request.jwt.claims', '{"sub":"00000000-0000-0000-0000-00000000000b"}', true);
select isnt(place_order('k1', 'home', 1, 2, '[{"product_id":"20000000-0000-0000-0000-000000000001","quantity":1}]'),
  null, 'another customer can use the same key text');
select is((select count(*)::int from orders), 1, 'and gets their own order only');
select set_config('request.jwt.claims', '{"sub":"00000000-0000-0000-0000-00000000000c"}', true);
select is((select count(id)::int from order_slices), 0, 'the shop sees nothing before payment is authorized');
select throws_ok($$select place_order('k3', 'home', 1, 2, '[{"product_id":"20000000-0000-0000-0000-000000000001","quantity":1}]')$$,
  '42501', 'only customers can place orders', 'a non-customer cannot order');
set local role anon;
select throws_ok($$select place_order('k3', 'home', 1, 2, '[]')$$, '42501', null, 'anon cannot order');

reset role;
select * from finish();
rollback;
