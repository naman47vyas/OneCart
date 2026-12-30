-- Everything runs in one transaction and is rolled back, so now() never moves.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path = public, extensions;
select plan(56);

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
-- What each login must NOT see or change when it calls the API directly. Role a is the
-- customer of every order here, b is another customer.
insert into auth.users (id, email) values (pg_temp.u('b'), 'b@test.local');
insert into customers (user_id, display_name) values (pg_temp.u('b'), 'B');
select pg_temp.on_its_way('mine'), pg_temp.capture('mine');
-- An order nobody has paid for, with a slice for shop A.
select pg_temp.login('a');
insert into t select 'unpaid', place_order('unpaid', 'Secret Street', 1, 1, jsonb_build_array(jsonb_build_object('product_id', pg_temp.p(1), 'quantity', 1)));
grant all on t to anon, authenticated;

-- Another customer
select pg_temp.login('b');
set local role authenticated;
select is_empty('select * from orders', 'another customer reads no order');
select is_empty('select id, status from order_slices', 'no slice');
select is_empty('select * from order_items', 'no item');
select is_empty('select id, captured_cents from payments', 'no payment');
select is_empty('select * from notifications', 'no message');
select is_empty('select order_id, code from order_otps', 'no door code');
select is_empty('select id, driver_name_snapshot from driver_assignments', 'and no driver');
select throws_ok(format('select get_my_order(%L)', pg_temp.o('mine')), '42501', 'order not found', 'not through the order view either');
select throws_ok(format('select answer_confirmation(%L, true)', pg_temp.o('mine')), '42501', 'order not found', 'and cannot answer for the customer');
reset role;

-- Shop A
select pg_temp.login('1');
set local role authenticated;
select is((select count(*)::int from order_slices), 1, 'a shop reads its paid slice, not the unpaid one');
select is_empty($$select id from order_slices where shop_id <> '10000000-0000-0000-0000-000000000001'$$, 'and no other shop''s');
select is_empty($$select id from order_items where shop_id <> '10000000-0000-0000-0000-000000000001'$$, 'nor its items');
select is_empty('select delivery_address_snapshot from orders', 'not where the customer lives');
select is_empty('select * from get_my_deliveries()', 'nor through the driver''s view');
select is_empty('select id, captured_cents from payments', 'not what the customer paid');
select throws_ok('select pickup_address_snapshot from order_slices', '42501', null, 'and no addresses from slices');
select throws_ok(format('select respond_to_slice(%L, true)', pg_temp.slice('mine', 2)), '42501', 'slice not found', 'it cannot answer for another shop');
reset role;

-- Drivers
select pg_temp.login('e');
set local role authenticated;
select is_empty('select * from get_my_deliveries()', 'a driver sees no one else''s delivery');
select is_empty('select * from get_my_delivery_items()', 'nor its items');
select is_empty('select * from orders', 'and reads no order directly');
select throws_ok(format('select record_delivery(%L, null, 1, 1, %L)', pg_temp.o('mine'), 'x'), '42501', 'delivery not found', 'nor delivers it');
reset role;
select pg_temp.login('d');
set local role authenticated;
select is((select count(delivery_address)::int from get_my_deliveries()), 2, 'the active driver sees the address');
reset role;
select pg_temp.deliver('d', 'mine');
select pg_temp.login('d');
set local role authenticated;
select is((select count(*)::int || ' ' || count(delivery_address) from get_my_deliveries()), '2 0', 'and after delivering no longer');
select is_empty('select code from order_otps', 'never the door code');

-- Closed to every login
select throws_ok(format('select 1 from %I limit 1', c), '42501', null, 'no login reads ' || c)
from unnest(array['ledger_entries', 'payment_attempts', 'refund_attempts', 'stripe_events', 'order_events', 'deliveries', 'claims']) c;
reset role;
select is((select string_agg(c.relname || ' ' || p, ', ') from pg_class c, unnest(array['INSERT', 'UPDATE', 'DELETE', 'TRUNCATE']) p, unnest(array['anon', 'authenticated']) r
  where c.relnamespace = 'public'::regnamespace and c.relkind = 'r' and has_table_privilege(r, c.oid, p)), null, 'no login writes to any table directly');

-- Nobody logged in
set local role anon;
select set_config('request.jwt.claims', '', true);
select throws_ok(format('select 1 from public.%I limit 1', tablename), '42501', null, 'without a login nobody reads ' || tablename)
from pg_tables where schemaname = 'public' order by tablename;
reset role;

select * from finish();
rollback;
