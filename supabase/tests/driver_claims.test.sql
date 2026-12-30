-- Everything runs in one transaction and is rolled back, so now() never moves.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path = public, extensions;
select plan(41);

-- a: customer. d, e: drivers. 1, 2, 3: members of shops A ($2 Milk, $1.50 Oat Milk), B ($3), C ($5).
create function pg_temp.u(c text) returns uuid language sql as $$ select ('00000000-0000-0000-0000-00000000000' || c)::uuid $$;
create function pg_temp.p(n int) returns uuid language sql as $$ select ('20000000-0000-0000-0000-00000000000' || n)::uuid $$;
insert into auth.users (id, email) select pg_temp.u(c), c || '@test.local' from unnest(array['a','d','e','1','2','3']) c;
insert into customers (user_id, display_name) values (pg_temp.u('a'), 'A');
insert into drivers (user_id, display_name) values (pg_temp.u('d'), 'Dana'), (pg_temp.u('e'), 'Eli');
insert into shops (id, name, pickup_address)
select ('10000000-0000-0000-0000-00000000000' || n)::uuid, 'Shop ' || chr(64 + n), n || ' Main St' from generate_series(1, 3) n;
insert into shop_members (shop_id, user_id)
select ('10000000-0000-0000-0000-00000000000' || n)::uuid, pg_temp.u(n::text) from generate_series(1, 3) n;
insert into products (id, shop_id, name, price_cents)
select pg_temp.p(n), ('10000000-0000-0000-0000-00000000000' || shop)::uuid, name, cents
from (values (1, 1, 'Milk', 200), (2, 2, 'Soap', 300), (3, 3, 'Leash', 500), (4, 1, 'Oat Milk', 150)) v (n, shop, name, cents);

create temp table t (name text primary key, id uuid) on commit drop;
create function pg_temp.o(p_name text) returns uuid language sql as $$ select id from t where name = p_name $$;
create function pg_temp.login(c text) returns void language sql as $$
  select set_config('request.jwt.claims', json_build_object('sub', pg_temp.u(c))::text, true) $$;
-- A paid order with one item from each of shops 1..p_shops. Answers: y accept, n reject, . none.
create function pg_temp.place(p_name text, p_answers text) returns void language plpgsql as $$
declare v_id uuid; v_answer text;
begin
  perform pg_temp.login('a');
  v_id := public.place_order(p_name, 'Secret Street 1', 1, 1, (select jsonb_agg(jsonb_build_object('product_id', pg_temp.p(n), 'quantity', 1))
                                                    from generate_series(1, length(p_answers)) n));
  insert into t values (p_name, v_id);
  perform public.save_payment_intent(a.payment_id, 'pi_test_' || p_name) from public.start_authorization(v_id, pg_temp.u('a')) a;
  perform public.record_authorization_succeeded('pi_test_' || p_name, public.order_total_cents(v_id), now() + interval '7 days');
  for n in 1..length(p_answers) loop
    v_answer := substr(p_answers, n, 1);
    continue when v_answer = '.';
    perform pg_temp.login(n::text);
    perform public.respond_to_slice(s.id, v_answer = 'y') from public.order_slices s
    where s.order_id = v_id and s.shop_id = ('10000000-0000-0000-0000-00000000000' || n)::uuid;
  end loop;
end $$;
-- As the driver's own login.
create function pg_temp.offers(c text) returns uuid[] language plpgsql as $$
declare v uuid[];
begin
  perform pg_temp.login(c);
  set local role authenticated;
  select coalesce(array_agg(order_id), '{}') into v from public.get_available_orders();
  reset role;
  -- Only this test's orders, in case the database holds others.
  select coalesce(array_agg(x), '{}') into v from unnest(v) x where x in (select id from t);
  return v;
end $$;
create function pg_temp.claim(c text, p_order uuid) returns uuid language plpgsql as $$
declare v uuid;
begin
  perform pg_temp.login(c);
  set local role authenticated;
  v := public.claim_delivery(p_order);
  reset role;
  return v;
end $$;
create function pg_temp.message(p_name text) returns text language sql as $$
  select string_agg(message_snapshot, ' | ') from public.notifications where order_id = pg_temp.o(p_name) and event_type = 'no_driver_available' $$;

-- What is on offer
select pg_temp.place('waiting', 'y.');
select is(pg_temp.offers('d'), '{}', 'not while a shop has not answered');
select pg_temp.place('ready', 'yny');
select is(pg_temp.offers('d'), array[pg_temp.o('ready')], 'on offer once every shop has');
select is(pg_temp.offers('e'), array[pg_temp.o('ready')], 'to every driver');
select is(pg_temp.offers('a'), '{}', 'but not to a customer');
select is(pg_temp.offers('1'), '{}', 'nor to a shop');
select pg_temp.login('d');
select results_eq('select order_id, driver_deadline - now(), slice_count, pickups from get_available_orders()',
  $$values (pg_temp.o('ready'), interval '30 minutes', 2,
    '[{"shop_name": "Shop A", "pickup_address": "1 Main St"}, {"shop_name": "Shop C", "pickup_address": "3 Main St"}]'::jsonb)$$,
  'only the shops that accepted');
select ok((select x::text from get_available_orders() x) not like '%Secret Street%', 'the customer''s address is not in it');

-- Claiming
select throws_ok($$select pg_temp.claim('a', pg_temp.o('ready'))$$, '42501', 'only drivers can claim a delivery', 'a customer cannot claim');
select throws_ok($$select pg_temp.claim('d', pg_temp.o('waiting'))$$, 'PT409', 'this delivery is no longer available', 'not before it is on offer');
select throws_ok($$select pg_temp.claim('d', gen_random_uuid())$$, 'PT409', 'this delivery is no longer available', 'an unknown order looks the same');
select ok(pg_temp.claim('d', pg_temp.o('ready')) is not null, 'a driver claims it');
select throws_ok($$select pg_temp.claim('e', pg_temp.o('ready'))$$, 'PT409', 'this delivery is no longer available', 'the second driver is too late');
select throws_ok($$select pg_temp.claim('d', pg_temp.o('ready'))$$, 'PT409', 'this delivery is no longer available', 'and so is the first one, twice');
select is(pg_temp.offers('e'), '{}', 'it is off the list');
select results_eq($$select driver_id, driver_name_snapshot, status from driver_assignments where order_id = pg_temp.o('ready')$$,
  $$values (pg_temp.u('d'), 'Dana', 'active')$$, 'one assignment');
select results_eq($$select s.status, s.handover_deadline - now() from order_slices s where order_id = pg_temp.o('ready') order by shop_id$$,
  $$values ('accepted', interval '2 hours'), ('rejected', null), ('accepted', interval '2 hours')$$, 'accepted slices get 2 hours to hand over');
select results_eq($$select driver_id, actor_user_id from order_events where order_id = pg_temp.o('ready') and event_type = 'driver_assigned'$$,
  $$values (pg_temp.u('d'), pg_temp.u('d'))$$, 'the claim is on record');
select pg_temp.login('d');
select is((select distinct delivery_address from get_my_deliveries()), 'Secret Street 1', 'now the driver sees where to go');
select pg_temp.login('e');
select is_empty('select * from get_my_deliveries()', 'and the other driver does not');

-- The customer hears about it
select pg_temp.login('a');
set local role authenticated;
select results_eq($$select message_snapshot from notifications where event_type = 'driver_assigned'$$,
  array['Dana is collecting your order and will deliver it.'], 'the customer is told who is coming, once');
reset role;
select pg_temp.login('d');
set local role authenticated;
select is_empty('select * from notifications', 'the driver does not see the customer''s messages');
reset role;

-- At most 3 at a time. Dana has one already.
select pg_temp.place('second', 'y'), pg_temp.place('third', 'y'), pg_temp.place('fourth', 'y');
select ok(pg_temp.claim('d', pg_temp.o('second')) is not null, 'a second delivery');
select ok(pg_temp.claim('d', pg_temp.o('third')) is not null, 'and a third');
select throws_ok($$select pg_temp.claim('d', pg_temp.o('fourth'))$$, 'PT409', 'you already have 3 active deliveries', 'but not a fourth');
select is(pg_temp.offers('e'), array[pg_temp.o('fourth')], 'which stays on offer');
select ok(pg_temp.claim('e', pg_temp.o('fourth')) is not null, 'for another driver');
select pg_temp.place('fifth', 'y');
update driver_assignments set status = 'completed', ended_at = now() where order_id = pg_temp.o('second');
update orders set status = 'delivered' where id = pg_temp.o('second');
select ok(pg_temp.claim('d', pg_temp.o('fifth')) is not null, 'a finished delivery makes room');
select is((select count(*)::int from notifications where event_type = 'driver_assigned' and order_id in (select id from t)), 5, 'one message per claim');

-- The hold has to last
select pg_temp.place('short hold', 'y');
update payments set capture_deadline = now() + interval '2 hours' where order_id = pg_temp.o('short hold');
select is(pg_temp.offers('d'), '{}', 'not on offer when the hold ends before the handover deadline');
select throws_ok($$select pg_temp.claim('d', pg_temp.o('short hold'))$$, 'PT409', 'this delivery is no longer available', 'and cannot be claimed');
update payments set capture_deadline = now() + interval '7 days', status = 'canceled' where order_id = pg_temp.o('short hold');
select throws_ok($$select pg_temp.claim('d', pg_temp.o('short hold'))$$, 'PT409', 'this delivery is no longer available', 'nor when the hold is gone');

-- Nobody claims
select pg_temp.place('nobody', 'yny');
select is_empty('select * from expire_driver_search()', 'nothing expires early');
update orders set driver_deadline = now() where id in (pg_temp.o('nobody'), pg_temp.o('ready'));
select throws_ok($$select pg_temp.claim('e', pg_temp.o('nobody'))$$, 'PT409', 'this delivery is no longer available', 'at the deadline it is too late to claim');
select results_eq('select * from expire_driver_search()', $$select pg_temp.o('nobody')$$, 'and the job cancels it, but not the claimed one');
select is_empty('select * from expire_driver_search()', 'once');
select results_eq($$select o.status, (select string_agg(s.status, ',' order by s.shop_id) from order_slices s where s.order_id = o.id),
    (select details_snapshot->>'reason' from order_events e where e.order_id = o.id and event_type = 'order_cancelled') from orders o where id = pg_temp.o('nobody')$$,
  $$values ('cancelled', 'cancelled,rejected,cancelled', 'no_driver_available')$$, 'the reason is on record, and a rejection stays one');
select is(pg_temp.message('nobody'), 'No driver was available within 30 minutes. Your order is cancelled and you will not be charged the $7.',
  'the agreed message, without the $3 the customer already knew about');
select ok(exists (select 1 from list_unreleased_holds() where stripe_payment_intent_id = 'pi_test_nobody'), 'the sweep will release the hold');

-- The total after a declined and a confirmed replacement
create function pg_temp.swapped(p_name text, p_confirm boolean) returns text language plpgsql as $$
begin
  perform pg_temp.place(p_name, '.y');
  perform pg_temp.login('1');
  perform public.amend_slice(s.id, jsonb_build_array(jsonb_build_object('order_item_id', i.id, 'replacement_product_id', pg_temp.p(4), 'replacement_quantity', 1)))
  from public.order_slices s join public.order_items i on i.slice_id = s.id where s.order_id = pg_temp.o(p_name) and i.product_id = pg_temp.p(1);
  perform pg_temp.login('a');
  perform public.answer_confirmation(pg_temp.o(p_name), p_confirm);
  update public.orders set driver_deadline = now() where id = pg_temp.o(p_name);
  perform public.expire_driver_search();
  return pg_temp.message(p_name);
end $$;
select matches(pg_temp.swapped('swap yes', true), 'charged the \$4\.50\.$', 'a confirmed replacement counts');
select matches(pg_temp.swapped('swap no', false), 'charged the \$3\.$', 'a declined one does not');

select ok(has_function_privilege('service_role', 'public.expire_driver_search()', 'EXECUTE')
  and not has_function_privilege('authenticated', 'public.expire_driver_search()', 'EXECUTE')
  and not bool_or(has_function_privilege(r, f, 'EXECUTE')), 'the job is for the backend, the helpers for nobody')
from unnest(array['authenticated', 'service_role']) r, unnest(array['public.current_total_cents(uuid)', 'public.is_awaiting_driver(uuid)', 'public.is_shop_member_of_order(uuid, uuid)']) f;

select * from finish();
rollback;
