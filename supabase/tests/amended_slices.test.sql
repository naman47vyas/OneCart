-- Everything runs in one transaction and is rolled back, so now() never moves.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path = public, extensions;
select plan(65);

-- a, b: customers. 1, 2: members of shops A and B.
create function pg_temp.u(c text) returns uuid language sql as $$ select ('00000000-0000-0000-0000-00000000000' || c)::uuid $$;
create function pg_temp.p(n int) returns uuid language sql as $$ select ('20000000-0000-0000-0000-00000000000' || n)::uuid $$;
insert into auth.users (id, email) select pg_temp.u(c), c || '@test.local' from unnest(array['a','b','1','2']) c;
insert into customers (user_id, display_name) values (pg_temp.u('a'), 'A'), (pg_temp.u('b'), 'B');
insert into shops (id, name, pickup_address)
select ('10000000-0000-0000-0000-00000000000' || n)::uuid, 'Shop ' || chr(64 + n), 'x' from generate_series(1, 2) n;
insert into shop_members (shop_id, user_id)
select ('10000000-0000-0000-0000-00000000000' || n)::uuid, pg_temp.u(n::text) from generate_series(1, 2) n;
insert into products (id, shop_id, name, price_cents)
select pg_temp.p(n), ('10000000-0000-0000-0000-00000000000' || shop)::uuid, name, cents
from (values (1, 1, 'Milk', 250), (2, 1, 'Bread', 300), (3, 1, 'Oat Milk', 175), (4, 2, 'Soap', 200), (5, 1, 'Caviar', 9900),
             (6, 1, 'Goat Milk', 250), (7, 1, 'Sample', 0)) v (n, shop, name, cents);

-- Shop A: 2 Milk ($5) and 1 Bread ($3), or only the Milk. Shop B, if asked: 1 Soap ($2).
create temp table t (name text primary key, id uuid) on commit drop;
create function pg_temp.place(p_name text, p_products int[]) returns void language plpgsql as $$
declare v_id uuid;
begin
  perform set_config('request.jwt.claims', json_build_object('sub', pg_temp.u('a'))::text, true);
  v_id := public.place_order(p_name, 'home', 1, 1, (select jsonb_agg(jsonb_build_object(
    'product_id', pg_temp.p(n), 'quantity', case n when 1 then 2 else 1 end)) from unnest(p_products) n));
  insert into t values (p_name, v_id);
  perform public.save_payment_intent(a.payment_id, 'pi_test_' || p_name) from public.start_authorization(v_id, pg_temp.u('a')) a;
  perform public.record_authorization_succeeded('pi_test_' || p_name, public.order_total_cents(v_id), now() + interval '7 days');
end $$;
create function pg_temp.o(p_name text) returns uuid language sql as $$ select id from t where name = p_name $$;
create function pg_temp.slice(p_name text, n int) returns uuid language sql as $$
  select id from public.order_slices where order_id = pg_temp.o(p_name) and shop_id = ('10000000-0000-0000-0000-00000000000' || n)::uuid $$;
create function pg_temp.item(p_name text, n int) returns uuid language sql as $$
  select i.id from public.order_items i join public.order_slices s on s.id = i.slice_id where s.order_id = pg_temp.o(p_name) and i.product_id = pg_temp.p(n) $$;
create function pg_temp.partial(p_name text, n int, q int) returns jsonb language sql as $$
  select jsonb_build_object('order_item_id', pg_temp.item(p_name, n), 'accepted_quantity', q) $$;
create function pg_temp.swap(p_name text, n int, r int, q int) returns jsonb language sql as $$
  select jsonb_build_object('order_item_id', pg_temp.item(p_name, n), 'replacement_product_id', pg_temp.p(r), 'replacement_quantity', q) $$;
create function pg_temp.amend(p_name text, variadic p_changes jsonb[]) returns text language plpgsql as $$
declare v_slice uuid := pg_temp.slice(p_name, 1); v_result text;
begin
  perform set_config('request.jwt.claims', json_build_object('sub', pg_temp.u('1'))::text, true);
  set local role authenticated;
  v_result := public.amend_slice(v_slice, to_jsonb(p_changes));
  reset role;
  return v_result;
end $$;
create function pg_temp.respond(p_name text, n int, p_accept boolean) returns text language plpgsql as $$
begin
  perform set_config('request.jwt.claims', json_build_object('sub', pg_temp.u(n::text))::text, true);
  return public.respond_to_slice(pg_temp.slice(p_name, n), p_accept);
end $$;
create function pg_temp.answer(p_name text, p_confirm boolean, p_as text default 'a') returns text language plpgsql as $$
declare v_order uuid := pg_temp.o(p_name); v_result text;
begin
  perform set_config('request.jwt.claims', json_build_object('sub', pg_temp.u(p_as))::text, true);
  set local role authenticated;
  v_result := public.answer_confirmation(v_order, p_confirm);
  reset role;
  return v_result;
end $$;
create function pg_temp.message(p_name text, p_type text) returns text language sql as $$
  select string_agg(message_snapshot, ' | ' order by id) from public.notifications where order_id = pg_temp.o(p_name) and event_type = p_type $$;
-- "<order>:<slices by shop>:<driver search started>"
create function pg_temp.state(p_name text) returns text language sql as $$
  select o.status || ':' || (select string_agg(s.status, ',' order by s.shop_id) from public.order_slices s where s.order_id = o.id)
         || ':' || (o.driver_deadline is not null) from public.orders o where o.id = pg_temp.o(p_name) $$;
create function pg_temp.accepted(p_name text) returns text language sql as $$
  select string_agg(i.product_name_snapshot || ' ' || coalesce(i.accepted_quantity::text, '?'), ',' order by i.product_id)
  from public.order_items i join public.order_slices s on s.id = i.slice_id where s.order_id = pg_temp.o(p_name) $$;
create function pg_temp.reason(p_name text) returns text language sql as $$
  select string_agg(details_snapshot->>'reason', ',') from public.order_events where order_id = pg_temp.o(p_name) and event_type = 'order_cancelled' $$;

-- Partial accept, confirmed. Shop B answers last.
select pg_temp.place('confirmed', array[1, 2, 4]);
select is(pg_temp.amend('confirmed', pg_temp.partial('confirmed', 1, 1)), 'awaiting_customer_confirmation', 'shop A has 1 of the 2 Milk');
select is(pg_temp.message('confirmed', 'item_partially_accepted'),
  'Shop A can supply 1 of the 2 Milk you ordered. You will not be charged the $2.50 for the part they cannot supply.', 'the agreed partial message');
select is(pg_temp.message('confirmed', 'confirmation_requested'), null, 'no question while shop B has not answered');
select throws_ok($$select pg_temp.answer('confirmed', true)$$, 'P0001', 'this order is not awaiting a confirmation', 'and nothing to answer');
select pg_temp.respond('confirmed', 2, true);
select is(pg_temp.message('confirmed', 'confirmation_requested'),
  'Some items in your order changed. Please confirm within 30 minutes. If you confirm, your order total will be $7.50. If you decline or do not answer, the changed items will be left out and your order total will be $5. You are only charged for items that are handed over to the driver.',
  'the agreed question, with both totals');
select is(pg_temp.state('confirmed'), 'open:awaiting_customer_confirmation,accepted:false', 'no driver search yet');
select results_eq($$select c.response_deadline - now(), x.original_value_cents, x.amended_value_cents from customer_confirmations c
  join customer_confirmation_slices x on x.confirmation_id = c.id where c.order_id = pg_temp.o('confirmed')$$,
  $$values (interval '30 minutes', 800, 550)$$, 'only the changed slice is part of it');
select throws_ok($$select pg_temp.answer('confirmed', true, 'b')$$, '42501', 'order not found', 'another customer cannot answer');
select throws_ok($$select pg_temp.answer('confirmed', null)$$, 'P0001', 'say whether the changes are confirmed', 'null is not an answer');
select is(pg_temp.answer('confirmed', true), 'confirmed', 'the customer confirms');
select is(pg_temp.message('confirmed', 'confirmation_confirmed'),
  'You confirmed the changes. Your order total is now $7.50. You are only charged for items that are handed over to the driver.', 'the agreed answer');
select is(pg_temp.state('confirmed'), 'open:accepted,accepted:true', 'the driver search starts now');
select is(pg_temp.accepted('confirmed'), 'Milk 1,Bread 1,Soap 1', 'what is still coming');
select throws_ok($$select pg_temp.answer('confirmed', false)$$, 'P0001', 'this order is not awaiting a confirmation', 'one answer only');

-- Substitution, declined: the Bread stays
select pg_temp.place('declined', array[1, 2]);
select pg_temp.amend('declined', pg_temp.swap('declined', 1, 3, 1));
select is(pg_temp.message('declined', 'item_substitution_offered'),
  'Shop A is out of Milk and offers Oat Milk instead, 1 for $1.75, replacing your $5 Milk.', 'the agreed substitution message');
select matches(pg_temp.message('declined', 'confirmation_requested'), 'total will be \$4\.75\. .* total will be \$3\. ', 'a one-shop order is asked at once');
select is(pg_temp.answer('declined', false), 'declined', 'the customer declines');
select is(pg_temp.message('declined', 'confirmation_declined'),
  'You declined the changes. The changed items will be left out and your order total is now $3. The rest of your order is not affected.', 'the agreed answer');
select is(pg_temp.state('declined'), 'open:accepted:true', 'the slice goes on with its unchanged items');
select is(pg_temp.accepted('declined'), 'Milk 0,Bread 1', 'only the changed item is left out');

-- Substitution, confirmed
select pg_temp.place('swapped', array[1, 2]);
select pg_temp.amend('swapped', pg_temp.swap('swapped', 1, 3, 2), pg_temp.partial('swapped', 2, 0));
select pg_temp.answer('swapped', true);
select matches(pg_temp.message('swapped', 'confirmation_confirmed'), 'total is now \$3\.50\. ', 'a slice of only a replacement is worth its price');
select is(pg_temp.state('swapped'), 'open:accepted:true', 'and is delivered');
select results_eq($$select event_type, actor_user_id from order_events where order_id = pg_temp.o('swapped') and slice_id is not null$$,
  $$values ('slice_substitution_offered', pg_temp.u('1'))$$, 'one response, although two items changed');

-- A partly supplied item drops as a whole
select pg_temp.place('silent', array[1, 2]);
select pg_temp.amend('silent', pg_temp.partial('silent', 1, 1));
select is_empty('select * from expire_confirmations()', 'nobody times out early');
update customer_confirmations set response_deadline = now() where order_id = pg_temp.o('silent');
select throws_ok($$select pg_temp.answer('silent', true)$$, 'P0001', 'this order is not awaiting a confirmation', 'at the deadline it is too late');
select results_eq('select * from expire_confirmations()', $$select pg_temp.o('silent')$$, 'and the job ends it');
select is_empty('select * from expire_confirmations()', 'once');
select is(pg_temp.message('silent', 'confirmation_timed_out'),
  'You did not confirm the changes within 30 minutes. The changed items will be left out and your order total is now $3.', 'the agreed message');
select is(pg_temp.accepted('silent') || ' ' || pg_temp.state('silent'), 'Milk 0,Bread 1 open:accepted:true', 'the Milk is gone, the Bread stays');
select results_eq($$select status, responded_at from customer_confirmations where order_id = pg_temp.o('silent')$$,
  $$values ('timed_out', null::timestamptz)$$, 'silence is not a response');

-- Nothing left: cancelled, with one message
select pg_temp.place('nothing', array[1, 4]);
select pg_temp.respond('nothing', 2, false);
select pg_temp.amend('nothing', pg_temp.partial('nothing', 1, 1));
select pg_temp.answer('nothing', false);
select is(pg_temp.state('nothing') || ' ' || pg_temp.reason('nothing'), 'cancelled:cancelled,rejected:false customer_declined', 'declining the last items cancels the order');
select is(pg_temp.message('nothing', 'customer_declined'),
  'You declined the changes. Nothing remains to deliver, so your order is cancelled. You will not be charged.', 'the agreed message');
select is(pg_temp.message('nothing', 'confirmation_declined'), null, 'and no second one');
select is((select count(*)::int from order_events where order_id = pg_temp.o('nothing') and event_type = 'slice_cancelled'), 1, 'the slice has its event');
select ok(exists (select 1 from list_unreleased_holds() where stripe_payment_intent_id = 'pi_test_nothing'), 'the sweep will release the hold');
select pg_temp.place('ignored', array[1]);
select pg_temp.amend('ignored', pg_temp.swap('ignored', 1, 3, 1));
update customer_confirmations set response_deadline = now() where order_id = pg_temp.o('ignored');
select expire_confirmations();
select is(pg_temp.state('ignored') || ' ' || pg_temp.reason('ignored'), 'cancelled:cancelled:false confirmation_timed_out', 'so does silence, with its own reason');
select is(pg_temp.message('ignored', 'confirmation_timed_out'),
  'You did not confirm the changes within 30 minutes. Nothing remains to deliver, so your order is cancelled. You will not be charged.', 'and its own message');

-- One slice gone, another shop's stays
select pg_temp.place('other', array[1, 4]);
select pg_temp.amend('other', pg_temp.partial('other', 1, 1));
select pg_temp.respond('other', 2, true);
select pg_temp.answer('other', false);
select is(pg_temp.state('other'), 'open:cancelled,accepted:true', 'a cancelled slice does not cancel another shop''s');

-- The last shop times out: the question comes from the job
select pg_temp.place('late', array[1, 4]);
select pg_temp.amend('late', pg_temp.partial('late', 1, 1));
update order_slices set response_deadline = now() where id = pg_temp.slice('late', 2);
select expire_slice_responses();
select is(pg_temp.message('late', 'confirmation_requested'),
  'Some items in your order changed. Please confirm within 30 minutes. If you confirm, your order total will be $2.50. If you decline or do not answer, the changed items will be left out and you will not be charged. You are only charged for items that are handed over to the driver.',
  'a silent shop does not hold up the question, and with nothing else left a decline costs nothing');

-- Items that are missing without a replacement: nothing to ask
select pg_temp.place('missing', array[1, 2, 4]);
select is(pg_temp.amend('missing', pg_temp.partial('missing', 1, 0)), 'accepted', 'a missing item needs no answer');
select is((select count(*)::int from notifications where order_id = pg_temp.o('missing')), 0, 'no message until the total is known');
select pg_temp.respond('missing', 2, true);
select results_eq($$select message_snapshot from notifications where order_id = pg_temp.o('missing')$$,
  array['Shop A is out of the 2 Milk you ordered. It will be left out and your order total is now $5.'], 'the agreed message, and only that one');
select is(pg_temp.accepted('missing') || ' ' || pg_temp.state('missing'), 'Milk 0,Bread 1,Soap 1 open:accepted,accepted:true', 'the driver search starts at once');
select is((select count(*)::int from customer_confirmations where order_id = pg_temp.o('missing')), 0, 'there is no confirmation');
select throws_ok($$select pg_temp.answer('missing', false)$$, 'P0001', 'this order is not awaiting a confirmation', 'so nothing to answer');
select is((select count(*)::int from order_events where order_id = pg_temp.o('missing') and event_type = 'slice_partially_accepted'), 1, 'the shop''s answer is on record');
select pg_temp.place('two missing', array[1, 2, 6]);
select pg_temp.amend('two missing', pg_temp.partial('two missing', 1, 0), pg_temp.partial('two missing', 6, 0));
select is((select array_agg(message_snapshot order by message_snapshot) from notifications where order_id = pg_temp.o('two missing')),
  array['Shop A is out of the 1 Goat Milk you ordered. It will be left out and your order total is now $3.',
        'Shop A is out of the 2 Milk you ordered. It will be left out and your order total is now $3.'], 'one message per missing item, with the same total');

-- One item missing, another in part: the question is only about the second
select pg_temp.place('mixed', array[1, 2, 6]);
select is(pg_temp.amend('mixed', pg_temp.partial('mixed', 1, 1), pg_temp.partial('mixed', 6, 0)), 'awaiting_customer_confirmation', 'a partial quantity does need an answer');
select is(pg_temp.message('mixed', 'item_left_out'), 'Shop A is out of the 1 Goat Milk you ordered. It will be left out and your order total is now $5.50.', 'the missing item has its own message');
select matches(pg_temp.message('mixed', 'item_partially_accepted'), '^Shop A can supply 1 of the 2 Milk [^|]*$', 'and is not reported as 0 of 1');
select matches(pg_temp.message('mixed', 'confirmation_requested'), 'total will be \$5\.50\. .* total will be \$3\. ', 'the question starts from the same total');
select pg_temp.answer('mixed', false);
select is((select count(*)::int from notifications where order_id = pg_temp.o('mixed') and event_type = 'item_left_out'), 1, 'declining does not report the Milk as missing');

-- A replacement at the same price is not "either way": a decline drops the line
select pg_temp.place('same price', array[1, 2]);
select pg_temp.amend('same price', pg_temp.swap('same price', 1, 6, 2));
select matches(pg_temp.message('same price', 'confirmation_requested'), 'If you confirm, your order total will be \$8\. .* your order total will be \$3\. ', 'both totals differ');
select pg_temp.answer('same price', false);
select matches(pg_temp.message('same price', 'confirmation_declined'), 'total is now \$3\. ', 'and the lower one is what a decline costs');
select pg_temp.place('free', array[1, 2]);
select pg_temp.amend('free', pg_temp.swap('free', 1, 7, 1));
select matches(pg_temp.message('free', 'confirmation_requested'), '^Some items in your order changed\. .* total will be \$3\. .* total will be \$3\. ', 'a free replacement is still a question');

-- Refusals
select pg_temp.place('bad', array[1, 2, 4]);
select throws_ok($$select pg_temp.amend('bad', pg_temp.partial('bad', 1, 2))$$, 'P0001', 'a changed item needs a quantity below the one ordered', 'the full quantity is no change');
select throws_ok($$select pg_temp.amend('bad', pg_temp.partial('bad', 1, 1), pg_temp.partial('bad', 1, 0))$$, 'P0001', 'an item can only be changed once', 'one change per item');
select throws_ok($$select pg_temp.amend('bad', pg_temp.partial('bad', 4, 0))$$, 'P0001', 'every change needs an item of this slice', 'not another shop''s item');
select throws_ok($$select pg_temp.amend('bad', pg_temp.partial('bad', 1, 0), pg_temp.partial('bad', 2, 0))$$, 'P0001', 'nothing is left of this slice; reject it instead', 'an empty slice is a rejection');
select throws_ok($$select pg_temp.amend('bad', pg_temp.swap('bad', 1, 4, 1))$$, 'P0001', 'a replacement must be another product of the same shop', 'not another shop''s product');
select throws_ok($$select pg_temp.amend('bad', pg_temp.swap('bad', 1, 5, 1), pg_temp.partial('bad', 2, 0))$$, 'P0001', 'a replacement cannot cost more than the item it replaces', 'even if the slice gets cheaper');
select throws_ok($$select pg_temp.amend('bad', pg_temp.swap('bad', 1, 3, 1) || '{"accepted_quantity": 1}')$$, 'P0001', 'an item is either supplied in part or replaced, not both', 'not both');
select is(pg_temp.accepted('bad') || ' ' || pg_temp.state('bad'), 'Milk ?,Bread ?,Soap ? open:pending,pending:false', 'a refused change leaves nothing behind');
select throws_ok($$select amend_slice(pg_temp.slice('bad', 2), jsonb_build_array(pg_temp.partial('bad', 4, 0)))$$, '42501', 'slice not found', 'a shop cannot change another shop''s slice');

select ok(has_function_privilege('service_role', 'public.expire_confirmations()', 'EXECUTE')
  and not has_function_privilege('authenticated', 'public.expire_confirmations()', 'EXECUTE')
  and not bool_or(has_function_privilege(r, f, 'EXECUTE')), 'the job is for the backend, the helpers for nobody')
from unnest(array['authenticated', 'service_role']) r,
     unnest(array['public.settle_slice_responses(uuid, text)', 'public.resolve_confirmation(uuid, text, uuid)', 'public.amended_total_cents(uuid, boolean)']) f;

select * from finish();
rollback;
