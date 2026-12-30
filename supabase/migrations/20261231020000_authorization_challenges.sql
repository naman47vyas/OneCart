-- Bank challenges (3DS). The customer's app finishes a challenge, not our server,
-- so Stripe's event about it may not carry our idempotency key.

-- For a payment_failed event without our key. An attempt keeps its key until it
-- has a result, so a payment has at most one open attempt. Returns false if none
-- is open.
create function public.record_open_authorization_failed(
  p_stripe_payment_intent_id text,
  p_stripe_error_code        text,
  p_decline_reason           text
) returns boolean
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_payment_id uuid;
  v_key        text;
begin
  -- Lock the order first, like every other payment function.
  select p.id into v_payment_id
  from public.orders o
  join public.payments p on p.order_id = o.id
  where p.stripe_payment_intent_id = p_stripe_payment_intent_id
  for update of o;
  if not found then
    raise exception 'unknown PaymentIntent';
  end if;

  select a.idempotency_key into v_key
  from public.payment_attempts a
  where a.payment_id = v_payment_id and a.action = 'authorize' and a.event_type = 'started'
    and not exists (select 1 from public.payment_attempts r
                    where r.idempotency_key = a.idempotency_key
                      and r.event_type in ('succeeded', 'failed'));
  if not found then
    return false;
  end if;

  return public.record_authorization_failed(v_key, p_stripe_error_code, p_decline_reason);
end;
$$;

-- The customer left a challenge unfinished and submitted another card. Closes the
-- attempt, so start_authorization hands out the next key. Not a decline: the
-- customer sees no decline reason and no payment_failed event.
-- Call only when Stripe says the PaymentIntent is requires_action. An attempt
-- whose outcome is unknown must keep its key.
-- Takes the key, not the order, so two submissions at once cannot close the newer
-- attempt. Returns false if the attempt already has a result.
create function public.abandon_authorization(p_idempotency_key text) returns boolean
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_attempt public.payment_attempts;
begin
  select * into v_attempt from public.payment_attempts a
  where a.idempotency_key = p_idempotency_key
    and a.action = 'authorize' and a.event_type = 'started';
  if not found then
    raise exception 'unknown authorization attempt';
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

  -- challenge_abandoned is our own code, not one of Stripe's.
  insert into public.payment_attempts (payment_id, action, event_type, amount_cents,
                                       stripe_error_code, idempotency_key)
  values (v_attempt.payment_id, 'authorize', 'failed', v_attempt.amount_cents,
          'challenge_abandoned', p_idempotency_key);
  return true;
end;
$$;

revoke execute on function
  public.record_open_authorization_failed(text, text, text),
  public.abandon_authorization(text)
from public, anon, authenticated;

grant execute on function
  public.record_open_authorization_failed(text, text, text),
  public.abandon_authorization(text)
to service_role;
