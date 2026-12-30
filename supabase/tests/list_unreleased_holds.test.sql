-- Everything runs in one transaction and is rolled back.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path = public, extensions;
select plan(6);

insert into auth.users (id, email) values ('00000000-0000-0000-0000-00000000000a', 'a@test.local');
insert into customers (user_id, display_name) values ('00000000-0000-0000-0000-00000000000a', 'A');
create temp table c (n int, order_status text, payment_status text, captured int, pi text) on commit drop;
insert into c values
  (1, 'cancelled',        'requires_capture',        0,    'pi_test_held'),
  (2, 'cancelled',        'requires_payment_method', 0,    'pi_test_no_hold'),
  (3, 'cancelled',        'canceled',                0,    'pi_test_released'),
  (4, 'cancelled',        'requires_payment_method', 0,    null),
  (5, 'cancelled',        'succeeded',               1000, 'pi_test_captured'),
  (6, 'open',             'requires_capture',        0,    'pi_test_open'),
  (7, 'awaiting_payment', 'requires_action',         0,    'pi_test_waiting');
insert into orders (id, customer_id, status, delivery_address_snapshot, delivery_latitude, delivery_longitude, idempotency_key)
select ('30000000-0000-0000-0000-00000000000' || n)::uuid, '00000000-0000-0000-0000-00000000000a', order_status, 'home', 1, 1, 'k' || n from c;
insert into payments (order_id, status, authorized_cents, captured_cents, stripe_payment_intent_id)
select ('30000000-0000-0000-0000-00000000000' || n)::uuid, payment_status, 1000, captured, pi from c;

select results_eq($$select order_id, stripe_payment_intent_id from list_unreleased_holds() where stripe_payment_intent_id like 'pi_test_%'$$,
  $$values ('30000000-0000-0000-0000-000000000001'::uuid, 'pi_test_held'), ('30000000-0000-0000-0000-000000000002', 'pi_test_no_hold')$$,
  'only cancelled orders with a live PaymentIntent and nothing captured');
select is((select count(*)::int from list_unreleased_holds() where stripe_payment_intent_id is null), 0, 'never without a PaymentIntent');

select record_payment_canceled('pi_test_held');
select is((select count(*)::int from list_unreleased_holds() where stripe_payment_intent_id = 'pi_test_held'), 0, 'gone once released');

select is(has_function_privilege('service_role', 'public.list_unreleased_holds()', 'EXECUTE'), true, 'the backend can call it');
select is(has_function_privilege('authenticated', 'public.list_unreleased_holds()', 'EXECUTE'), false, 'a logged in client cannot');
select is(has_function_privilege('anon', 'public.list_unreleased_holds()', 'EXECUTE'), false, 'nor an anonymous one');

select * from finish();
rollback;
