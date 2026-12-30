-- Payment authorization. These functions are for the backend (service_role) only:
-- they record what Stripe said, so no client login may call them.
-- Stripe itself is never called inside a transaction.

-- Stripe's customer-facing message for the last decline. The raw code stays in
-- payment_attempts, which clients cannot read.
alter table public.payments add column decline_reason text;
grant select (decline_reason) on public.payments to authenticated;

create function public.order_total_cents(p_order_id uuid) returns integer
language sql
stable
security definer
set search_path = ''
as $$
  select coalesce(sum(i.quantity * i.unit_price_cents), 0)::integer
  from public.order_items i
  join public.order_slices s on s.id = i.slice_id
  where s.order_id = p_order_id;
$$;

-- Call before asking Stripe for the hold. p_customer_id is the user ID from the
-- verified login token. Until an attempt has a definite result it keeps its key,
-- so an unknown outcome is retried with the same one.
create function public.start_authorization(p_order_id uuid, p_customer_id uuid)
returns table (payment_id uuid, amount_cents integer, idempotency_key text,
               stripe_payment_intent_id text)
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_order   public.orders;
  v_payment public.payments;
  v_key     text;
  v_total   integer;
begin
  select * into v_order from public.orders o
  where o.id = p_order_id and o.customer_id = p_customer_id
  for update;
  if not found then
    raise exception 'order not found' using errcode = '42501';
  end if;
  if v_order.status <> 'awaiting_payment' or v_order.payment_deadline <= now() then
    raise exception 'this order is not awaiting payment';
  end if;

  select * into strict v_payment from public.payments p where p.order_id = p_order_id;
  v_total := public.order_total_cents(p_order_id);

  select a.idempotency_key into v_key
  from public.payment_attempts a
  where a.payment_id = v_payment.id and a.action = 'authorize' and a.event_type = 'started'
    and not exists (select 1 from public.payment_attempts r
                    where r.idempotency_key = a.idempotency_key
                      and r.event_type in ('succeeded', 'failed'));

  if v_key is null then
    select 'order-' || p_order_id || '-authorize-' || (count(*) + 1) into v_key
    from public.payment_attempts a
    where a.payment_id = v_payment.id and a.action = 'authorize' and a.event_type = 'started';

    insert into public.payment_attempts (payment_id, action, event_type, amount_cents, idempotency_key)
    values (v_payment.id, 'authorize', 'started', v_total, v_key);
  end if;

  return query select v_payment.id, v_total, v_key, v_payment.stripe_payment_intent_id;
end;
$$;

-- One PaymentIntent per order, for good.
create function public.save_payment_intent(p_payment_id uuid, p_stripe_payment_intent_id text)
returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
  update public.payments p
  set stripe_payment_intent_id = p_stripe_payment_intent_id
  where p.id = p_payment_id
    and (p.stripe_payment_intent_id is null
         or p.stripe_payment_intent_id = p_stripe_payment_intent_id);
  if not found then
    raise exception 'payment not found, or it already has another PaymentIntent';
  end if;
end;
$$;

-- The hold is in place. Safe to call twice: once from Stripe's reply, once from
-- the webhook. Returns:
--   opened            the order is now visible to its shops
--   already_recorded  nothing to do
--   cancel_hold       the order was cancelled or its payment deadline has passed;
--                     release the hold at Stripe
create function public.record_authorization_succeeded(
  p_stripe_payment_intent_id text,
  p_authorized_cents         integer,
  p_capture_deadline         timestamptz
) returns text
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_order   public.orders;
  v_payment public.payments;
begin
  -- Always lock the order first, so this and the timeout job cannot both win.
  select o.* into v_order
  from public.orders o
  join public.payments p on p.order_id = o.id
  where p.stripe_payment_intent_id = p_stripe_payment_intent_id
  for update of o;
  if not found then
    raise exception 'unknown PaymentIntent';
  end if;
  select * into strict v_payment from public.payments p where p.order_id = v_order.id for update;

  if v_payment.status = 'canceled' then
    return 'already_recorded';
  end if;
  if v_payment.authorized_cents > 0 then
    -- Still awaiting_payment with a hold means it arrived after the deadline.
    return case when v_order.status in ('cancelled', 'awaiting_payment')
                then 'cancel_hold' else 'already_recorded' end;
  end if;
  if p_authorized_cents is distinct from public.order_total_cents(v_order.id) then
    raise exception 'authorized amount does not match the order total';
  end if;

  update public.payments
  set status = 'requires_capture', authorized_cents = p_authorized_cents,
      capture_deadline = p_capture_deadline, decline_reason = null
  where id = v_payment.id;

  insert into public.payment_attempts (payment_id, action, event_type, amount_cents, idempotency_key)
  select a.payment_id, 'authorize', 'succeeded', p_authorized_cents, a.idempotency_key
  from public.payment_attempts a
  where a.payment_id = v_payment.id and a.action = 'authorize' and a.event_type = 'started'
    and not exists (select 1 from public.payment_attempts r
                    where r.idempotency_key = a.idempotency_key
                      and r.event_type in ('succeeded', 'failed'));

  insert into public.order_events (order_id, event_type) values (v_order.id, 'payment_authorized');

  -- Past the deadline the order never opens, even if the timeout job has not
  -- cancelled it yet.
  if v_order.status = 'cancelled' or v_order.payment_deadline <= now() then
    return 'cancel_hold';
  end if;

  update public.orders set status = 'open' where id = v_order.id;
  -- This is what makes the slices visible to shops. Same transaction as the hold.
  update public.order_slices set response_deadline = now() + interval '15 minutes'
  where order_id = v_order.id;
  return 'opened';
end;
$$;

-- A definite decline. Looked up by key, so a late webhook about an earlier card
-- cannot fail the attempt with the next one. Returns false if already recorded.
create function public.record_authorization_failed(
  p_idempotency_key   text,
  p_stripe_error_code text,
  p_decline_reason    text
) returns boolean
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_attempt  public.payment_attempts;
  v_order_id uuid;
begin
  select * into v_attempt from public.payment_attempts a
  where a.idempotency_key = p_idempotency_key
    and a.action = 'authorize' and a.event_type = 'started';
  if not found then
    raise exception 'unknown authorization attempt';
  end if;

  select o.id into strict v_order_id
  from public.orders o
  join public.payments p on p.order_id = o.id
  where p.id = v_attempt.payment_id
  for update of o;

  if exists (select 1 from public.payment_attempts r
             where r.idempotency_key = p_idempotency_key
               and r.event_type in ('succeeded', 'failed')) then
    return false;
  end if;

  insert into public.payment_attempts (payment_id, action, event_type, amount_cents,
                                       stripe_error_code, idempotency_key)
  values (v_attempt.payment_id, 'authorize', 'failed', v_attempt.amount_cents,
          p_stripe_error_code, p_idempotency_key);
  update public.payments set decline_reason = p_decline_reason where id = v_attempt.payment_id;
  insert into public.order_events (order_id, event_type) values (v_order_id, 'payment_failed');
  return true;
end;
$$;

-- The PaymentIntent is cancelled and any hold is released. Called after our own
-- cancel call and from the webhook. Returns false if already recorded.
create function public.record_payment_canceled(p_stripe_payment_intent_id text)
returns boolean
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_payment public.payments;
begin
  -- Same lock order as the other payment functions: order, then payment.
  perform 1
  from public.orders o
  join public.payments p on p.order_id = o.id
  where p.stripe_payment_intent_id = p_stripe_payment_intent_id
  for update of o;
  if not found then
    raise exception 'unknown PaymentIntent';
  end if;
  select * into strict v_payment from public.payments p
  where p.stripe_payment_intent_id = p_stripe_payment_intent_id
  for update;

  if v_payment.status = 'canceled' then
    return false;
  end if;
  if v_payment.captured_cents > 0 then
    raise exception 'a captured payment cannot be canceled';
  end if;

  update public.payments set status = 'canceled' where id = v_payment.id;
  return true;
end;
$$;

-- Timeout job. Cancels every order still unpaid at its deadline and returns the
-- PaymentIntents to cancel at Stripe.
create function public.expire_unpaid_orders()
returns table (order_id uuid, stripe_payment_intent_id text)
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_order public.orders;
begin
  for v_order in
    select * from public.orders o
    where o.status = 'awaiting_payment' and o.payment_deadline <= now()
    for update skip locked
  loop
    update public.orders set status = 'cancelled' where id = v_order.id;
    update public.order_slices s set status = 'cancelled' where s.order_id = v_order.id;
    insert into public.order_events (order_id, event_type, details_snapshot)
    values (v_order.id, 'order_cancelled', '{"reason": "payment_timed_out"}');
    insert into public.notifications (customer_id, order_id, event_type, message_snapshot, idempotency_key)
    values (v_order.customer_id, v_order.id, 'payment_timed_out',
            'Your order was cancelled because payment was not completed within 30 minutes. You have not been charged. Start a new order whenever you are ready.',
            'order-' || v_order.id || '-payment-timeout')
    on conflict (idempotency_key) do nothing;

    return query select p.order_id, p.stripe_payment_intent_id
                 from public.payments p where p.order_id = v_order.id;
  end loop;
end;
$$;

revoke execute on function
  public.order_total_cents(uuid),
  public.start_authorization(uuid, uuid),
  public.save_payment_intent(uuid, text),
  public.record_authorization_succeeded(text, integer, timestamptz),
  public.record_authorization_failed(text, text, text),
  public.record_payment_canceled(text),
  public.expire_unpaid_orders()
from public, anon, authenticated;

grant execute on function
  public.start_authorization(uuid, uuid),
  public.save_payment_intent(uuid, text),
  public.record_authorization_succeeded(text, integer, timestamptz),
  public.record_authorization_failed(text, text, text),
  public.record_payment_canceled(text),
  public.expire_unpaid_orders()
to service_role;
