-- Everything runs in one transaction and is rolled back, so now() never moves.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path = public, extensions;
select plan(20);

-- a: customer. d, e: drivers. 1, 2: members of shops A and B.
create function pg_temp.u(c text) returns uuid language sql as $$ select ('00000000-0000-0000-0000-00000000000' || c)::uuid $$;
create function pg_temp.p(n int) returns uuid language sql as $$ select ('20000000-0000-0000-0000-00000000000' || n)::uuid $$;
insert into auth.users (id, email) select pg_temp.u(c), c || '@test.local' from unnest(array['a','d','e','1','2','3']) c;
insert into customers (user_id, display_name) values (pg_temp.u('a'), 'A');
insert into drivers (user_id, display_name) values (pg_temp.u('d'), 'Dana'), (pg_temp.u('e'), 'Eli');
insert into shops (id, name, pickup_address)
select ('10000000-0000-0000-0000-00000000000' || n)::uuid, 'Shop ' || chr(64 + n), 'x' from generate_series(1, 2) n;
insert into shop_members (shop_id, user_id)
select ('10000000-0000-0000-0000-00000000000' || n)::uuid, pg_temp.u(n::text) from generate_series(1, 2) n;
insert into products (id, shop_id, name, price_cents)
select pg_temp.p(n), ('10000000-0000-0000-0000-00000000000' || shop)::uuid, name, cents
from (values (1, 1, 'Milk', 250), (2, 1, 'Bread', 300), (3, 1, 'Oat Milk', 175), (4, 2, 'Soap', 200), (5, 1, 'Sample', 0)) v (n, shop, name, cents);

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
-- What a login gets back, as "order cents" lines and as the total per shop.
create function pg_temp.sees(c text) returns text language plpgsql as $$
declare v text;
begin
  perform pg_temp.login(c);
  set local role authenticated;
  select string_agg(order_id || ' ' || slice_id || ' ' || owed_cents, ', ' order by owed_cents) into v from public.get_my_shop_owed();
  reset role;
  return v;
end $$;
create function pg_temp.total(c text) returns text language plpgsql as $$
declare v text;
begin
  perform pg_temp.login(c);
  set local role authenticated;
  select string_agg(right(shop_id::text, 1) || ':' || owed_cents, ', ' order by shop_id) into v from public.get_my_shop_owed_total();
  reset role;
  return v;
end $$;
create function pg_temp.line(p_name text, n int, p_cents int) returns text language sql as $$
  select pg_temp.o(p_name) || ' ' || pg_temp.slice(p_name, n) || ' ' || p_cents $$;

select is(pg_temp.total('1'), '1:0', 'a shop that sold nothing is owed 0');

-- Accepting, or one side of a handover, earns nothing
select pg_temp.place('one'), pg_temp.accept('one'), pg_temp.claim('one');
select is(pg_temp.sees('1'), null, 'nothing for an accepted slice');
select pg_temp.confirm('shop', '1', 'one', 1, '{"1": 2, "2": 1}');
select is(pg_temp.sees('1'), null, 'nor when only the shop confirmed');

-- The smaller quantity counts: 1 Milk and 1 Bread
select pg_temp.confirm('driver', 'd', 'one', 1, '{"1": 1, "2": 1}');
select is(pg_temp.sees('1'), pg_temp.line('one', 1, 550), 'owed what both sides confirmed');
select is(pg_temp.total('1'), '1:550', 'and the total matches');
select is(pg_temp.sees('2'), null, 'another shop sees none of it');
select is(pg_temp.total('2'), '2:0', 'nor in its total');
select pg_temp.hand_over('one', 2);
select is(pg_temp.sees('2'), pg_temp.line('one', 2, 200), 'it sees its own');
select pg_temp.login('1');
select is((select handed_over_at from get_my_shop_owed()),
          (select created_at from order_events where slice_id = pg_temp.slice('one', 1) and event_type = 'slice_handed_over'), 'with the time of the handover');

-- Goods lost with the driver are still owed
select pg_temp.drop_out('d', 'one');
select is(pg_temp.status('one', 1), 'lost', 'the driver gives up with the goods');
select is(pg_temp.sees('1'), pg_temp.line('one', 1, 550), 'the shop is still owed for them');
select is(pg_temp.total('1'), '1:550', 'in the total too');

-- Free goods were handed over as well, for $0
select pg_temp.place('free', array[1, 5]), pg_temp.accept('free'), pg_temp.claim('free', 'e');
select pg_temp.confirm('shop', '1', 'free', 1, '{"1": 0, "5": 1}'), pg_temp.confirm('driver', 'e', 'free', 1, '{"1": 0, "5": 1}');
select is(pg_temp.sees('1'), pg_temp.line('free', 1, 0) || ', ' || pg_temp.line('one', 1, 550), 'a free handover is listed with 0');

-- Someone in both shops
insert into shop_members (shop_id, user_id) select id, pg_temp.u('3') from shops where id::text like '10000000-%';
select is(pg_temp.total('3'), '1:550, 2:200', 'one total per shop, never added together');

-- Nobody else
select is(pg_temp.sees('a'), null, 'the customer sees nothing');
select is(pg_temp.total('a'), null, 'and no total');
select is(pg_temp.sees('d'), null, 'the driver sees nothing');
select is(pg_temp.total('d'), null, 'and no total');
select is(pg_get_function_result('public.get_my_shop_owed()'::regprocedure),
  'TABLE(order_id uuid, slice_id uuid, owed_cents bigint, handed_over_at timestamp with time zone)', 'no customer or driver data');
select is(pg_get_function_result('public.get_my_shop_owed_total()'::regprocedure), 'TABLE(shop_id uuid, owed_cents bigint)', 'nor in the total');

select * from finish();
rollback;
