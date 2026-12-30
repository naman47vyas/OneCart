-- Everything runs in one transaction and is rolled back.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path = public, extensions;
select plan(18);

insert into auth.users (id, email) values ('00000000-0000-0000-0000-00000000000a', 'a@test.local');
insert into customers (user_id, display_name) values ('00000000-0000-0000-0000-00000000000a', 'A');
insert into orders (id, customer_id, status, delivery_address_snapshot, delivery_latitude, delivery_longitude, idempotency_key)
select ('30000000-0000-0000-0000-00000000000' || n)::uuid, '00000000-0000-0000-0000-00000000000a', 'cancelled', 'home', 1, 1, 'k' || n
from generate_series(1, 3) n;
insert into payments (order_id, status, authorized_cents, captured_cents, stripe_payment_intent_id) values
  ('30000000-0000-0000-0000-000000000001', 'requires_capture', 1000, 0, 'pi_1'),
  ('30000000-0000-0000-0000-000000000002', 'succeeded', 1000, 1000, 'pi_2'),
  ('30000000-0000-0000-0000-000000000003', 'requires_capture', 1000, 0, 'pi_3');

select is(start_cancellation('pi_1'), 'order-30000000-0000-0000-0000-000000000001-cancel-1', 'the first attempt');
select is(start_cancellation('pi_1'), 'order-30000000-0000-0000-0000-000000000001-cancel-1', 'no answer yet: the same key again');
select is((select count(*)::int from payment_attempts where action = 'cancel'), 1, 'and only one started row');

select ok(record_cancellation_failed('order-30000000-0000-0000-0000-000000000001-cancel-1', 'api_error'), 'a failure is recorded');
select ok(not record_cancellation_failed('order-30000000-0000-0000-0000-000000000001-cancel-1', 'api_error'), 'once');
select is(start_cancellation('pi_1'), 'order-30000000-0000-0000-0000-000000000001-cancel-2', 'after a failure: the next key');
select is((select status from payments where stripe_payment_intent_id = 'pi_1'), 'requires_capture', 'a failure leaves the hold on record');

select ok(record_payment_canceled('pi_1'), 'the cancellation is recorded');
select results_eq($$select event_type, amount_cents, idempotency_key from payment_attempts where action = 'cancel' order by id$$,
  $$values ('started', 1000, 'order-30000000-0000-0000-0000-000000000001-cancel-1'),
           ('failed', 1000, 'order-30000000-0000-0000-0000-000000000001-cancel-1'),
           ('started', 1000, 'order-30000000-0000-0000-0000-000000000001-cancel-2'),
           ('succeeded', 1000, 'order-30000000-0000-0000-0000-000000000001-cancel-2')$$, 'every attempt is on record');
select is(start_cancellation('pi_1'), null, 'a canceled payment needs no further attempt');
select ok(not record_cancellation_failed('order-30000000-0000-0000-0000-000000000001-cancel-2', 'api_error'), 'a late failure cannot undo the success');

select ok(record_payment_canceled('pi_3'), 'Stripe can cancel without us asking');
select is((select count(*)::int from payment_attempts a join payments p on p.id = a.payment_id where p.stripe_payment_intent_id = 'pi_3'),
  0, 'which is not an attempt of ours');

select throws_ok($$select start_cancellation('pi_2')$$, 'P0001', 'a captured payment cannot be canceled', 'captured money is not canceled');
select throws_ok($$select start_cancellation('pi_none')$$, 'P0001', 'unknown PaymentIntent', 'an unknown PaymentIntent is refused');
select throws_ok($$select record_cancellation_failed('nope', 'x')$$, 'P0001', 'unknown cancellation attempt', 'an unknown key is refused');

select ok(bool_and(has_function_privilege('service_role', f, 'EXECUTE')), 'the backend can call all three')
from unnest(array['public.start_cancellation(text)', 'public.record_cancellation_failed(text, text)', 'public.record_payment_canceled(text)']) f;
select ok(not bool_or(has_function_privilege(r, f, 'EXECUTE')), 'clients can call none')
from unnest(array['public.start_cancellation(text)', 'public.record_cancellation_failed(text, text)', 'public.record_payment_canceled(text)']) f,
     unnest(array['anon', 'authenticated']) r;

select * from finish();
rollback;
