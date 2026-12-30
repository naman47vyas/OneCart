-- Everything runs in one transaction and is rolled back, so now() never moves.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path = public, extensions;
select plan(40);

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

-- Everything is handed over
select pg_temp.place('full'), pg_temp.accept('full');
select throws_ok($$select pg_temp.confirm('shop', '1', 'full', 1, '{"1": 2, "2": 1}')$$, 'P0001', 'this slice is not awaiting a handover', 'not before there is a driver');
select pg_temp.claim('full');
select lives_ok($$select pg_temp.confirm('shop', '1', 'full', 1, '{"1": 2, "2": 1}')$$, 'the shop confirms');
select is(pg_temp.status('full', 1) || ' ' || pg_temp.owed('full', 1), 'accepted 0', 'one side alone is nothing');
select throws_ok($$select pg_temp.confirm('shop', '1', 'full', 1, '{"1": 2, "2": 1}')$$, 'P0001', 'you have already confirmed this handover', 'a shop confirms once');
select lives_ok($$select pg_temp.confirm('driver', 'd', 'full', 1, '{"1": 2, "2": 1}')$$, 'the driver confirms');
select is(pg_temp.status('full', 1) || ' ' || pg_temp.owed('full', 1), 'handed_over 800', 'now the shop is owed the full value');
select results_eq($$select account, amount_cents, idempotency_key from ledger_entries where order_id = pg_temp.o('full') order by account$$,
  $$select 'order_clearing', 800, 'slice-' || pg_temp.slice('full', 1) || '-handover' union all select 'shop_payable', -800, 'slice-' || pg_temp.slice('full', 1) || '-handover'$$, 'in one balanced movement');
select results_eq($$select driver_id, actor_user_id, details_snapshot from order_events where slice_id = pg_temp.slice('full', 1) and event_type = 'slice_handed_over'$$,
  $$values (pg_temp.u('d'), pg_temp.u('d'), '{"owed_cents": 800}'::jsonb)$$, 'with its event');
select results_eq($$select event_type, actor_user_id, count(*)::int from handover_confirmations h join order_items i on i.id = h.order_item_id
    where i.slice_id = pg_temp.slice('full', 1) group by 1, 2 order by 1$$,
  $$values ('driver_received', pg_temp.u('d'), 2), ('shop_handed_over', pg_temp.u('1'), 2)$$, 'and who confirmed what');
select is(pg_temp.message('full', 'slice_partially_handed_over'), null, 'nothing is missing, so no message');
select throws_ok($$select pg_temp.confirm('driver', 'd', 'full', 1, '{"1": 2, "2": 1}')$$, 'P0001', 'this slice is not awaiting a handover', 'it cannot happen twice');

-- The driver first, and the two disagree: the smaller quantity of each item
select pg_temp.place('differ'), pg_temp.accept('differ'), pg_temp.claim('differ');
select pg_temp.confirm('driver', 'd', 'differ', 1, '{"1": 2, "2": 0}');
select pg_temp.confirm('shop', '1', 'differ', 1, '{"1": 1, "2": 1}');
select is(pg_temp.status('differ', 1) || ' ' || pg_temp.owed('differ', 1), 'handed_over 250', '1 Milk, no Bread');
select is(pg_temp.message('differ', 'slice_partially_handed_over'),
  'Shop A could not supply all of your items. You will not be charged the $5.50 for the missing ones. The rest of your order is not affected.', 'the agreed message');

-- Both say nothing changed hands
select pg_temp.confirm('shop', '2', 'differ', 2, '{"4": 0}');
select pg_temp.confirm('driver', 'd', 'differ', 2, '{"4": 0}');
select is(pg_temp.status('differ', 2) || ' ' || pg_temp.owed('differ', 2), 'not_handed_over 0', 'the shop is owed nothing');
select is(pg_temp.message('differ', 'slice_not_handed_over'),
  'Shop B did not hand over your items. You will not be charged the $2 for them. The rest of your order is not affected.', 'the agreed message');
select pg_temp.place('last', array[4]), pg_temp.accept('last'), pg_temp.claim('last');
select pg_temp.confirm('shop', '2', 'last', 2, '{"4": 0}');
select pg_temp.confirm('driver', 'd', 'last', 2, '{"4": 0}');
select is(pg_temp.message('last', 'slice_not_handed_over'), null, 'which is not sent when nothing else is coming');

-- Refusals. Dana has 3 deliveries by now.
select pg_temp.place('refuse'), pg_temp.accept('refuse'), pg_temp.claim('refuse', 'e');
select throws_ok($$select pg_temp.confirm('shop', '2', 'refuse', 1, '{"1": 2, "2": 1}')$$, '42501', 'slice not found', 'another shop cannot hand it over');
select throws_ok($$select pg_temp.confirm('shop', 'e', 'refuse', 1, '{"1": 2, "2": 1}')$$, '42501', 'slice not found', 'nor can the driver, for the shop');
select throws_ok($$select pg_temp.confirm('driver', '1', 'refuse', 1, '{"1": 2, "2": 1}')$$, '42501', 'slice not found', 'nor the shop, for the driver');
select throws_ok($$select pg_temp.confirm('driver', 'd', 'refuse', 1, '{"1": 2, "2": 1}')$$, '42501', 'slice not found', 'nor another driver');
select pg_temp.login('1');
select throws_ok($$select mark_shop_handover(gen_random_uuid(), '[]')$$, '42501', 'slice not found', 'an unknown slice looks the same');
select throws_ok($$select pg_temp.confirm('shop', '1', 'refuse', 1, '{"1": 3, "2": 1}')$$, 'P0001', 'a quantity must be between 0 and what the shop accepted', 'not more than was accepted');
select throws_ok($$select pg_temp.confirm('shop', '1', 'refuse', 1, '{"1": -1, "2": 1}')$$, 'P0001', 'a quantity must be between 0 and what the shop accepted', 'not less than nothing');
select throws_ok($$select pg_temp.confirm('shop', '1', 'refuse', 1, '{"1": 2}')$$, 'P0001', 'list the quantity of every item', 'no item may be left out');
select throws_ok($$select pg_temp.confirm('shop', '1', 'refuse', 1, '{"1": 2, "4": 1}')$$, 'P0001', 'list the quantity of every item', 'nor another shop''s item');
select throws_ok($$select mark_shop_handover(pg_temp.slice('refuse', 1), (select jsonb_agg(jsonb_build_object('order_item_id', pg_temp.item('refuse', 1), 'quantity', 1)) from generate_series(1, 2)))$$,
  'P0001', 'list the quantity of every item', 'nor one item twice');
select throws_ok($$select mark_shop_handover(pg_temp.slice('refuse', 1), null)$$, 'P0001', 'list the quantity of every item', 'nor nothing');

-- One person on both sides
insert into shop_members (shop_id, user_id) values ('10000000-0000-0000-0000-000000000001', pg_temp.u('e'));
select throws_ok($$select pg_temp.confirm('shop', 'e', 'refuse', 1, '{"1": 2, "2": 1}')$$, '42501', 'one person cannot be both the shop and the driver', 'a driver who joined the shop cannot hand over');
select throws_ok($$select pg_temp.confirm('driver', 'e', 'refuse', 1, '{"1": 2, "2": 1}')$$, '42501', 'one person cannot be both the shop and the driver', 'nor receive');
select lives_ok($$select pg_temp.confirm('driver', 'e', 'refuse', 2, '{"4": 1}')$$, 'but can still collect from another shop');
select is((select count(*)::int from handover_confirmations h join order_items i on i.id = h.order_item_id where i.slice_id = pg_temp.slice('refuse', 1)), 0, 'nothing was recorded');
select pg_temp.place('own shop', array[1, 4]), pg_temp.accept('own shop');
select throws_ok($$select pg_temp.claim('own shop', 'e')$$, '42501', 'you belong to a shop in this order', 'a driver cannot claim an order of their own shop');
select pg_temp.login('e');
select is_empty($$select * from get_available_orders() where order_id = pg_temp.o('own shop')$$, 'which is not offered to them');
update driver_assignments set status = 'completed', ended_at = now() where driver_id = pg_temp.u('d') and order_id = pg_temp.o('full');
select pg_temp.login('d');
select isnt_empty($$select * from get_available_orders() where order_id = pg_temp.o('own shop')$$, 'but is to others');

-- Late
select pg_temp.claim('own shop');
select pg_temp.confirm('shop', '1', 'own shop', 1, '{"1": 2}');
update order_slices set handover_deadline = now() where order_id = pg_temp.o('own shop');
select throws_ok($$select pg_temp.confirm('driver', 'd', 'own shop', 1, '{"1": 2}')$$, 'P0001', 'this slice is not awaiting a handover', 'a handover after the deadline is refused');
select is(pg_temp.owed('own shop', 1), 0, 'and the shop is owed nothing');

-- A confirmed replacement, for a driver without other deliveries
update driver_assignments set status = 'completed', ended_at = now() where status = 'active' and driver_id = pg_temp.u('d');
select pg_temp.place('swap', array[1, 2]);
select pg_temp.login('1');
select amend_slice(pg_temp.slice('swap', 1), jsonb_build_array(jsonb_build_object('order_item_id', pg_temp.item('swap', 1), 'replacement_product_id', pg_temp.p(3), 'replacement_quantity', 2)));
select pg_temp.login('a');
select answer_confirmation(pg_temp.o('swap'), true);
select pg_temp.claim('swap');
select results_eq($$select product_name, quantity, accepted_quantity from get_my_delivery_items() where slice_id = pg_temp.slice('swap', 1) order by 1$$,
  $$values ('Bread', 1, 1), ('Oat Milk', 2, 2)$$, 'the driver is told to collect the replacement');
select pg_temp.confirm('shop', '1', 'swap', 1, '{"1": 2, "2": 1}');
select pg_temp.confirm('driver', 'd', 'swap', 1, '{"1": 1, "2": 1}');
select is(pg_temp.owed('swap', 1), 475, 'and the shop is owed the replacement''s price');

set constraints all immediate;
select is((select count(*)::int from (select idempotency_key from ledger_entries group by 1 having sum(amount_cents) <> 0) x), 0, 'every movement sums to zero');
select ok(not bool_or(has_function_privilege(r, f, 'EXECUTE')), 'the helpers are internal')
from unnest(array['anon', 'authenticated', 'service_role']) r,
     unnest(array['public.confirm_handover_side(uuid, text, jsonb)', 'public.complete_handover(uuid, uuid)', 'public.slice_deliverables(uuid)']) f;

select * from finish();
rollback;
