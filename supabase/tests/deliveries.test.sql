-- Everything runs in one transaction and is rolled back, so now() never moves.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path = public, extensions;
select plan(39);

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

-- The door code
select pg_temp.place('coded');
select matches(pg_temp.code('coded'), '^[0-9]{6}$', 'a paid order has a 6 digit code');
select pg_temp.login('a');
set local role authenticated;
select is((select count(*)::int from order_otps where code ~ '^[0-9]{6}$'), 1, 'its customer reads it');
reset role;
select pg_temp.accept('coded'), pg_temp.claim('coded');
select pg_temp.login('d');
set local role authenticated;
select is_empty('select code from order_otps', 'the driver does not');
reset role;
select throws_ok($$select pg_temp.deliver('d', 'coded', pg_temp.code('coded'))$$, 'P0001', 'this order is not out for delivery', 'not before everything is collected');
select pg_temp.hand_over('coded', 1), pg_temp.hand_over('coded', 2);
select pg_temp.capture('coded');
select throws_ok($$select pg_temp.deliver('e', 'coded')$$, '42501', 'delivery not found', 'not by another driver');
select throws_ok($$select pg_temp.deliver('a', 'coded')$$, '42501', 'delivery not found', 'nor by the customer');
select throws_ok($$select pg_temp.deliver('d', 'coded', pg_temp.code('coded'), ' ')$$, 'P0001', 'delivery proof required', 'not without proof, even with the code');
select is(pg_temp.deliver('d', 'coded', 'x'), 'wrong_code', 'a wrong code is an answer');
select is(pg_temp.deliver('d', 'coded', pg_temp.code('coded')), 'delivered', 'the right one delivers');
select is(pg_temp.state('coded'), 'delivered:handed_over,handed_over:completed', 'the order is done');
select results_eq($$select event_type, latitude, photo_url, actor_user_id from deliveries where order_id = pg_temp.o('coded')$$, $$values ('delivered', 1::float8, 'https://x/p.jpg', pg_temp.u('d'))$$, 'with its proof');
select is((select string_agg(event_type, ' ' order by id) from order_events where order_id = pg_temp.o('coded') and event_type in ('order_delivered', 'receipt_confirmed')), 'order_delivered receipt_confirmed', 'the code confirms the receipt');
select is(pg_temp.message('coded', 'order_delivered'), 'Your order has been delivered. Thank you.', 'the agreed message');
select throws_ok($$select pg_temp.deliver('d', 'coded')$$, 'P0001', 'this order is not out for delivery', 'once');

-- Guessing
select pg_temp.on_its_way('guess');
select is((select string_agg(pg_temp.deliver('d', 'guess', 'no'), ' ') from generate_series(1, 5)), 'wrong_code wrong_code wrong_code wrong_code wrong_code', 'five guesses');
select is(pg_temp.deliver('d', 'guess', pg_temp.code('guess')), 'code_locked', 'then even the right code is refused');
select is((select failed_attempts from order_otps where order_id = pg_temp.o('guess')), 5, 'and nothing more is counted');
select is(pg_temp.deliver('d', 'guess'), 'delivered_without_code', 'proof alone still delivers');
select is((select count(*)::int from order_events where order_id = pg_temp.o('guess') and event_type = 'receipt_confirmed'), 0, 'without confirming the receipt');

-- Nobody answers, then it cannot be delivered
select pg_temp.on_its_way('nobody'), pg_temp.capture('nobody');
select throws_ok($$select pg_temp.fail('e', 'nobody', 'undeliverable')$$, '42501', 'delivery not found', 'another driver cannot fail it');
select throws_ok($$select pg_temp.fail('d', 'nobody', 'deadline_passed')$$, 'P0001', 'the reason is nobody_answered or undeliverable', 'a driver does not decide about the deadline');
select pg_temp.fail('d', 'nobody', 'nobody_answered'), pg_temp.fail('d', 'nobody', 'nobody_answered');
select is(pg_temp.state('nobody') || ' ' || coalesce(pg_temp.refunds('nobody'), 'no refund'), 'out_for_delivery:handed_over,handed_over:active no refund', 'nobody answering changes nothing yet');
select is(pg_temp.message('nobody', 'nobody_answered'), 'The driver could not reach you. They will try again. | The driver could not reach you. They will try again.', 'the customer hears of each try');
select pg_temp.fail('d', 'nobody', 'undeliverable');
select is(pg_temp.state('nobody') || ' ' || pg_temp.refunds('nobody'), 'delivery_failed:handed_over,handed_over:completed pending 1000', 'then it ends, with a full refund');
select is(pg_temp.message('nobody', 'delivery_failed'), 'The driver could not complete your delivery. Your order is cancelled and your payment will be refunded in full.', 'the agreed message');
select is(pg_temp.ledger('nobody'), 'order_clearing -1000, platform_loss 1000, shop_payable -1000, stripe_cash 1000', 'the shops stay owed; the $10 on order_clearing goes back to the customer');
select throws_ok($$select pg_temp.deliver('d', 'nobody')$$, 'P0001', 'this order is not out for delivery', 'and is not delivered afterwards');

-- The deadline, before anything was charged
select pg_temp.on_its_way('late');
select is_empty($$select * from expire_deliveries() where order_id in (select id from t)$$, 'nothing expires early');
update orders set delivery_deadline = now() where id = pg_temp.o('late');
select throws_ok($$select pg_temp.deliver('d', 'late')$$, 'P0001', 'this order is not out for delivery', 'at the deadline it is too late to deliver');
select results_eq($$select * from expire_deliveries() where order_id in (select id from t)$$, $$select pg_temp.o('late')$$, 'and the job ends it');
select is_empty($$select * from expire_deliveries() where order_id in (select id from t)$$, 'once');
select is(pg_temp.message('late', 'delivery_failed'), 'Your delivery could not be completed in time. Your order is cancelled and you will not be charged.', 'nobody is promised a refund of money that was never taken');
select is(coalesce(pg_temp.refunds('late'), 'no refund') || '; ' || pg_temp.ledger('late'), 'no refund; order_clearing 0, platform_loss 1000, shop_payable -1000, stripe_cash 0', 'the platform bears it');
select ok(exists (select 1 from list_unreleased_holds() where stripe_payment_intent_id = 'pi_test_late'), 'and the sweep releases the hold');

-- The deadline after the charge
select pg_temp.on_its_way('late paid'), pg_temp.capture('late paid');
update orders set delivery_deadline = now() where id = pg_temp.o('late paid');
select expire_deliveries();
select is(pg_temp.message('late paid', 'delivery_failed') || ' ' || pg_temp.refunds('late paid'), 'Your delivery could not be completed in time. Your order is cancelled and your payment will be refunded in full. pending 1000', 'the agreed message, and the refund');

-- The charge arrives after the end
select pg_temp.on_its_way('crossed');
select * from start_capture(pg_temp.o('crossed'));
select pg_temp.fail('d', 'crossed', 'undeliverable');
select is(pg_temp.refunds('crossed'), null, 'nothing charged, nothing to refund');
select record_capture_succeeded(pg_temp.key('crossed', 1), 1000);
select is(pg_temp.refunds('crossed'), 'pending 1000', 'a charge that went through after all is refunded');

select is((select count(*)::int from (select idempotency_key from ledger_entries group by 1 having sum(amount_cents) <> 0) x), 0, 'every movement sums to zero');
select ok(has_function_privilege('service_role', 'public.expire_deliveries()', 'EXECUTE') and not has_function_privilege('authenticated', 'public.expire_deliveries()', 'EXECUTE')
  and not bool_or(has_function_privilege('authenticated', f, 'EXECUTE')), 'the job and the helpers are not for clients')
from unnest(array['public.create_refund(uuid, integer, uuid, uuid, uuid)', 'public.fail_delivery(uuid, uuid, text, uuid)', 'public.lock_my_delivery(uuid)', 'public.refund_ended_order(uuid)']) f;
select * from finish();
rollback;
