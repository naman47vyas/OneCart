-- Everything runs in one transaction and is rolled back, so now() never moves.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path = public, extensions;
select plan(33);

-- a: customer. 1, 2, 3: members of shops A ($2.50 slice), B ($3), C ($2.05).
create function pg_temp.u(c text) returns uuid language sql as $$ select ('00000000-0000-0000-0000-00000000000' || c)::uuid $$;
insert into auth.users (id, email) select pg_temp.u(c), c || '@test.local' from unnest(array['a','1','2','3']) c;
insert into customers (user_id, display_name) values (pg_temp.u('a'), 'A');
insert into shops (id, name, pickup_address)
select ('10000000-0000-0000-0000-00000000000' || n)::uuid, 'Shop ' || chr(64 + n), 'x' from generate_series(1, 3) n;
insert into shop_members (shop_id, user_id)
select ('10000000-0000-0000-0000-00000000000' || n)::uuid, pg_temp.u(n::text) from generate_series(1, 3) n;
insert into products (id, shop_id, name, price_cents)
select ('20000000-0000-0000-0000-00000000000' || n)::uuid, ('10000000-0000-0000-0000-00000000000' || n)::uuid, 'P' || n,
       (array[125, 300, 205])[n] from generate_series(1, 3) n;

-- Places an order with shops 1..p_shops (2 x P1, 1 x P2, 1 x P3) and authorizes it.
create temp table t (name text primary key, id uuid) on commit drop;
create function pg_temp.place(p_name text, p_shops int, p_authorize boolean default true) returns void language plpgsql as $$
declare v_id uuid;
begin
  perform set_config('request.jwt.claims', json_build_object('sub', pg_temp.u('a'))::text, true);
  v_id := public.place_order(p_name, 'home', 1, 1, (select jsonb_agg(jsonb_build_object(
    'product_id', '20000000-0000-0000-0000-00000000000' || n, 'quantity', case n when 1 then 2 else 1 end)) from generate_series(1, p_shops) n));
  insert into t values (p_name, v_id);
  if p_authorize then
    perform public.save_payment_intent(a.payment_id, 'pi_test_' || p_name) from public.start_authorization(v_id, pg_temp.u('a')) a;
    perform public.record_authorization_succeeded('pi_test_' || p_name, public.order_total_cents(v_id), now() + interval '7 days');
  end if;
end $$;
create function pg_temp.slice(p_name text, n int) returns uuid language sql as $$
  select s.id from public.order_slices s join t on t.id = s.order_id
  where t.name = p_name and s.shop_id = ('10000000-0000-0000-0000-00000000000' || n)::uuid $$;
-- Shop n's login answers.
create function pg_temp.respond(p_name text, n int, p_accept boolean, p_as text default null) returns text language plpgsql as $$
declare v_slice uuid := pg_temp.slice(p_name, n); v_result text;
begin
  perform set_config('request.jwt.claims', json_build_object('sub', pg_temp.u(coalesce(p_as, n::text)))::text, true);
  set local role authenticated;
  v_result := public.respond_to_slice(v_slice, p_accept);
  reset role;
  return v_result;
end $$;
create function pg_temp.messages(p_name text) returns text[] language sql as $$
  select coalesce(array_agg(n.message_snapshot order by n.message_snapshot), '{}') from public.notifications n join t on t.id = n.order_id where t.name = p_name $$;
create function pg_temp.state(p_name text) returns text language sql as $$
  select o.status || ':' || (select string_agg(s.status, ',' order by s.shop_id) from public.order_slices s where s.order_id = o.id)
         || ':' || (o.driver_deadline is not null) from public.orders o join t on t.id = o.id where t.name = p_name $$;
create function pg_temp.overdue(p_name text, n int) returns void language sql as $$
  update public.order_slices set response_deadline = now() where id = pg_temp.slice(p_name, n) $$;

select results_eq($$select format_cents(c) from unnest(array[0, 5, 200, 205, 250, 123456]) c$$,
  array['$0', '$0.05', '$2', '$2.05', '$2.50', '$1234.56'], 'amounts');

-- One accepts, one rejects, one stays silent
select pg_temp.place('mixed', 3);
select is(pg_temp.respond('mixed', 1, false), 'rejected', 'shop A rejects');
select is(pg_temp.messages('mixed'),
  array['Shop A rejected your items. You will not be charged the $2.50 for them. The rest of your order is not affected.'], 'the agreed rejection message');
select is(pg_temp.respond('mixed', 2, true), 'accepted', 'shop B accepts');
select is(pg_temp.state('mixed'), 'open:rejected,accepted,pending:false', 'no driver search while a shop has not answered');
select is_empty('select * from expire_slice_responses()', 'nobody times out early');
select pg_temp.overdue('mixed', 3);
select throws_ok($$select pg_temp.respond('mixed', 3, true)$$, 'P0001', 'this slice is not awaiting a response', 'at the deadline it is too late to answer');
select results_eq('select * from expire_slice_responses()', $$select t.id, pg_temp.slice('mixed', 3) from t where name = 'mixed'$$, 'and the job times it out');
select is_empty('select * from expire_slice_responses()', 'once');
select is(pg_temp.state('mixed'), 'open:rejected,accepted,timed_out:true', 'one acceptance keeps the order and starts the driver search');
select is((select driver_deadline - now() from orders join t using (id) where name = 'mixed'), interval '30 minutes', 'for 30 minutes');
select ok(pg_temp.messages('mixed') @> array['Shop C did not respond. You will not be charged the $2.05 for its items. The rest of your order is not affected.']
  and cardinality(pg_temp.messages('mixed')) = 2, 'the agreed timeout message, and nothing about the acceptance');
select results_eq($$select i.quantity, i.accepted_quantity from order_items i join order_slices s on s.id = i.slice_id join t on t.id = s.order_id where name = 'mixed' order by s.shop_id$$,
  $$values (2, 0), (1, 1), (1, 0)$$, 'accepted quantities');
select results_eq($$select e.event_type, e.actor_user_id from order_events e join t on t.id = e.order_id where name = 'mixed' and e.slice_id is not null order by e.id$$,
  $$values ('slice_rejected', pg_temp.u('1')), ('slice_accepted', pg_temp.u('2')), ('slice_timed_out', null)$$, 'who answered, and that silence is not a rejection');

-- Every shop says no
select pg_temp.place('none', 2);
select pg_temp.respond('none', 1, false);
select pg_temp.respond('none', 2, false);
select is(pg_temp.state('none'), 'cancelled:rejected,rejected:false', 'the last rejection cancels the order, without a driver search');
select is(pg_temp.messages('none'), array[
  'No shop could fulfil your order. It is cancelled and you will not be charged the $5.50.',
  'Shop A rejected your items. You will not be charged the $2.50 for them. The rest of your order is not affected.'],
  'the rejection that cancels the order gets only the order message');
select is((select count(*)::int from order_events e join t on t.id = e.order_id where name = 'none' and event_type = 'order_cancelled'), 1, 'cancelled once');
select ok(exists (select 1 from list_unreleased_holds() where stripe_payment_intent_id = 'pi_test_none'), 'the sweep will release its hold');
select ok(not exists (select 1 from list_unreleased_holds() where stripe_payment_intent_id = 'pi_test_mixed'), 'but not the hold of an order that goes on');

-- Silence
select pg_temp.place('silent', 2);
select pg_temp.overdue('silent', 1), pg_temp.overdue('silent', 2);
select is((select count(*)::int from expire_slice_responses()), 2, 'both shops time out in one run');
select is(pg_temp.state('silent'), 'cancelled:timed_out,timed_out:false', 'which cancels the order');
select is(pg_temp.messages('silent'), array['No shop could fulfil your order. It is cancelled and you will not be charged the $5.50.'], 'with one message');

select pg_temp.place('single', 1);
select pg_temp.respond('single', 1, false);
select is(pg_temp.messages('single'), array['No shop could fulfil your order. It is cancelled and you will not be charged the $2.50.'], 'a one-shop order never hears about the rest');

-- Accept first, reject last
select pg_temp.place('kept', 2);
select pg_temp.respond('kept', 1, true);
select pg_temp.respond('kept', 2, false);
select is(pg_temp.state('kept'), 'open:accepted,rejected:true', 'a last rejection does not cancel what another shop accepted');

-- Refusals
select pg_temp.place('fresh', 2), pg_temp.place('unpaid', 1, false);
select throws_ok($$select pg_temp.respond('fresh', 1, true, '2')$$, '42501', 'slice not found', 'another shop cannot answer');
select throws_ok($$select pg_temp.respond('fresh', 1, true, 'a')$$, '42501', 'slice not found', 'nor can the customer');
select throws_ok($$select pg_temp.respond('nope', 1, true)$$, '42501', 'slice not found', 'an unknown slice looks the same');
select throws_ok($$select pg_temp.respond('unpaid', 1, true)$$, '42501', 'slice not found', 'and so does an unpaid one');
select throws_ok($$select pg_temp.respond('fresh', 1, null)$$, 'P0001', 'say whether the slice is accepted', 'no answer is not an answer');
select throws_ok($$select pg_temp.respond('kept', 1, false)$$, 'P0001', 'this slice is not awaiting a response', 'a shop answers once');
update orders set status = 'cancelled' where id = (select id from t where name = 'fresh');
select throws_ok($$select pg_temp.respond('fresh', 1, true)$$, 'P0001', 'this slice is not awaiting a response', 'not on a cancelled order');

select ok(has_function_privilege('service_role', 'public.expire_slice_responses()', 'EXECUTE')
  and not has_function_privilege('authenticated', 'public.expire_slice_responses()', 'EXECUTE'), 'only the backend runs the job');
select ok(not bool_or(has_function_privilege(r, f, 'EXECUTE')), 'the helpers are internal')
from unnest(array['authenticated', 'service_role']) r,
     unnest(array['public.settle_slice_responses(uuid, text)', 'public.slice_total_cents(uuid)', 'public.format_cents(integer)']) f;

select * from finish();
rollback;
