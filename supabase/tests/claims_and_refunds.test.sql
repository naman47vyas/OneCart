-- Everything runs in one transaction and is rolled back, so now() never moves.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path = public, extensions;
select plan(63);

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
insert into auth.users (id, email) values (pg_temp.u('9'), 'support@test.local');
-- $10 paid and delivered, on proof alone.
create function pg_temp.delivered(p_name text) returns void language plpgsql as $$
begin
  perform pg_temp.on_its_way(p_name), pg_temp.capture(p_name);
  perform pg_temp.deliver('d', p_name);
end $$;
create function pg_temp.claim_goods(p_name text, n int, c text default 'a') returns uuid language plpgsql as $$
declare v_order uuid := pg_temp.o(p_name); v_slice uuid := pg_temp.slice(p_name, n); v uuid;
begin
  perform pg_temp.login(c);
  set local role authenticated;
  v := public.open_claim(v_order, v_slice);
  reset role;
  return v;
end $$;
create function pg_temp.opened(p_name text, n int) returns uuid language sql as $$ select id from public.claims where slice_id = pg_temp.slice(p_name, n) and event_type = 'opened' $$;
create function pg_temp.refund(p_name text) returns uuid language sql as $$
  select r.id from public.refunds r join public.payments p on p.id = r.payment_id where p.order_id = pg_temp.o(p_name) $$;
create function pg_temp.rkey(p_name text, n int) returns text language sql as $$ select 'refund-' || pg_temp.refund(p_name) || '-attempt-' || n $$;
create function pg_temp.result(p_name text, n int, p_stripe_id text, p_status text) returns boolean language sql as $$
  select public.record_refund_result(pg_temp.refund(p_name), pg_temp.rkey(p_name, n), p_stripe_id, p_status, case when p_status = 'failed' then 'lost_or_stolen_card' end) $$;

-- Opening
select pg_temp.on_its_way('claims'), pg_temp.capture('claims');
select throws_ok($$select pg_temp.claim_goods('claims', 1)$$, 'P0001', 'only delivered goods can be claimed', 'not before delivery');
select pg_temp.deliver('d', 'claims');
select throws_ok($$select pg_temp.claim_goods('claims', 1, '1')$$, '42501', 'order not found', 'only the customer');
select throws_ok($$select open_claim(pg_temp.o('claims'), gen_random_uuid())$$, '42501', 'order not found', 'only for a slice of the order');
select isnt(pg_temp.claim_goods('claims', 1), null, 'the customer opens a claim');
select isnt((select delivery_id from claims where id = pg_temp.opened('claims', 1)), null, 'against that delivery');
select throws_ok($$select pg_temp.claim_goods('claims', 1)$$, 'P0001', 'there is already a claim for these goods', 'once per shop');
select isnt(pg_temp.claim_goods('claims', 2), null, 'and another for the other shop');
select pg_temp.on_its_way('confirmed'), pg_temp.capture('confirmed');
select pg_temp.deliver('d', 'confirmed', pg_temp.code('confirmed'));
select throws_ok($$select pg_temp.claim_goods('confirmed', 1)$$, 'P0001', 'the receipt was confirmed with the door code', 'not after the code confirmed the receipt');

-- Deciding
select throws_ok($$select decide_claim(pg_temp.opened('claims', 1), true, 'x', gen_random_uuid())$$, 'P0001', 'unknown operator', 'the operator is a real user');
select throws_ok($$select decide_claim(gen_random_uuid(), true, 'x', pg_temp.u('9'))$$, 'P0001', 'unknown claim', 'the claim exists');
select throws_ok($$select decide_claim(pg_temp.opened('claims', 1), false, ' ', pg_temp.u('9'))$$, 'P0001', 'a decision needs an answer and a reason', 'and has a reason');
select throws_ok(format('select decide_claim(%L, true, %L, %L)', pg_temp.opened('claims', 1), 'x', pg_temp.u(c)),
  '42501', 'someone with a part in the order cannot decide about it', 'nobody decides about their own order: ' || c) from unnest(array['a', 'd', '1', '2']) c;
select decide_claim(pg_temp.opened('claims', 1), true, 'proof shows another door', pg_temp.u('9'));
select is(pg_temp.message('claims', 'claim_accepted'), 'Your claim for Shop A''s items was accepted. You will be refunded $8.', 'the agreed message');
select is(pg_temp.refunds('claims'), 'pending 800', 'what they paid for that shop');
select throws_ok($$select decide_claim(pg_temp.opened('claims', 1), false, 'x', pg_temp.u('9'))$$, 'P0001', 'this claim is already decided', 'one decision');
select decide_claim(pg_temp.opened('claims', 2), false, 'The photo shows your door.', pg_temp.u('9'));
select is(pg_temp.message('claims', 'claim_rejected'), 'Your claim for Shop B''s items was rejected. Reason: The photo shows your door.', 'the agreed message');
select is(pg_temp.refunds('claims'), 'pending 800', 'a rejected claim refunds nothing');
select is(pg_temp.ledger('claims'), 'order_clearing -800, platform_loss 800, shop_payable -1000, stripe_cash 1000', 'the shop stays owed, the platform bears it');

-- Sending the refund
select results_eq($$select l.refund_id from list_pending_refunds() l where l.refund_id = pg_temp.refund('claims')$$, $$select pg_temp.refund('claims')$$, 'it is waiting to be sent');
select results_eq($$select * from start_refund(pg_temp.refund('claims'))$$, $$select pg_temp.rkey('claims', 1), 800, 'pi_test_claims'$$, 'the first attempt');
select results_eq($$select refund_key from start_refund(pg_temp.refund('claims'))$$, $$select pg_temp.rkey('claims', 1)$$, 'no answer: the same key');
select ok(pg_temp.result('claims', 1, 're_1', 'pending'), 'Stripe is working on it');
select is_empty($$select 1 from list_pending_refunds() l where l.refund_id = pg_temp.refund('claims')$$, 'so it is not sent again');
select throws_ok($$select * from start_refund(pg_temp.refund('claims'))$$, 'P0001', 'this refund is not waiting to be sent', 'nor can it be');
select is(pg_temp.message('claims', 'refund_issued'), null, 'and the customer is not told too early');
select ok(record_refund_event('re_1', 'succeeded', null), 'the webhook reports success');
select ok(not record_refund_event('re_1', 'succeeded', null), 'once');
select ok(not record_refund_event('re_1', 'pending', null), 'and it does not go back');
select is(pg_temp.message('claims', 'refund_issued'), 'Your refund of $8 has been issued.', 'the agreed message');
select is(pg_temp.ledger('claims'), 'order_clearing 0, platform_loss 800, shop_payable -1000, stripe_cash 200', 'owed 10 = captured 10 - refunded 8 + loss 8');

create function pg_temp.support(p_name text) returns text language sql as $$
  select l.reason || ' ' || l.amount_cents || ' ' || l.stripe_payment_intent_id || ' ' || coalesce(l.last_error_code, '-')
  from public.list_refunds_needing_support() l where l.order_id = pg_temp.o(p_name) and l.refund_id = pg_temp.refund(p_name) and l.customer_id = pg_temp.u('a') $$;
select is(pg_temp.support('claims'), null, 'a refund that worked is not support''s business');

-- It fails after all, and again
select ok(record_refund_event('re_1', 'failed', 'lost_or_stolen_card'), 'a success can still fail');
select is(pg_temp.message('claims', 'refund_retrying'), 'We told you your $8 refund was complete, but it failed. We are retrying it.', 'the customer is corrected');
select is(pg_temp.ledger('claims'), 'order_clearing -800, platform_loss 800, shop_payable -1000, stripe_cash 1000', 'and the money is back in the ledger');
select results_eq($$select refund_key from start_refund(pg_temp.refund('claims'))$$, $$select pg_temp.rkey('claims', 2)$$, 'the next attempt has the next key');
select ok(not record_refund_event('re_unknown', 'succeeded', null), 'somebody else''s refund changes nothing');
select is(pg_temp.support('claims'), null, 'one failure is still ours to retry');
select pg_temp.result('claims', 2, 're_2', 'pending');
select ok(not record_refund_event('re_1', 'succeeded', null), 'nor does the refund that was replaced');
select record_refund_event('re_2', 'failed', 'x');
select is(pg_temp.message('claims', 'refund_failed'), 'Your $8 refund failed again. Support will contact you.', 'the second failure goes to support');
select is_empty($$select 1 from list_pending_refunds() l where l.refund_id = pg_temp.refund('claims')$$, 'and is not tried again');
select is(pg_temp.support('claims'), 'failed_twice 800 pi_test_claims x', 'where support finds it');

-- The webhook overtakes the answer
update driver_assignments set status = 'completed', ended_at = now() where status = 'active';
select pg_temp.delivered('overtaken');
select decide_claim(pg_temp.claim_goods('overtaken', 2), true, 'ok', pg_temp.u('9'));
select * from start_refund(pg_temp.refund('overtaken'));
select record_stripe_event('evt_r', 'refund.updated', now(), 're_9', '{"data": {"object": {"id": "re_9", "status": "succeeded"}}}');
select ok(not record_refund_event('re_9', 'succeeded', null), 'an unknown refund ID is only stored');
select pg_temp.result('overtaken', 1, 're_9', 'pending');
select is(pg_temp.refunds('overtaken') || ' ' || pg_temp.message('overtaken', 'refund_issued'), 'succeeded 200 Your refund of $2 has been issued.', 'and applied once the ID is known');
-- A quiet first failure, and an attempt without an answer for a day
select pg_temp.delivered('quiet');
select decide_claim(pg_temp.claim_goods('quiet', 2), true, 'ok', pg_temp.u('9'));
select * from start_refund(pg_temp.refund('quiet'));
select pg_temp.result('quiet', 1, null, 'failed');
select is((select count(*)::int from notifications where order_id = pg_temp.o('quiet') and event_type like 'refund%'), 0, 'a failure nobody heard a success about is retried quietly');
insert into refund_attempts (refund_id, event_type, idempotency_key, created_at) values (pg_temp.refund('quiet'), 'started', pg_temp.rkey('quiet', 2), now() - interval '24 hours');
select is_empty($$select 1 from list_pending_refunds() l where l.refund_id = pg_temp.refund('quiet')$$, 'a key Stripe may have forgotten is not used again');
select is(pg_temp.support('quiet'), 'no_answer 200 pi_test_quiet lost_or_stolen_card', 'and support finds that one too');
select results_eq($$select refund_id from notify_unanswered_refunds() where refund_id in (select r.id from refunds r join payments p on p.id = r.payment_id join t on t.id = p.order_id)$$,
  $$select pg_temp.refund('quiet')$$, 'its customer is told, and nobody else''s');
select is_empty($$select refund_id from notify_unanswered_refunds() where refund_id = pg_temp.refund('quiet')$$, 'once, however often the timer runs');
select is(pg_temp.message('quiet', 'refund_unanswered'),
  'We are still checking your $2 refund with our payment provider. You do not need to do anything; support will contact you.', 'the agreed message');
select pg_temp.result('quiet', 2, null, 'failed');
select is(pg_temp.message('quiet', 'refund_failed') || ' / ' || pg_temp.support('quiet'),
  'Your $2 refund failed again. Support will contact you. / failed_twice 200 pi_test_quiet lost_or_stolen_card', 'two refusals reach the customer and support, without a success before them');
-- Every refund that is not finished is waiting for exactly one of: us, Stripe, or a person
select is((select count(*)::int from refunds r where r.status in ('pending', 'failed')
    and (r.id in (select refund_id from list_pending_refunds()))::int + (r.id in (select refund_id from list_refunds_needing_support()))::int
      + (exists (select 1 from refund_attempts a where a.refund_id = r.id and a.event_type = 'pending'
                 and not exists (select 1 from refund_attempts x where x.idempotency_key = a.idempotency_key and x.event_type in ('succeeded', 'failed'))))::int <> 1),
  0, 'no refund falls between the lists');

-- The payment first, then the claim
select pg_temp.on_its_way('uncharged');
select pg_temp.deliver('d', 'uncharged');
select pg_temp.claim_goods('uncharged', 1);
select throws_ok($$select decide_claim(pg_temp.opened('uncharged', 1), true, 'ok', pg_temp.u('9'))$$, 'P0001', 'the payment is still being taken, decide afterwards', 'not while a charge could still follow');
select record_payment_canceled('pi_test_uncharged'), settle_expired_hold(pg_temp.o('uncharged'));
select decide_claim(pg_temp.opened('uncharged', 1), true, 'ok', pg_temp.u('9'));
select is(pg_temp.message('uncharged', 'claim_accepted') || ' ' || coalesce(pg_temp.refunds('uncharged'), 'no refund'), 'Your claim for Shop A''s items was accepted. You will not be charged the $8 for them. no refund', 'nothing paid, nothing refunded');
select is(pg_temp.ledger('uncharged'), 'order_clearing 0, platform_loss 1000, shop_payable -1000, stripe_cash 0', 'and the loss counts once');

-- A driver gives up after the charge
select pg_temp.on_its_way('lost paid'), pg_temp.capture('lost paid');
select pg_temp.drop_out('d', 'lost paid');
select is(pg_temp.refunds('lost paid'), 'pending 1000', 'the promised refund');
select is((select dropout_assignment_id from refunds where id = pg_temp.refund('lost paid')), (select id from driver_assignments where order_id = pg_temp.o('lost paid')), 'with its cause');
select pg_temp.on_its_way('lost midway');
select * from start_capture(pg_temp.o('lost midway'));
select pg_temp.drop_out('d', 'lost midway');
select record_capture_succeeded(pg_temp.key('lost midway', 1), 1000);
select is(pg_temp.refunds('lost midway'), 'pending 1000', 'also when the charge went through afterwards');
select throws_ok($$insert into refunds (payment_id, amount_cents) select id, 1 from payments limit 1$$, '23514', null, 'a refund needs a cause');

select is((select count(*)::int from (select idempotency_key from ledger_entries group by 1 having sum(amount_cents) <> 0) x), 0, 'every movement sums to zero');
select ok(bool_and(has_function_privilege('service_role', f, 'EXECUTE')) and not bool_or(has_function_privilege('authenticated', f, 'EXECUTE')), 'only the backend decides and refunds')
from unnest(array['public.decide_claim(uuid, boolean, text, uuid)', 'public.list_pending_refunds()', 'public.list_refunds_needing_support()', 'public.notify_unanswered_refunds()', 'public.start_refund(uuid)',
                  'public.record_refund_result(uuid, text, text, text, text)', 'public.record_refund_event(text, text, text)']) f;
select * from finish();
rollback;
