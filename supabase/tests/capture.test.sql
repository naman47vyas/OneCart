-- Everything runs in one transaction and is rolled back, so now() never moves.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path = public, extensions;
select plan(49);

-- a: customer. d, e: drivers. 1, 2: members of shops A and B.
create function pg_temp.u(c text) returns uuid language sql as $$ select ('00000000-0000-0000-0000-00000000000' || c)::uuid $$;
create function pg_temp.p(n int) returns uuid language sql as $$ select ('20000000-0000-0000-0000-00000000000' || n)::uuid $$;
insert into auth.users (id, email) select pg_temp.u(c), c || '@test.local' from unnest(array['a','d','e','1','2']) c;
insert into customers (user_id, display_name) values (pg_temp.u('a'), 'A');
insert into drivers (user_id, display_name) values (pg_temp.u('d'), 'Dana'), (pg_temp.u('e'), 'Eli');
insert into shops (id, name, pickup_address)
select ('10000000-0000-0000-0000-00000000000' || n)::uuid, 'Shop ' || chr(64 + n), 'x' from generate_series(1, 2) n;
insert into shop_members (shop_id, user_id)
select ('10000000-0000-0000-0000-00000000000' || n)::uuid, pg_temp.u(n::text) from generate_series(1, 2) n;
insert into products (id, shop_id, name, price_cents)
select pg_temp.p(n), ('10000000-0000-0000-0000-00000000000' || shop)::uuid, name, cents
from (values (1, 1, 'Milk', 250), (2, 1, 'Bread', 300), (3, 1, 'Oat Milk', 175), (4, 2, 'Soap', 200)) v (n, shop, name, cents);

create temp table t (name text primary key, id uuid) on commit drop;
create function pg_temp.o(p_name text) returns uuid language sql as $$ select id from t where name = p_name $$;
create function pg_temp.login(c text) returns void language sql as $$
  select set_config('request.jwt.claims', json_build_object('sub', pg_temp.u(c))::text, true) $$;
create function pg_temp.slice(p_name text, n int) returns uuid language sql as $$
  select id from public.order_slices where order_id = pg_temp.o(p_name) and shop_id = ('10000000-0000-0000-0000-00000000000' || n)::uuid $$;
create function pg_temp.item(p_name text, n int) returns uuid language sql as $$
  select i.id from public.order_items i join public.order_slices s on s.id = i.slice_id where s.order_id = pg_temp.o(p_name) and i.product_id = pg_temp.p(n) $$;
-- A paid order for 2 Milk, 1 Bread and 1 Soap, or a selection.
create function pg_temp.place(p_name text, p_products int[] default array[1, 2, 4]) returns void language plpgsql as $$
declare v_id uuid;
begin
  perform pg_temp.login('a');
  v_id := public.place_order(p_name, 'home', 1, 1, (select jsonb_agg(jsonb_build_object(
    'product_id', pg_temp.p(n), 'quantity', case n when 1 then 2 else 1 end)) from unnest(p_products) n));
  insert into t values (p_name, v_id);
  perform public.save_payment_intent(a.payment_id, 'pi_test_' || p_name) from public.start_authorization(v_id, pg_temp.u('a')) a;
  perform public.record_authorization_succeeded('pi_test_' || p_name, public.order_total_cents(v_id), now() + interval '7 days');
end $$;
create function pg_temp.accept(p_name text) returns void language plpgsql as $$
begin
  for n in 1..2 loop
    perform pg_temp.login(n::text);
    perform public.respond_to_slice(s.id, true) from public.order_slices s where s.id = pg_temp.slice(p_name, n) and s.status = 'pending';
  end loop;
end $$;
create function pg_temp.claim(p_name text, c text default 'd') returns uuid language plpgsql as $$
begin
  perform pg_temp.login(c);
  return public.claim_delivery(pg_temp.o(p_name));
end $$;
-- Quantities as '{"1": 2}', by product number.
create function pg_temp.confirm(p_side text, c text, p_name text, n int, p_quantities jsonb) returns void language plpgsql as $$
declare
  v_slice uuid := pg_temp.slice(p_name, n);
  v_items jsonb := (select coalesce(jsonb_agg(jsonb_build_object('order_item_id', pg_temp.item(p_name, key::int), 'quantity', value::int)), '[]')
                    from jsonb_each_text(p_quantities));
begin
  perform pg_temp.login(c);
  set local role authenticated;
  if p_side = 'shop' then perform public.mark_shop_handover(v_slice, v_items);
  else perform public.mark_driver_received(v_slice, v_items); end if;
  -- What a commit does, still as the caller.
  set constraints all immediate;
  set constraints all deferred;
  reset role;
end $$;
create function pg_temp.status(p_name text, n int) returns text language sql as $$ select status from public.order_slices where id = pg_temp.slice(p_name, n) $$;
create function pg_temp.owed(p_name text, n int) returns int language sql as $$
  select coalesce(-sum(amount_cents), 0)::int from public.ledger_entries where slice_id = pg_temp.slice(p_name, n) and account = 'shop_payable' $$;
create function pg_temp.message(p_name text, p_type text) returns text language sql as $$
  select string_agg(message_snapshot, ' | ') from public.notifications where order_id = pg_temp.o(p_name) and event_type = p_type $$;

create function pg_temp.state(p_name text) returns text language sql as $$
  select o.status || ':' || (select string_agg(s.status, ',' order by s.shop_id) from public.order_slices s where s.order_id = o.id)
         || ':' || (select a.status from public.driver_assignments a where a.order_id = o.id) from public.orders o where o.id = pg_temp.o(p_name) $$;
create function pg_temp.drop_out(c text, p_name text) returns void language plpgsql as $$
declare v_order uuid := pg_temp.o(p_name);
begin
  perform pg_temp.login(c);
  set local role authenticated;
  perform public.drop_out_delivery(v_order);
  -- What a commit does, still as the caller.
  set constraints all immediate;
  set constraints all deferred;
  reset role;
end $$;
-- Shop n hands over everything it was asked for.
create function pg_temp.hand_over(p_name text, n int, c text default 'd') returns void language plpgsql as $$
begin
  perform pg_temp.confirm('shop', n::text, p_name, n, case n when 1 then '{"1": 2, "2": 1}' else '{"4": 1}' end::jsonb);
  perform pg_temp.confirm('driver', c, p_name, n, case n when 1 then '{"1": 2, "2": 1}' else '{"4": 1}' end::jsonb);
end $$;
create function pg_temp.loss(p_name text) returns int language sql as $$
  select coalesce(sum(amount_cents), 0)::int from public.ledger_entries where order_id = pg_temp.o(p_name) and account = 'platform_loss' $$;
create function pg_temp.clearing(p_name text) returns int language sql as $$
  select coalesce(sum(amount_cents), 0)::int from public.ledger_entries where order_id = pg_temp.o(p_name) and account = 'order_clearing' $$;
create function pg_temp.ledger(p_name text) returns text language sql as $$
  select string_agg(a || ' ' || (select coalesce(sum(amount_cents), 0) from public.ledger_entries where order_id = pg_temp.o(p_name) and account = a), ', ' order by a)
  from unnest(array['order_clearing', 'platform_loss', 'shop_payable', 'stripe_cash']) a $$;
create function pg_temp.key(p_name text, n int) returns text language sql as $$ select 'order-' || pg_temp.o(p_name) || '-capture-' || n $$;
create function pg_temp.payment(p_name text) returns text language sql as $$
  select status || ' ' || captured_cents from public.payments where order_id = pg_temp.o(p_name) $$;
-- An order of $10: shop A hands over $8, shop B its $2 or nothing.
create function pg_temp.on_its_way(p_name text, p_b int default 1, c text default 'd') returns void language plpgsql as $$
begin
  perform pg_temp.place(p_name), pg_temp.accept(p_name), pg_temp.claim(p_name, c);
  perform pg_temp.hand_over(p_name, 1, c);
  perform pg_temp.confirm('shop', '2', p_name, 2, jsonb_build_object('4', p_b));
  perform pg_temp.confirm('driver', c, p_name, 2, jsonb_build_object('4', p_b));
end $$;

-- Authorized $10, handed over $8
select pg_temp.place('partial'), pg_temp.accept('partial'), pg_temp.claim('partial');
select pg_temp.hand_over('partial', 1);
select throws_ok($$select * from start_capture(pg_temp.o('partial'))$$, 'P0001', 'this order is not ready for capture', 'not while a slice is open');
select is_empty($$select * from orders_awaiting_capture() where order_id in (select id from t)$$, 'and it is not on the list');
select pg_temp.confirm('shop', '2', 'partial', 2, '{"4": 0}'), pg_temp.confirm('driver', 'd', 'partial', 2, '{"4": 0}');
select results_eq($$select order_id, stripe_payment_intent_id, payment_status, still_due from orders_awaiting_capture() where order_id in (select id from t)$$,
  $$select pg_temp.o('partial'), 'pi_test_partial', 'requires_capture', true$$, 'once it goes out, it is');
select results_eq($$select * from start_capture(pg_temp.o('partial'))$$, $$select pg_temp.key('partial', 1), 800, 'pi_test_partial'$$, 'only what was handed over');
select results_eq($$select capture_key from start_capture(pg_temp.o('partial'))$$, $$select pg_temp.key('partial', 1)$$, 'no result yet: the same key');
select throws_ok($$select record_capture_succeeded(pg_temp.key('partial', 1), 1000)$$, 'P0001', 'captured amount does not match the attempt', 'another amount is refused');
select ok(record_capture_succeeded(pg_temp.key('partial', 1), 800), 'the capture is recorded');
select ok(not record_capture_succeeded(pg_temp.key('partial', 1), 800), 'once');
select is(pg_temp.payment('partial'), 'succeeded 800', 'the payment');
select is(pg_temp.ledger('partial'), 'order_clearing 0, platform_loss 0, shop_payable -800, stripe_cash 800', 'the money covers the shop exactly');
select is(pg_temp.message('partial', 'payment_captured'), 'Your payment of $8 was taken. Thank you.', 'the agreed message');
select is_empty($$select * from orders_awaiting_capture() where order_id in (select id from t)$$, 'nothing is left to do');
select throws_ok($$select * from start_capture(pg_temp.o('partial'))$$, 'P0001', 'this payment cannot be captured, it is succeeded', 'and it cannot be charged twice');
select throws_ok($$select record_capture_succeeded('nope', 1)$$, 'P0001', 'unknown capture attempt', 'an unknown key is refused');

-- A failure, then success
select pg_temp.on_its_way('retry');
select * from start_capture(pg_temp.o('retry'));
select ok(record_capture_failed(pg_temp.key('retry', 1), 'processing_error'), 'a failure is recorded');
select ok(not record_capture_failed(pg_temp.key('retry', 1), 'processing_error'), 'once');
select is(pg_temp.message('retry', 'capture_retrying'),
  'We could not take your $10 payment for Shop A and Shop B yet. Your order is still on its way and we are retrying the payment.', 'the agreed message');
select results_eq($$select capture_key, amount_cents from start_capture(pg_temp.o('retry'))$$, $$select pg_temp.key('retry', 2), 1000$$, 'the next attempt has the next key');
select record_capture_failed(pg_temp.key('retry', 2), 'processing_error');
select is((select count(*)::int from notifications where order_id = pg_temp.o('retry') and event_type = 'capture_retrying'), 1, 'the customer is told once');
-- Delivery does not wait for the money
update orders set status = 'delivered' where id = pg_temp.o('retry');
select isnt_empty($$select * from orders_awaiting_capture() where order_id = pg_temp.o('retry') and still_due$$, 'a delivered order is still captured');
select * from start_capture(pg_temp.o('retry'));
select ok(record_capture_succeeded(pg_temp.key('retry', 3), 1000), 'and pays in the end');
select is(pg_temp.ledger('retry'), 'order_clearing 0, platform_loss 0, shop_payable -1000, stripe_cash 1000', 'in full, once');

-- Dana's deliveries so far are over
update driver_assignments set status = 'completed', ended_at = now() where status = 'active';

-- Lost goods are not charged
select pg_temp.place('some lost'), pg_temp.accept('some lost'), pg_temp.claim('some lost');
select pg_temp.hand_over('some lost', 1), pg_temp.drop_out('d', 'some lost');
select pg_temp.claim('some lost', 'e'), pg_temp.hand_over('some lost', 2, 'e');
select results_eq($$select amount_cents from start_capture(pg_temp.o('some lost'))$$, array[200], 'shop A''s lost $8 is left out');
select record_capture_succeeded(pg_temp.key('some lost', 1), 200);
select is(pg_temp.ledger('some lost'), 'order_clearing 0, platform_loss 800, shop_payable -1000, stripe_cash 200', 'the platform bears it: owed = captured + loss');

-- The order ends while Stripe is working
select pg_temp.on_its_way('midway');
select * from start_capture(pg_temp.o('midway'));
select pg_temp.drop_out('d', 'midway');
select ok(not exists (select 1 from list_unreleased_holds() where stripe_payment_intent_id = 'pi_test_midway'), 'the sweep keeps off until the result is known');
select results_eq($$select still_due from orders_awaiting_capture() where order_id = pg_temp.o('midway')$$, array[false], 'which the capture job has to find out');
select results_eq($$select capture_key, amount_cents from start_capture(pg_temp.o('midway'))$$, $$select pg_temp.key('midway', 1), 1000$$, 'with the open attempt and its own amount');
select record_capture_failed(pg_temp.key('midway', 1), 'order_ended');
select is(pg_temp.message('midway', 'capture_retrying'), null, 'if not, nobody is told of a retry');
select ok(exists (select 1 from list_unreleased_holds() where stripe_payment_intent_id = 'pi_test_midway'), 'and the sweep releases the hold');
select throws_ok($$select * from start_capture(pg_temp.o('midway'))$$, 'P0001', 'this order is not ready for capture', 'nothing new is started');

select pg_temp.on_its_way('taken');
select * from start_capture(pg_temp.o('taken'));
select pg_temp.drop_out('d', 'taken');
select ok(record_capture_succeeded(pg_temp.key('taken', 1), 1000), 'if the money was taken, that is recorded');
select is(pg_temp.payment('taken'), 'succeeded 1000', 'although nothing is due any more');

-- The hold is gone
select pg_temp.on_its_way('expired');
select ok(not settle_expired_hold(pg_temp.o('expired')), 'a live hold is not settled');
select record_payment_canceled('pi_test_expired');
select isnt_empty($$select * from orders_awaiting_capture() where order_id = pg_temp.o('expired') and payment_status = 'canceled'$$, 'a hold that Stripe cancelled is on the list');
select ok(settle_expired_hold(pg_temp.o('expired')), 'it is settled');
select ok(not settle_expired_hold(pg_temp.o('expired')), 'once');
select is(pg_temp.ledger('expired'), 'order_clearing 0, platform_loss 1000, shop_payable -1000, stripe_cash 0', 'the platform pays the shops');
select is(pg_temp.state('expired'), 'cancelled:handed_over,handed_over:cancelled', 'the order ends');
select is(pg_temp.message('expired', 'payment_expired'), 'Your payment hold expired, so your order was cancelled. You have not been charged.', 'the agreed message');
select is((select details_snapshot->>'reason' from order_events where order_id = pg_temp.o('expired') and event_type = 'order_cancelled'), 'payment_expired', 'with its reason');
select is_empty($$select * from orders_awaiting_capture() where order_id = pg_temp.o('expired')$$, 'and is off the list');
select pg_temp.on_its_way('too late');
update orders set status = 'delivered' where id = pg_temp.o('too late');
select record_payment_canceled('pi_test_too late');
select settle_expired_hold(pg_temp.o('too late'));
select is((select status from orders where id = pg_temp.o('too late')) || ' ' || pg_temp.message('too late', 'capture_stopped'),
  'delivered We could not take your $10 payment for Shop A and Shop B and have stopped trying. You will not be charged for this order.', 'a delivered order stays delivered, and the loss is final');
select is(pg_temp.ledger('too late'), 'order_clearing 0, platform_loss 1000, shop_payable -1000, stripe_cash 0', 'and booked the same way');

select is((select count(*)::int from (select idempotency_key from ledger_entries group by 1 having sum(amount_cents) <> 0) x), 0, 'every movement sums to zero');
select ok(bool_and(has_function_privilege('service_role', f, 'EXECUTE')) and not bool_or(has_function_privilege('authenticated', f, 'EXECUTE')), 'only the backend can take money')
from unnest(array['public.orders_awaiting_capture()', 'public.start_capture(uuid)', 'public.record_capture_succeeded(text, integer)',
                  'public.record_capture_failed(text, text)', 'public.settle_expired_hold(uuid)']) f;

-- Only free goods were handed over: there is nothing to charge, so the hold goes back
-- at once instead of staying on the card until it expires.
insert into products (id, shop_id, name, price_cents) values (pg_temp.p(5), '10000000-0000-0000-0000-000000000001', 'Sample', 0);
select pg_temp.place('free', array[1, 5]), pg_temp.accept('free'), pg_temp.claim('free', 'e');
select pg_temp.confirm('shop', '1', 'free', 1, '{"1": 0, "5": 1}'), pg_temp.confirm('driver', 'e', 'free', 1, '{"1": 0, "5": 1}');
select is(pg_temp.state('free'), 'out_for_delivery:handed_over:active', 'free goods are still delivered');
select is((select count(*)::int from list_unreleased_holds() where order_id = pg_temp.o('free')), 1, 'with nothing to charge the hold is released');
update orders set status = 'delivered' where id = pg_temp.o('free');
select is((select count(*)::int from list_unreleased_holds() where order_id = pg_temp.o('free')), 1, 'also if it was delivered first');
select is((select count(*)::int from list_unreleased_holds() l join orders o on o.id = l.order_id
           where o.status in ('out_for_delivery', 'delivered') and capture_amount_cents(o.id) > 0), 0, 'never a hold that is still to be captured');

select * from finish();
rollback;
