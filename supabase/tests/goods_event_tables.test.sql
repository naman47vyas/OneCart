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

select plan(38);

-- B is also a member of shop 2, to check one shop against another.
insert into shop_members (shop_id, user_id) values
  ('10000000-0000-0000-0000-000000000002', '00000000-0000-0000-0000-00000000000b');

insert into order_otps (order_id, code) values ('30000000-0000-0000-0000-000000000001', '123456');
insert into order_events (order_id, slice_id, event_type) values
  ('30000000-0000-0000-0000-000000000001', '40000000-0000-0000-0000-000000000001', 'slice_accepted'),
  ('30000000-0000-0000-0000-000000000001', null, 'receipt_confirmed');
insert into notifications (customer_id, order_id, event_type, message_snapshot, idempotency_key)
  values ('00000000-0000-0000-0000-00000000000a', '30000000-0000-0000-0000-000000000001', 'order_placed', 'hi', 'n1');

-- Door code
select lives_ok('update order_otps set failed_attempts = 5', 'five wrong guesses are counted');
select throws_ok('update order_otps set failed_attempts = 6', '23514', null, 'there is no sixth guess');

-- Events
select throws_ok($$insert into order_events (order_id, slice_id, event_type)
  values ('30000000-0000-0000-0000-000000000001', '40000000-0000-0000-0000-000000000001', 'slice_timed_out')$$,
  '23505', null, 'a shop responds once per slice, timeout included');
select throws_ok($$insert into order_events (order_id, event_type)
  values ('30000000-0000-0000-0000-000000000001', 'receipt_confirmed')$$, '23505', null, 'receipt confirmed once per order');
select throws_ok($$insert into order_events (order_id, event_type)
  values ('30000000-0000-0000-0000-000000000001', 'slice_lost')$$, '23514', null, 'a slice event names its slice');

-- Substitutions: 2 x $5 replaced
select throws_ok($$insert into substitutions (shop_id, order_item_id, replacement_product_id, replacement_name_snapshot, actor_user_id, original_quantity, original_unit_price_cents, replacement_quantity, replacement_unit_price_cents)
  values ('10000000-0000-0000-0000-000000000001', '60000000-0000-0000-0000-000000000001', '20000000-0000-0000-0000-000000000003', 'P3', '00000000-0000-0000-0000-00000000000c', 2, 500, 3, 400)$$,
  '23514', null, 'a dearer total is refused even at a lower unit price');
select throws_ok($$insert into substitutions (shop_id, order_item_id, replacement_product_id, replacement_name_snapshot, actor_user_id, original_quantity, original_unit_price_cents, replacement_quantity, replacement_unit_price_cents)
  values ('10000000-0000-0000-0000-000000000001', '60000000-0000-0000-0000-000000000001', '20000000-0000-0000-0000-000000000003', 'P3', '00000000-0000-0000-0000-00000000000c', 2, 900, 2, 400)$$,
  '23503', null, 'the original price must be the item''s real price');
select throws_ok($$insert into substitutions (shop_id, order_item_id, replacement_product_id, replacement_name_snapshot, actor_user_id, original_quantity, original_unit_price_cents, replacement_quantity, replacement_unit_price_cents)
  values ('10000000-0000-0000-0000-000000000001', '60000000-0000-0000-0000-000000000001', '20000000-0000-0000-0000-000000000002', 'P2', '00000000-0000-0000-0000-00000000000c', 2, 500, 1, 300)$$,
  '23503', null, 'the replacement must be the same shop''s product');
select lives_ok($$insert into substitutions (shop_id, order_item_id, replacement_product_id, replacement_name_snapshot, actor_user_id, original_quantity, original_unit_price_cents, replacement_quantity, replacement_unit_price_cents)
  values ('10000000-0000-0000-0000-000000000001', '60000000-0000-0000-0000-000000000001', '20000000-0000-0000-0000-000000000003', 'P3', '00000000-0000-0000-0000-00000000000c', 2, 500, 2, 400)$$,
  'a cheaper replacement is allowed');

-- Handover
insert into handover_confirmations (shop_id, driver_id, order_item_id, driver_assignment_id, event_type, actor_user_id, quantity) values
  ('10000000-0000-0000-0000-000000000001', '00000000-0000-0000-0000-00000000000d', '60000000-0000-0000-0000-000000000001', '70000000-0000-0000-0000-00000000000d', 'shop_handed_over', '00000000-0000-0000-0000-00000000000c', 2),
  ('10000000-0000-0000-0000-000000000001', '00000000-0000-0000-0000-00000000000d', '60000000-0000-0000-0000-000000000001', '70000000-0000-0000-0000-00000000000d', 'driver_received', '00000000-0000-0000-0000-00000000000d', 2);
select throws_ok($$insert into handover_confirmations (shop_id, driver_id, order_item_id, driver_assignment_id, event_type, actor_user_id, quantity)
  values ('10000000-0000-0000-0000-000000000001', '00000000-0000-0000-0000-00000000000d', '60000000-0000-0000-0000-000000000001', '70000000-0000-0000-0000-00000000000d', 'shop_handed_over', '00000000-0000-0000-0000-00000000000c', 2)$$,
  '23505', null, 'each side confirms an item once');
select throws_ok($$insert into handover_confirmations (shop_id, driver_id, order_item_id, driver_assignment_id, event_type, actor_user_id, quantity)
  values ('10000000-0000-0000-0000-000000000002', '00000000-0000-0000-0000-00000000000e', '60000000-0000-0000-0000-000000000001', '70000000-0000-0000-0000-00000000000e', 'shop_handed_over', '00000000-0000-0000-0000-00000000000c', 2)$$,
  '23503', null, 'a shop cannot hand over another shop''s item');
select throws_ok($$insert into handover_confirmations (shop_id, driver_id, order_item_id, driver_assignment_id, event_type, actor_user_id, quantity)
  values ('10000000-0000-0000-0000-000000000001', '00000000-0000-0000-0000-00000000000d', '60000000-0000-0000-0000-000000000001', '70000000-0000-0000-0000-00000000000e', 'driver_received', '00000000-0000-0000-0000-00000000000d', 1)$$,
  '23503', null, 'a driver cannot use another driver''s assignment');

-- Deliveries
select throws_ok($$insert into deliveries (order_id, driver_assignment_id, event_type)
  values ('30000000-0000-0000-0000-000000000001', '70000000-0000-0000-0000-00000000000d', 'delivered')$$,
  '23514', null, 'delivered requires proof');
select throws_ok($$insert into deliveries (order_id, driver_assignment_id, event_type, proof_at, latitude, longitude)
  values ('30000000-0000-0000-0000-000000000001', '70000000-0000-0000-0000-00000000000d', 'delivered', now(), 1, 1)$$,
  '23514', null, 'proof needs a photo or signature');
select throws_ok($$insert into deliveries (order_id, driver_assignment_id, event_type)
  values ('30000000-0000-0000-0000-000000000001', '70000000-0000-0000-0000-00000000000d', 'failed')$$,
  '23514', null, 'a failure needs a reason');
select lives_ok($$insert into deliveries (order_id, driver_assignment_id, event_type, failure_reason) values
  ('30000000-0000-0000-0000-000000000001', '70000000-0000-0000-0000-00000000000d', 'failed', 'nobody_answered'),
  ('30000000-0000-0000-0000-000000000001', '70000000-0000-0000-0000-00000000000d', 'failed', 'nobody_answered')$$,
  'nobody answering is not final');
select lives_ok($$insert into deliveries (id, order_id, driver_assignment_id, event_type, proof_at, latitude, longitude, photo_url)
  values ('80000000-0000-0000-0000-000000000001', '30000000-0000-0000-0000-000000000001', '70000000-0000-0000-0000-00000000000d', 'delivered', now(), 1, 1, 'photo')$$,
  'delivered with full proof');
select throws_ok($$insert into deliveries (order_id, driver_assignment_id, event_type, failure_reason)
  values ('30000000-0000-0000-0000-000000000001', '70000000-0000-0000-0000-00000000000d', 'failed', 'deadline_passed')$$,
  '23505', null, 'one final outcome per order');

-- Claims
insert into claims (id, order_id, slice_id, delivery_id, event_type, actor_user_id) values
  ('90000000-0000-0000-0000-000000000001', '30000000-0000-0000-0000-000000000001', '40000000-0000-0000-0000-000000000001',
   '80000000-0000-0000-0000-000000000001', 'opened', '00000000-0000-0000-0000-00000000000a');
select throws_ok($$insert into claims (order_id, slice_id, event_type, actor_user_id)
  values ('30000000-0000-0000-0000-000000000001', '40000000-0000-0000-0000-000000000001', 'opened', '00000000-0000-0000-0000-00000000000a')$$,
  '23505', null, 'one claim per slice');
select throws_ok($$insert into claims (order_id, slice_id, claim_id, event_type, actor_user_id)
  values ('30000000-0000-0000-0000-000000000001', '40000000-0000-0000-0000-000000000001', '90000000-0000-0000-0000-000000000001', 'rejected', '00000000-0000-0000-0000-00000000000b')$$,
  '23514', null, 'a decision needs a reason');
insert into claims (order_id, slice_id, claim_id, event_type, actor_user_id, decision_reason) values
  ('30000000-0000-0000-0000-000000000001', '40000000-0000-0000-0000-000000000001', '90000000-0000-0000-0000-000000000001', 'rejected', '00000000-0000-0000-0000-00000000000b', 'proof holds');
select throws_ok($$insert into claims (order_id, slice_id, claim_id, event_type, actor_user_id, decision_reason)
  values ('30000000-0000-0000-0000-000000000001', '40000000-0000-0000-0000-000000000001', '90000000-0000-0000-0000-000000000001', 'accepted', '00000000-0000-0000-0000-00000000000b', 'x')$$,
  '23505', null, 'one decision per claim');

-- Notifications
select throws_ok($$insert into notifications (customer_id, order_id, event_type, message_snapshot, idempotency_key)
  values ('00000000-0000-0000-0000-00000000000b', '30000000-0000-0000-0000-000000000001', 'x', 'hi', 'n2')$$,
  '23503', null, 'a notification goes to the order''s own customer');
select throws_ok($$insert into notifications (customer_id, order_id, event_type, message_snapshot, idempotency_key)
  values ('00000000-0000-0000-0000-00000000000a', '30000000-0000-0000-0000-000000000001', 'x', 'hi', 'n1')$$,
  '23505', null, 'a message is written once');

set local role authenticated;

select set_config('request.jwt.claims', '{"sub":"00000000-0000-0000-0000-00000000000a"}', true);
select results_eq('select code from order_otps', array['123456'], 'customer A reads their door code');
select is((select count(*)::int from notifications) + (select count(*)::int from substitutions), 2, 'customer A reads their messages and substitutions');
select throws_ok('select failed_attempts from order_otps', '42501', null, 'the guess count is not readable');

select set_config('request.jwt.claims', '{"sub":"00000000-0000-0000-0000-00000000000b"}', true);
select is((select count(code)::int from order_otps) + (select count(*)::int from notifications) + (select count(*)::int from substitutions)
  + (select count(id)::int from handover_confirmations),
  0, 'another customer, also in another shop, reads nothing of A''s order');

select set_config('request.jwt.claims', '{"sub":"00000000-0000-0000-0000-00000000000c"}', true);
select is((select count(code)::int from order_otps), 0, 'shop cannot read the door code');
select is((select count(*)::int from substitutions), 1, 'shop reads its own substitution');
select results_eq('select event_type, quantity from handover_confirmations order by 1',
  $$values ('driver_received', 2), ('shop_handed_over', 2)$$, 'shop reads both sides of its handover');
select throws_ok('select driver_id from handover_confirmations', '42501', null, 'login IDs on a handover are not readable');

select set_config('request.jwt.claims', '{"sub":"00000000-0000-0000-0000-00000000000d"}', true);
select is((select count(code)::int from order_otps), 0, 'driver cannot read the door code');
select results_eq('select event_type from handover_confirmations', array['driver_received'], 'driver reads only the handover they confirmed');
select results_eq('select decision, decision_reason from get_claims_on_my_deliveries()',
  $$values ('rejected', 'proof holds')$$, 'delivering driver reads the claim and its decision');

select set_config('request.jwt.claims', '{"sub":"00000000-0000-0000-0000-00000000000e"}', true);
select is((select count(*)::int from get_claims_on_my_deliveries()), 0, 'dropped-out driver does not see the claim');
select is((select count(id)::int from handover_confirmations), 0, 'dropped-out driver does not see another driver''s handover');
select throws_ok('select * from deliveries', '42501', null, 'deliveries are closed to clients');

set local role anon;
select throws_ok('select * from get_claims_on_my_deliveries()', '42501', null, 'anon cannot read claims');

reset role;
select * from finish();
rollback;
