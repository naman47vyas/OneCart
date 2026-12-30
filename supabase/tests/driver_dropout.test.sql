-- Everything runs in one transaction and is rolled back, so now() never moves.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path = public, extensions;
select plan(45);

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
select results_eq($$select join_names(n) from (values (1, array['A']), (2, array['A','B']), (3, array['A','B','C'])) v (i, n) order by i$$,
  array['A', 'A and B', 'A, B and C'], 'names in a sentence');

-- Dana has collected from shop A and gives up; shop B still waits
select pg_temp.place('lost'), pg_temp.accept('lost'), pg_temp.claim('lost');
select pg_temp.hand_over('lost', 1);
select throws_ok($$select pg_temp.drop_out('e', 'lost')$$, '42501', 'delivery not found', 'another driver cannot give it up');
select throws_ok($$select pg_temp.drop_out('a', 'lost')$$, '42501', 'delivery not found', 'nor can the customer');
update order_slices set handover_deadline = now() + interval '50 minutes' where order_id = pg_temp.o('lost');
select lives_ok($$select pg_temp.drop_out('d', 'lost')$$, 'the driver drops out');
select is(pg_temp.state('lost'), 'open:lost,accepted:dropped_out', 'what was collected is lost, the rest waits');
select is(pg_temp.owed('lost', 1), 800, 'shop A is still owed');
select is(pg_temp.loss('lost') || ' ' || pg_temp.clearing('lost'), '800 0', 'the platform bears it, the customer nothing');
select is(pg_temp.message('lost', 'slices_lost'),
  'Shop A''s goods were lost in transit. You will not be charged the $8 for them. A replacement driver is being arranged to collect your remaining items from Shop B.', 'the agreed message');
select results_eq($$select event_type, driver_id, actor_user_id from order_events where order_id = pg_temp.o('lost') and event_type in ('driver_dropped_out', 'slice_lost') order by id$$,
  $$values ('driver_dropped_out', pg_temp.u('d'), pg_temp.u('d')), ('slice_lost', pg_temp.u('d'), null)$$, 'both are on record');
select results_eq($$select o.replacement_deadline - now(), s.handover_paused_at = now() from orders o join order_slices s on s.order_id = o.id where o.id = pg_temp.o('lost') and s.status = 'accepted'$$,
  $$values (interval '15 minutes', true)$$, '15 minutes to find another, with the handover paused');
select throws_ok($$select pg_temp.drop_out('d', 'lost')$$, '42501', 'delivery not found', 'once');
select throws_ok($$select pg_temp.confirm('driver', 'd', 'lost', 2, '{"4": 1}')$$, 'P0001', 'this slice is not awaiting a handover', 'a past driver collects nothing');
select throws_ok($$select pg_temp.confirm('shop', '2', 'lost', 2, '{"4": 1}')$$, 'P0001', 'this slice is not awaiting a handover', 'and the shop has nobody to hand it to');
select pg_temp.login('d');
select is((select count(*)::int from get_my_deliveries() where order_id = pg_temp.o('lost') and delivery_address is not null), 0, 'a past driver no longer sees the address');

-- A replacement. The first search is long over; only the new one counts.
update orders set driver_deadline = now() - interval '1 hour' where id = pg_temp.o('lost');
update order_slices set handover_deadline = now() + interval '40 minutes', handover_paused_at = now() - interval '10 minutes'
where order_id = pg_temp.o('lost') and status = 'accepted';
select pg_temp.login('e');
select results_eq($$select driver_deadline - now(), slice_count, pickups->0->>'shop_name' from get_available_orders() where order_id = pg_temp.o('lost')$$,
  $$values (interval '15 minutes', 1, 'Shop B')$$, 'on offer again, for shop B only');
select is_empty($$select * from expire_driver_search() where order_id in (select id from t)$$, 'the first search does not cancel it');
select is_empty($$select * from expire_handovers() where order_id in (select id from t)$$, 'nor does the paused deadline');
select pg_temp.login('d');
select is_empty($$select * from get_available_orders() where order_id = pg_temp.o('lost')$$, 'but not to the driver who gave it up');
select throws_ok($$select pg_temp.claim('lost', 'd')$$, 'PT409', 'you have already given up this delivery', 'who cannot claim it back');
select ok(pg_temp.claim('lost', 'e') is not null, 'another driver takes over');
select results_eq($$select handover_deadline - now(), handover_paused_at, (select replacement_deadline from orders where id = pg_temp.o('lost')) from order_slices where id = pg_temp.slice('lost', 2)$$,
  $$values (interval '50 minutes', null::timestamptz, null::timestamptz)$$, 'the handover deadline moves on by the 10 minutes it was paused');
select pg_temp.hand_over('lost', 2, 'e');
select is((select status from orders where id = pg_temp.o('lost')), 'out_for_delivery', 'the rest goes out');
select is(pg_temp.owed('lost', 1) || ' ' || pg_temp.owed('lost', 2) || ' ' || pg_temp.loss('lost') || ' ' || pg_temp.clearing('lost'), '800 200 800 200',
  'both shops are owed, the platform lost $8, and the customer is due to pay $2');

-- Giving up with everything collected
select lives_ok($$select pg_temp.drop_out('e', 'lost')$$, 'a driver on the way can give up too');
select is(pg_temp.owed('lost', 1) || ' ' || pg_temp.owed('lost', 2) || ' ' || pg_temp.loss('lost') || ' ' || pg_temp.clearing('lost'), '800 200 1000 0',
  'the shops stay owed, the platform bears all of it, each loss once');
select is((select o.status || ' ' || string_agg(s.status, ',' order by s.shop_id) || ' ' || (o.replacement_deadline is null) from orders o join order_slices s on s.order_id = o.id where o.id = pg_temp.o('lost') group by o.id),
  'cancelled lost,lost true', 'nothing is left to collect, so the order ends at once');
select is((select details_snapshot->>'reason' from order_events where order_id = pg_temp.o('lost') and event_type = 'order_cancelled'), 'goods_lost', 'with its reason');
select is(pg_temp.message('lost', 'goods_lost'),
  'Eli was unable to complete your delivery. Your order is cancelled and you will not be charged. If a charge was already taken, it will be refunded in full.', 'and the agreed message');
select ok(exists (select 1 from list_unreleased_holds() where stripe_payment_intent_id = 'pi_test_lost'), 'the sweep will release the hold');

-- The shop confirmed, the driver did not: nothing was collected
select pg_temp.place('one side'), pg_temp.accept('one side'), pg_temp.claim('one side');
select pg_temp.confirm('shop', '1', 'one side', 1, '{"1": 2, "2": 1}');
select pg_temp.drop_out('d', 'one side');
select is(pg_temp.state('one side'), 'open:accepted,accepted:dropped_out', 'one side alone is not collected, so not lost');
select is(pg_temp.owed('one side', 1) || ' ' || pg_temp.loss('one side'), '0 0', 'and nobody is owed or loses anything');
select is(pg_temp.message('one side', 'driver_dropped_out'), 'Dana is no longer delivering your order. We are looking for another driver.', 'the customer is told');
select is(pg_temp.message('one side', 'slices_lost'), null, 'and hears nothing about lost goods');
select pg_temp.claim('one side', 'e');
select lives_ok($$select pg_temp.hand_over('one side', 1, 'e')$$, 'the shop confirms again, to the new driver');
select is(pg_temp.owed('one side', 1), 800, 'and is owed once');

-- Nobody takes over
select pg_temp.place('nobody'), pg_temp.accept('nobody'), pg_temp.claim('nobody');
select pg_temp.hand_over('nobody', 1);
select pg_temp.drop_out('d', 'nobody');
select is_empty($$select * from expire_replacement_search() where order_id in (select id from t)$$, 'not before the 15 minutes are over');
update orders set replacement_deadline = now() where id = pg_temp.o('nobody');
select throws_ok($$select pg_temp.claim('nobody', 'e')$$, 'PT409', 'this delivery is no longer available', 'at the deadline it is too late to claim');
select results_eq($$select * from expire_replacement_search() where order_id in (select id from t)$$, $$select pg_temp.o('nobody')$$, 'and the job ends it');
select is_empty($$select * from expire_replacement_search() where order_id in (select id from t)$$, 'once');
select is(pg_temp.state('nobody'), 'cancelled:lost,not_handed_over:dropped_out', 'the order is cancelled');
select is(pg_temp.message('nobody', 'no_replacement_driver'), 'No replacement driver was available. Your order is cancelled and you will not be charged the $10.', 'the agreed message, with the lost goods included');
select is(pg_temp.owed('nobody', 1) || ' ' || pg_temp.owed('nobody', 2) || ' ' || pg_temp.loss('nobody') || ' ' || pg_temp.clearing('nobody'), '800 0 800 0', 'shop A is owed, the platform bears it');
select ok(exists (select 1 from list_unreleased_holds() where stripe_payment_intent_id = 'pi_test_nobody'), 'the sweep will release the hold');

select is((select count(*)::int from (select idempotency_key from ledger_entries group by 1 having sum(amount_cents) <> 0) x), 0, 'every movement sums to zero');
select ok(has_function_privilege('service_role', 'public.expire_replacement_search()', 'EXECUTE')
  and not has_function_privilege('authenticated', 'public.expire_replacement_search()', 'EXECUTE')
  and not has_function_privilege('authenticated', 'public.has_dropped_out(uuid, uuid)', 'EXECUTE')
  and not has_function_privilege('authenticated', 'public.join_names(text[])', 'EXECUTE'), 'the job is for the backend');

select * from finish();
rollback;
