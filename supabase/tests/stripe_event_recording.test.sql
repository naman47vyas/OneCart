-- Everything runs in one transaction and is rolled back.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path = public, extensions;
select plan(7);

-- Called as the backend's role, which cannot write to the table directly.
set local role service_role;
select is(record_stripe_event('evt_test_1', 'payment_intent.succeeded', '2026-12-31 00:00+00', 'pi_1', '{"n": 1}'),
  true, 'a new event is recorded');
select is(record_stripe_event('evt_test_1', 'payment_intent.succeeded', '2026-12-31 00:00+00', 'pi_1', '{"n": 2}'),
  false, 'the same event again is a duplicate');
reset role;

select is((select count(*)::int from stripe_events where stripe_event_id = 'evt_test_1'), 1, 'it is stored once');
select results_eq($$select event_type, occurred_at, stripe_object_id, payload from stripe_events where stripe_event_id = 'evt_test_1'$$,
  $$values ('payment_intent.succeeded', '2026-12-31 00:00+00'::timestamptz, 'pi_1', '{"n": 1}'::jsonb)$$, 'as it first arrived');

select is(has_function_privilege('service_role', 'public.record_stripe_event(text, text, timestamptz, text, jsonb)', 'EXECUTE'),
  true, 'the backend can record events');
select is(has_function_privilege('authenticated', 'public.record_stripe_event(text, text, timestamptz, text, jsonb)', 'EXECUTE'),
  false, 'a logged in client cannot');
select is(has_function_privilege('anon', 'public.record_stripe_event(text, text, timestamptz, text, jsonb)', 'EXECUTE'),
  false, 'and neither can an anonymous one');

select * from finish();
rollback;
