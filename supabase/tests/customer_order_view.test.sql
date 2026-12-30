-- Everything runs in one transaction and is rolled back, so now() never moves.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path = public, extensions;
select plan(22);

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
create function pg_temp.view(p_name text, c text default 'a') returns jsonb language plpgsql as $$
declare v_order uuid := pg_temp.o(p_name); v jsonb;
begin
  perform pg_temp.login(c);
  set local role authenticated;
  v := public.get_my_order(v_order);
  reset role;
  return v;
end $$;
create function pg_temp.brief(p_name text) returns text language sql as $$
  select (v->>'status') || ' ' || (v->>'current_total_cents') || ' ' || (select string_agg((s->>'status') || ' ' || (s->>'amount_cents'), ', ') from jsonb_array_elements(v->'slices') s)
  from pg_temp.view(p_name) v $$;

-- The bill follows what is still coming
select pg_temp.place('main');
select is(pg_temp.brief('main'), 'open 1000 pending 800, pending 200', 'before any answer');
select pg_temp.login('1');
select amend_slice(pg_temp.slice('main', 1), jsonb_build_array(
  jsonb_build_object('order_item_id', pg_temp.item('main', 1), 'replacement_product_id', pg_temp.p(3), 'replacement_quantity', 2)));
select is(jsonb_path_query_first(pg_temp.view('main'), '$.slices[0].items[*] ? (@.name == "Milk").replacement'), 'null'::jsonb, 'an offer is not a replacement yet');
select pg_temp.accept('main');
select isnt(pg_temp.view('main')->'deadlines'->>'confirmation', null, 'the time left to answer');
select pg_temp.login('a');
select answer_confirmation(pg_temp.o('main'), true);
select is(pg_temp.brief('main'), 'open 850 accepted 650, accepted 200', 'after a confirmed replacement');
select is(jsonb_path_query_first(pg_temp.view('main'), '$.slices[0].items[*] ? (@.name == "Milk")'),
  '{"name": "Milk", "quantity": 2, "accepted_quantity": 0, "unit_price_cents": 250, "replacement": {"name": "Oat Milk", "quantity": 2, "price_cents": 350}}'::jsonb, 'the item and what replaces it');
select is(pg_temp.view('main')->>'driver_name', null, 'nobody is driving yet');
select pg_temp.claim('main');
select is(pg_temp.view('main')->>'driver_name', 'Dana', 'the driver''s name');
select isnt(jsonb_path_query_first(pg_temp.view('main'), '$.slices[0].handover_deadline'), 'null'::jsonb, 'and the time the shops have');
select pg_temp.hand_over('main', 1);
select pg_temp.confirm('shop', '2', 'main', 2, '{"4": 0}'), pg_temp.confirm('driver', 'd', 'main', 2, '{"4": 0}');
select is(pg_temp.brief('main'), 'out_for_delivery 650 handed_over 650, not_handed_over 0', 'only what was handed over');
select isnt(pg_temp.view('main')->'deadlines'->>'delivery', null, 'the time to deliver');
select * from start_capture(pg_temp.o('main'));
select record_capture_succeeded('order-' || pg_temp.o('main') || '-capture-1', 650);
select is(pg_temp.view('main')->'payment', '{"status": "succeeded", "authorized_cents": 1000, "captured_cents": 650, "decline_reason": null}'::jsonb, 'what was held and what was paid');
select is((select string_agg(e->>'event_type', ' ') from jsonb_array_elements(pg_temp.view('main')->'events') e),
  'order_placed payment_authorized slice_substitution_offered slice_accepted confirmation_requested confirmation_confirmed driver_assigned slice_handed_over slice_not_handed_over order_out_for_delivery', 'every step');
select is((select string_agg(distinct k, ',' order by k) from jsonb_array_elements(pg_temp.view('main')->'events') e, jsonb_object_keys(e) k), 'created_at,event_type', 'an event shows only what and when');

-- Claims and refunds, written directly: their functions come later
insert into claims (id, order_id, slice_id, event_type, actor_user_id) values ('50000000-0000-0000-0000-000000000001', pg_temp.o('main'), pg_temp.slice('main', 1), 'opened', pg_temp.u('a'));
insert into claims (order_id, slice_id, claim_id, event_type, actor_user_id, decision_reason) values (pg_temp.o('main'), pg_temp.slice('main', 1), '50000000-0000-0000-0000-000000000001', 'accepted', pg_temp.u('2'), 'wrong address');
insert into refunds (payment_id, claim_id, amount_cents) select id, '50000000-0000-0000-0000-000000000001', 650 from payments where order_id = pg_temp.o('main');
select is((select string_agg((c->>'event_type') || ' ' || coalesce(c->>'decision_reason', '-'), ', ' order by c->>'event_type') from jsonb_array_elements(pg_temp.view('main')->'claims') c), 'accepted wrong address, opened -', 'claims, with the reason for the decision');
select is(pg_temp.view('main')->'refunds', '[{"status": "pending", "amount_cents": 650}]'::jsonb, 'and refunds');

-- Nobody's login
select is((select string_agg(c, ',') from unnest(array['a','d','e','1','2']) c where pg_temp.view('main')::text like '%' || pg_temp.u(c) || '%'), null, 'no login ID anywhere in it');
select throws_ok($$select pg_temp.view('main', '1')$$, '42501', 'order not found', 'a shop cannot call it');
select throws_ok($$select pg_temp.view('main', 'd')$$, '42501', 'order not found', 'nor the driver');
insert into customers (user_id, display_name) values (pg_temp.u('e'), 'E');
select throws_ok($$select pg_temp.view('main', 'e')$$, '42501', 'order not found', 'nor another customer');
select throws_ok($$select pg_temp.view('nope')$$, '42501', 'order not found', 'an unknown order looks the same');

-- After a driver gave up
select pg_temp.drop_out('d', 'main');
select is(pg_temp.brief('main') || ' ' || coalesce(pg_temp.view('main')->>'driver_name', 'nobody'), 'cancelled 0 lost 0, not_handed_over 0 nobody', 'nothing is coming any more');

select ok(not has_function_privilege('anon', 'public.get_my_order(uuid)', 'EXECUTE') and not has_function_privilege('authenticated', 'public.slice_amount_cents(uuid)', 'EXECUTE'), 'only for logged in customers');
select * from finish();
rollback;
