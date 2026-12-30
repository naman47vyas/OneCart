-- Everything runs in one transaction and is rolled back.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path = public, extensions;
select plan(37);

-- a, b: customers. c: member of the shop.
insert into auth.users (id, email)
select ('00000000-0000-0000-0000-00000000000' || c)::uuid, c || '@test.local'
from unnest(array['a','b','c']) c;
insert into customers (user_id, display_name) values
  ('00000000-0000-0000-0000-00000000000a', 'A'), ('00000000-0000-0000-0000-00000000000b', 'B');
insert into shops (id, name, pickup_address) values ('10000000-0000-0000-0000-000000000001', 'S1', 'x');
insert into shop_members (shop_id, user_id) values
  ('10000000-0000-0000-0000-000000000001', '00000000-0000-0000-0000-00000000000c');
insert into products (id, shop_id, name, price_cents) values
  ('20000000-0000-0000-0000-000000000001', '10000000-0000-0000-0000-000000000001', 'P1', 500);

-- Order 1 gets paid, order 2 is never paid, order 3 is paid just after
-- the job cancelled it, order 4 after its deadline but before the job ran.
create temp table t (name text primary key, id uuid) on commit drop;
grant all on t to authenticated, service_role;
set local role authenticated;
select set_config('request.jwt.claims', '{"sub":"00000000-0000-0000-0000-00000000000a"}', true);
insert into t select 'o' || n, place_order('k' || n, 'home', 1, 1,
  '[{"product_id":"20000000-0000-0000-0000-000000000001","quantity":2}]') from generate_series(1, 4) n;

-- The backend's role from here
set local role service_role;
select throws_ok($$select start_authorization((select id from t where name = 'o1'), '00000000-0000-0000-0000-00000000000b')$$,
  '42501', 'order not found', 'nobody can pay for another customer''s order');
select results_eq($$select amount_cents, idempotency_key, stripe_payment_intent_id
  from start_authorization((select id from t where name = 'o1'), '00000000-0000-0000-0000-00000000000a')$$,
  $$select 1000, 'order-' || id || '-authorize-1', null::text from t where name = 'o1'$$, 'first attempt, for the order total');
select results_eq($$select idempotency_key from start_authorization((select id from t where name = 'o1'), '00000000-0000-0000-0000-00000000000a')$$,
  $$select 'order-' || id || '-authorize-1' from t where name = 'o1'$$, 'an unresolved attempt keeps its key');

reset role;
select lives_ok($$select save_payment_intent(p.id, 'pi_' || t.name) from payments p join t on t.id = p.order_id$$, 'PaymentIntents are saved');
select throws_ok($$select save_payment_intent(p.id, 'pi_other') from payments p join t on t.id = p.order_id where t.name = 'o1'$$,
  'P0001', 'payment not found, or it already has another PaymentIntent', 'an order never gets a second PaymentIntent');

-- Declined
select ok((select record_authorization_failed('order-' || id || '-authorize-1', 'card_declined', 'Your card was declined.') from t where name = 'o1'),
  'a decline is recorded');
select ok((select not record_authorization_failed('order-' || id || '-authorize-1', 'card_declined', 'Your card was declined.') from t where name = 'o1'),
  'the same decline again changes nothing');
set local role authenticated;
select results_eq($$select o.status, p.decline_reason from orders o join payments p on p.order_id = o.id join t on t.id = o.id where t.name = 'o1'$$,
  $$values ('awaiting_payment', 'Your card was declined.')$$, 'the customer sees why, and the order still waits');
select set_config('request.jwt.claims', '{"sub":"00000000-0000-0000-0000-00000000000c"}', true);
select is((select count(id)::int from order_slices), 0, 'the shop sees nothing after a decline');
reset role;

-- Second card
select results_eq($$select idempotency_key, stripe_payment_intent_id
  from start_authorization((select id from t where name = 'o1'), '00000000-0000-0000-0000-00000000000a')$$,
  $$select 'order-' || id || '-authorize-2', 'pi_o1' from t where name = 'o1'$$, 'the next card gets a new key on the same PaymentIntent');
select ok((select not record_authorization_failed('order-' || id || '-authorize-1', 'card_declined', 'x') from t where name = 'o1'),
  'a late webhook about the first card does not fail the second');
select throws_ok($$select record_authorization_succeeded('pi_o1', 999, now())$$,
  'P0001', 'authorized amount does not match the order total', 'a wrong amount is refused');
select is(record_authorization_succeeded('pi_o1', 1000, now() + interval '7 days'), 'opened', 'the hold opens the order');
select is(record_authorization_succeeded('pi_o1', 1000, now() + interval '7 days'), 'already_recorded', 'the webhook repeating it changes nothing');
select results_eq($$select o.status, p.status, p.authorized_cents, p.captured_cents, p.decline_reason
  from orders o join payments p on p.order_id = o.id join t on t.id = o.id where t.name = 'o1'$$,
  $$values ('open', 'requires_capture', 1000, 0, null::text)$$, 'held, not charged');
select results_eq($$select a.event_type from payment_attempts a join payments p on p.id = a.payment_id join t on t.id = p.order_id where t.name = 'o1' order by a.id$$,
  array['started', 'failed', 'started', 'succeeded'], 'every attempt is on record');
select is((select response_deadline - now() from order_slices s join t on t.id = s.order_id where t.name = 'o1'),
  interval '15 minutes', 'the shop has 15 minutes to respond');
set local role authenticated;
select is((select count(id)::int from order_slices), 1, 'the shop now sees its slice');
reset role;
select throws_ok($$select start_authorization((select id from t where name = 'o1'), '00000000-0000-0000-0000-00000000000a')$$,
  'P0001', 'this order is not awaiting payment', 'a paid order cannot be paid again');

-- Timeout
select is((select count(*)::int from expire_unpaid_orders()), 0, 'nothing expires early');
update orders set payment_deadline = now();
select throws_ok($$select start_authorization((select id from t where name = 'o2'), '00000000-0000-0000-0000-00000000000a')$$,
  'P0001', 'this order is not awaiting payment', 'no new attempt after the deadline');
select is(record_authorization_succeeded('pi_o4', 1000, now() + interval '7 days'), 'cancel_hold', 'a hold after the deadline must be released, job or no job');
select is(record_authorization_succeeded('pi_o4', 1000, now() + interval '7 days'), 'cancel_hold', 'the webhook repeating it gets the same answer');
select results_eq($$select o.status, s.response_deadline from orders o join order_slices s on s.order_id = o.id join t on t.id = o.id where t.name = 'o4'$$,
  $$values ('awaiting_payment', null::timestamptz)$$, 'it does not open the order');
select results_eq('select stripe_payment_intent_id from expire_unpaid_orders() order by 1',
  array['pi_o2', 'pi_o3', 'pi_o4'], 'unpaid orders expire, the paid one does not');
select is((select count(*)::int from expire_unpaid_orders()), 0, 'running the job again does nothing');
select results_eq($$select o.status, s.status from orders o join order_slices s on s.order_id = o.id join t on t.id = o.id where t.name = 'o2'$$,
  $$values ('cancelled', 'cancelled')$$, 'the order and its slice are cancelled');
select results_eq($$select n.event_type, n.message_snapshot, n.idempotency_key from notifications n join t on t.id = n.order_id where t.name = 'o2'$$,
  $$select 'payment_timed_out', 'Your order was cancelled because payment was not completed within 30 minutes. You have not been charged. Start a new order whenever you are ready.',
           'order-' || id || '-payment-timeout' from t where name = 'o2'$$, 'the customer is told once, in the agreed words');

-- Stripe approved order 3 just before it was cancelled
select is(record_authorization_succeeded('pi_o3', 1000, now() + interval '7 days'), 'cancel_hold', 'a hold on a cancelled order must be released');
select is(record_authorization_succeeded('pi_o3', 1000, now() + interval '7 days'), 'cancel_hold', 'and asking again says the same until it is');
select results_eq($$select o.status, s.response_deadline from orders o join order_slices s on s.order_id = o.id join t on t.id = o.id where t.name = 'o3'$$,
  $$values ('cancelled', null::timestamptz)$$, 'the late hold does not reopen the order or show it to the shop');

-- Cancelled at Stripe
select ok(record_payment_canceled('pi_o3'), 'the cancellation is recorded');
select ok(not record_payment_canceled('pi_o3'), 'recording it again changes nothing');
select is((select status from payments where stripe_payment_intent_id = 'pi_o3'), 'canceled', 'the payment is canceled');
select is(record_authorization_succeeded('pi_o3', 1000, now() + interval '7 days'), 'already_recorded', 'a released hold is not asked for again');
select throws_ok($$select record_payment_canceled('pi_nope')$$, 'P0001', 'unknown PaymentIntent', 'an unknown PaymentIntent is refused');
update payments set status = 'succeeded', captured_cents = 1000 where stripe_payment_intent_id = 'pi_o1';
select throws_ok($$select record_payment_canceled('pi_o1')$$, 'P0001', 'a captured payment cannot be canceled', 'captured money cannot be marked canceled');

select * from finish();
rollback;
