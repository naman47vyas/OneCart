-- Everything runs in one transaction and is rolled back.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path = public, extensions;
select plan(18);

insert into auth.users (id, email) values ('00000000-0000-0000-0000-00000000000a', 'a@test.local');
insert into customers (user_id, display_name) values ('00000000-0000-0000-0000-00000000000a', 'A');
insert into shops (id, name, pickup_address) values ('10000000-0000-0000-0000-000000000001', 'S1', 'x');
insert into products (id, shop_id, name, price_cents) values
  ('20000000-0000-0000-0000-000000000001', '10000000-0000-0000-0000-000000000001', 'P1', 500);

create temp table t (name text primary key, id uuid) on commit drop;
grant all on t to authenticated, service_role;
set local role authenticated;
select set_config('request.jwt.claims', '{"sub":"00000000-0000-0000-0000-00000000000a"}', true);
insert into t select 'o' || n, place_order('k' || n, 'home', 1, 1,
  '[{"product_id":"20000000-0000-0000-0000-000000000001","quantity":2}]') from generate_series(1, 2) n;
reset role;

create function pg_temp.start(p_name text) returns text language sql as $$
  select idempotency_key from t, public.start_authorization(t.id, '00000000-0000-0000-0000-00000000000a')
  where name = p_name $$;
create function pg_temp.key(p_name text, n int) returns text language sql as $$
  select 'order-' || id || '-authorize-' || n from t where name = p_name $$;

select ok(has_function_privilege('service_role', 'record_open_authorization_failed(text, text, text)', 'EXECUTE')
      and has_function_privilege('service_role', 'abandon_authorization(text)', 'EXECUTE'), 'the backend can call both functions');
select is(pg_temp.start('o1'), pg_temp.key('o1', 1), 'first attempt');
select is(pg_temp.start('o2'), pg_temp.key('o2', 1), 'first attempt on another order');
select save_payment_intent(p.id, 'pi_' || t.name) from payments p join t on t.id = p.order_id;

-- A failed challenge, reported without our key
select ok(record_open_authorization_failed('pi_o1', 'payment_intent_authentication_failure', 'Not approved.'),
  'a failed challenge closes the open attempt');
select ok(not record_open_authorization_failed('pi_o1', 'payment_intent_authentication_failure', 'Not approved.'),
  'the same event again changes nothing');
select results_eq($$select o.status, p.decline_reason from orders o join payments p on p.order_id = o.id join t on t.id = o.id where name = 'o1'$$,
  $$values ('awaiting_payment', 'Not approved.')$$, 'the order still waits, and the reason is kept');
select results_eq($$select idempotency_key, stripe_error_code from payment_attempts where event_type = 'failed'$$,
  $$select pg_temp.key('o1', 1), 'payment_intent_authentication_failure'$$, 'only this order''s attempt failed');
select throws_ok($$select record_open_authorization_failed('pi_none', 'x', 'x')$$, 'P0001', 'unknown PaymentIntent', 'an unknown PaymentIntent is refused');

-- An abandoned challenge
select ok(abandon_authorization(pg_temp.key('o2', 1)), 'an unfinished challenge can be abandoned');
select is(pg_temp.start('o2'), pg_temp.key('o2', 2), 'the next card gets the next key');
select ok(not abandon_authorization(pg_temp.key('o2', 1)), 'abandoning the first again changes nothing');
select is(pg_temp.start('o2'), pg_temp.key('o2', 2), 'and leaves the second attempt open');
select results_eq($$select decline_reason from payments p join t on t.id = p.order_id where name = 'o2'$$,
  $$values (null::text)$$, 'abandoning is not shown as a decline');
select is((select count(*)::int from order_events e join t on t.id = e.order_id where name = 'o2' and event_type = 'payment_failed'),
  0, 'and is not a payment_failed event');
select throws_ok($$select abandon_authorization('nope')$$, 'P0001', 'unknown authorization attempt', 'an unknown key is refused');

-- The old challenge completes after all: the hold still counts, once
select is(record_authorization_succeeded('pi_o2', 1000, now() + interval '7 days'), 'opened', 'a late success opens the order');
select ok(not abandon_authorization(pg_temp.key('o2', 2)), 'a successful attempt cannot be abandoned');
select is(record_authorization_succeeded('pi_o2', 1000, now() + interval '7 days'), 'already_recorded', 'and opens it only once');

select * from finish();
rollback;
