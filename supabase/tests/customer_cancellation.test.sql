-- Everything runs in one transaction and is rolled back, so now() never moves.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path = public, extensions;
select plan(27);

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

create function pg_temp.capture(p_name text) returns void language sql as $$
  select public.record_capture_succeeded(c.capture_key, c.amount_cents) from public.start_capture(pg_temp.o(p_name)) c $$;
create function pg_temp.code(p_name text) returns text language sql as $$ select code from public.order_otps where order_id = pg_temp.o(p_name) $$;
create function pg_temp.deliver(c text, p_name text, p_otp text default null, p_photo text default 'https://x/p.jpg') returns text language plpgsql as $$
declare v_order uuid := pg_temp.o(p_name); v text;
begin
  perform pg_temp.login(c);
  set local role authenticated;
  v := public.record_delivery(v_order, p_otp, 1, 1, p_photo);
  reset role;
  return v;
end $$;
create function pg_temp.fail(c text, p_name text, p_reason text) returns void language plpgsql as $$
declare v_order uuid := pg_temp.o(p_name);
begin
  perform pg_temp.login(c);
  set local role authenticated;
  perform public.record_failed_delivery(v_order, p_reason);
  set constraints all immediate;
  set constraints all deferred;
  reset role;
end $$;
create function pg_temp.refunds(p_name text) returns text language sql as $$
  select string_agg(r.status || ' ' || r.amount_cents, ', ' order by r.created_at, r.id) from public.refunds r join public.payments p on p.id = r.payment_id where p.order_id = pg_temp.o(p_name) $$;
create function pg_temp.cancel(p_name text, c text default 'a') returns text language plpgsql as $$
declare v_order uuid := pg_temp.o(p_name); v text;
begin
  perform pg_temp.login(c);
  set local role authenticated;
  v := public.cancel_order(v_order);
  reset role;
  return v;
end $$;
-- "<order>:<slices by shop>"
create function pg_temp.short(p_name text) returns text language sql as $$
  select o.status || ':' || (select string_agg(s.status, ',' order by s.shop_id) from public.order_slices s where s.order_id = o.id) from public.orders o where o.id = pg_temp.o(p_name) $$;
create function pg_temp.swept(p_name text) returns boolean language sql as $$
  select exists (select 1 from public.list_unreleased_holds() where stripe_payment_intent_id = 'pi_test_' || p_name) $$;

-- Before any handover: all of it
select pg_temp.place('new');
select throws_ok($$select pg_temp.cancel('new', '1')$$, '42501', 'order not found', 'a shop cannot cancel for the customer');
select throws_ok($$select pg_temp.cancel('new', 'd')$$, '42501', 'order not found', 'nor a driver');
select is(pg_temp.cancel('new'), 'cancelled', 'the customer can');
select is(pg_temp.short('new'), 'cancelled:cancelled,cancelled', 'before any shop answered');
select is(pg_temp.message('new', 'customer_cancelled'), 'Your order is cancelled and you will not be charged the $10.', 'the agreed message');
select results_eq($$select actor_user_id, details_snapshot->>'reason' from order_events where order_id = pg_temp.o('new') and event_type = 'order_cancelled'$$, $$values (pg_temp.u('a'), 'customer_cancelled')$$, 'who did it, and why');
select ok(pg_temp.swept('new'), 'the sweep will release the hold');
select throws_ok($$select pg_temp.cancel('new')$$, 'P0001', 'this order can no longer be cancelled', 'once');
select throws_ok($$select pg_temp.accept('new'), respond_to_slice(pg_temp.slice('new', 2), true)$$, 'P0001', 'this slice is not awaiting a response', 'and no shop can still accept');

-- Before paying
select pg_temp.login('a');
insert into t select 'unpaid', place_order('unpaid', 'home', 1, 1, jsonb_build_array(jsonb_build_object('product_id', pg_temp.p(4), 'quantity', 1)));
select save_payment_intent(payment_id, 'pi_test_unpaid') from start_authorization(pg_temp.o('unpaid'), pg_temp.u('a'));
select is(pg_temp.cancel('unpaid') || ' ' || pg_temp.short('unpaid'), 'cancelled cancelled:cancelled', 'an unpaid order can be cancelled');
select is(record_authorization_succeeded('pi_test_unpaid', 200, now() + interval '7 days'), 'cancel_hold', 'and a payment that still goes through is released');

-- While the customer is asked about changes
select pg_temp.place('asked');
select pg_temp.login('1');
select amend_slice(pg_temp.slice('asked', 1), jsonb_build_array(jsonb_build_object('order_item_id', pg_temp.item('asked', 1), 'accepted_quantity', 1)));
select pg_temp.accept('asked');
select pg_temp.cancel('asked');
select is(pg_temp.message('asked', 'customer_cancelled'), 'Your order is cancelled and you will not be charged the $10.', 'an open question does not stand in the way');
select throws_ok($$select pg_temp.login('a'), answer_confirmation(pg_temp.o('asked'), true)$$, 'P0001', 'this order is not awaiting a confirmation', 'and can no longer be answered');

-- With a driver, but nothing collected. One side alone is not a handover.
select pg_temp.place('claimed'), pg_temp.accept('claimed'), pg_temp.claim('claimed');
select pg_temp.confirm('shop', '1', 'claimed', 1, '{"1": 2, "2": 1}');
select pg_temp.cancel('claimed');
select is(pg_temp.state('claimed') || ' ' || pg_temp.owed('claimed', 1), 'cancelled:cancelled,cancelled:cancelled 0', 'the driver is free and no shop is owed');
select throws_ok($$select pg_temp.confirm('driver', 'd', 'claimed', 1, '{"1": 2, "2": 1}')$$, 'P0001', 'this slice is not awaiting a handover', 'nothing can be handed over afterwards');

-- After shop A handed over
select pg_temp.place('partly'), pg_temp.accept('partly'), pg_temp.claim('partly'), pg_temp.hand_over('partly', 1);
select is(pg_temp.cancel('partly'), 'partly_cancelled', 'only the rest is cancelled');
select is(pg_temp.state('partly'), 'out_for_delivery:handed_over,cancelled:active', 'and what was collected goes out');
select is((select delivery_deadline - now() from orders where id = pg_temp.o('partly')), interval '2 hours', 'with the usual 2 hours');
select is((select string_agg(message_snapshot, ' | ' order by id) from notifications where order_id = pg_temp.o('partly') and event_type <> 'driver_assigned'),
  'Shop B''s items are cancelled and you will not be charged the $2 for them. Shop A''s items were already collected, so they are still coming and you will be charged $8. | Your order is out for delivery and should arrive within 2 hours.', 'the agreed messages, in order');
select pg_temp.capture('partly');
select is(pg_temp.ledger('partly'), 'order_clearing 0, platform_loss 0, shop_payable -800, stripe_cash 800', 'only the collected goods are charged');
select throws_ok($$select pg_temp.cancel('partly')$$, 'P0001', 'everything is already on its way; you can refuse it at the door', 'then nothing is left to cancel');

-- Refused at the door
select pg_temp.fail('d', 'partly', 'undeliverable');
select is(pg_temp.refunds('partly'), 'pending 800', 'refusing at the door refunds everything');
select throws_ok($$select pg_temp.cancel('partly')$$, 'P0001', 'this order can no longer be cancelled', 'a finished order cannot be cancelled');

-- While a replacement driver is being looked for
select pg_temp.place('dropped'), pg_temp.accept('dropped'), pg_temp.claim('dropped'), pg_temp.hand_over('dropped', 1);
select pg_temp.drop_out('d', 'dropped');
select is(pg_temp.cancel('dropped') || ' ' || pg_temp.short('dropped'), 'cancelled cancelled:lost,cancelled', 'lost goods do not keep an order alive');
select is(pg_temp.ledger('dropped'), 'order_clearing 0, platform_loss 800, shop_payable -800, stripe_cash 0', 'shop A stays owed and the platform bears it');
select is_empty($$select * from expire_replacement_search() where order_id = pg_temp.o('dropped')$$, 'and the search is over');

select ok(not has_function_privilege('anon', 'public.cancel_order(uuid)', 'EXECUTE'), 'not without a login');
select * from finish();
rollback;
