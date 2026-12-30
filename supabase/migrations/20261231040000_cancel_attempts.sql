-- Releasing a hold goes through payment_attempts like every other Stripe call, so
-- the webhook and the release sweep always agree on the key.

-- Call before asking Stripe to cancel. Same counting as start_authorization: an
-- attempt keeps its key until it has a result, then the next one is started
-- rows + 1. Returns null if the payment is already canceled.
create function public.start_cancellation(p_stripe_payment_intent_id text) returns text
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_order_id uuid;
  v_payment  public.payments;
  v_key      text;
begin
  -- Lock the order first, like every other payment function.
  select o.id into v_order_id
  from public.orders o
  join public.payments p on p.order_id = o.id
  where p.stripe_payment_intent_id = p_stripe_payment_intent_id
  for update of o;
  if not found then
    raise exception 'unknown PaymentIntent';
  end if;
  select * into strict v_payment from public.payments p where p.order_id = v_order_id for update;

  if v_payment.status = 'canceled' then
    return null;
  end if;
  if v_payment.captured_cents > 0 then
    raise exception 'a captured payment cannot be canceled';
  end if;

  select a.idempotency_key into v_key
  from public.payment_attempts a
  where a.payment_id = v_payment.id and a.action = 'cancel' and a.event_type = 'started'
    and not exists (select 1 from public.payment_attempts r
                    where r.idempotency_key = a.idempotency_key
                      and r.event_type in ('succeeded', 'failed'));

  if v_key is null then
    select 'order-' || v_order_id || '-cancel-' || (count(*) + 1) into v_key
    from public.payment_attempts a
    where a.payment_id = v_payment.id and a.action = 'cancel' and a.event_type = 'started';

    insert into public.payment_attempts (payment_id, action, event_type, amount_cents, idempotency_key)
    values (v_payment.id, 'cancel', 'started', v_payment.authorized_cents, v_key);
  end if;
  return v_key;
end;
$$;

-- Stripe answered with an error, which it would replay for this key. Closes the
-- attempt, so the next one gets a new key. Do not call it when Stripe gave no
-- answer. Returns false if the attempt already has a result.
create function public.record_cancellation_failed(
  p_idempotency_key   text,
  p_stripe_error_code text
) returns boolean
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_attempt public.payment_attempts;
begin
  select * into v_attempt from public.payment_attempts a
  where a.idempotency_key = p_idempotency_key
    and a.action = 'cancel' and a.event_type = 'started';
  if not found then
    raise exception 'unknown cancellation attempt';
  end if;

  perform 1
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
  values (v_attempt.payment_id, 'cancel', 'failed', v_attempt.amount_cents,
          p_stripe_error_code, p_idempotency_key);
  return true;
end;
$$;

-- As before, and now also closes the open cancel attempt, if there is one. There
-- is none when Stripe cancelled by itself, for example an expired hold.
create or replace function public.record_payment_canceled(p_stripe_payment_intent_id text)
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

  insert into public.payment_attempts (payment_id, action, event_type, amount_cents, idempotency_key)
  select a.payment_id, 'cancel', 'succeeded', a.amount_cents, a.idempotency_key
  from public.payment_attempts a
  where a.payment_id = v_payment.id and a.action = 'cancel' and a.event_type = 'started'
    and not exists (select 1 from public.payment_attempts r
                    where r.idempotency_key = a.idempotency_key
                      and r.event_type in ('succeeded', 'failed'));
  return true;
end;
$$;

revoke execute on function
  public.start_cancellation(text),
  public.record_cancellation_failed(text, text)
from public, anon, authenticated;

grant execute on function
  public.start_cancellation(text),
  public.record_cancellation_failed(text, text)
to service_role;
