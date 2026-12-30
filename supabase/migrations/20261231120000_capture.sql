-- Taking the money: once per order, after every slice is settled, for what was handed
-- over and not lost. The functions here are for the backend only.

-- Read from the ledger, so the customer pays exactly what the shops are owed for goods
-- that are still on their way or delivered.
create function public.capture_amount_cents(p_order_id uuid) returns integer
language sql
stable
security definer
set search_path = ''
as $$
  select coalesce(-sum(l.amount_cents), 0)::integer
  from public.ledger_entries l
  join public.order_slices s on s.id = l.slice_id
  where s.order_id = p_order_id and s.status = 'handed_over' and l.account = 'shop_payable';
$$;

create function public.open_capture_key(p_payment_id uuid) returns text
language sql
stable
security definer
set search_path = ''
as $$
  select a.idempotency_key
  from public.payment_attempts a
  where a.payment_id = p_payment_id and a.action = 'capture' and a.event_type = 'started'
    and not exists (select 1 from public.payment_attempts r
                    where r.idempotency_key = a.idempotency_key
                      and r.event_type in ('succeeded', 'failed'));
$$;

-- What the capture job has to look at. still_due is false when the order ended while a
-- capture was under way: its result still has to be found out.
-- Delivered orders are included: delivery goes ahead while a capture is retried.
create function public.orders_awaiting_capture()
returns table (order_id uuid, stripe_payment_intent_id text, capture_deadline timestamptz,
               payment_status text, still_due boolean)
language sql
stable
security definer
set search_path = ''
as $$
  select o.id, p.stripe_payment_intent_id, p.capture_deadline, p.status, d.still_due
  from public.orders o
  join public.payments p on p.order_id = o.id
  cross join lateral (select o.status in ('out_for_delivery', 'delivered')
                             and public.capture_amount_cents(o.id) > 0 as still_due) d
  where p.captured_cents = 0 and p.stripe_payment_intent_id is not null
    and ((d.still_due and p.status = 'requires_capture')
         or (p.status = 'requires_capture' and public.open_capture_key(p.id) is not null)
         -- The hold is gone and the loss is not booked yet.
         or (d.still_due and p.status = 'canceled'
             and not exists (select 1 from public.ledger_entries l
                             where l.idempotency_key = 'order-' || o.id || '-hold-expired')))
  order by o.created_at, o.id;
$$;

-- Call before asking Stripe. Same counting as start_authorization. An open attempt is
-- handed out again with its own amount, also if the order has ended since.
create function public.start_capture(p_order_id uuid)
returns table (capture_key text, amount_cents integer, stripe_payment_intent_id text)
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_order   public.orders;
  v_payment public.payments;
  v_key     text;
  v_amount  integer;
begin
  select * into v_order from public.orders o where o.id = p_order_id for update;
  if not found then
    raise exception 'unknown order';
  end if;
  select * into strict v_payment from public.payments p where p.order_id = p_order_id for update;
  if v_payment.status <> 'requires_capture' then
    raise exception 'this payment cannot be captured, it is %', v_payment.status;
  end if;

  v_key := public.open_capture_key(v_payment.id);
  if v_key is not null then
    return query select v_key, a.amount_cents, v_payment.stripe_payment_intent_id
                 from public.payment_attempts a
                 where a.idempotency_key = v_key and a.event_type = 'started';
    return;
  end if;

  if v_order.status not in ('out_for_delivery', 'delivered') then
    raise exception 'this order is not ready for capture';
  end if;
  v_amount := public.capture_amount_cents(p_order_id);
  if v_amount = 0 then
    raise exception 'capture amount is zero';
  end if;
  select 'order-' || p_order_id || '-capture-' || (count(*) + 1) into v_key
  from public.payment_attempts a
  where a.payment_id = v_payment.id and a.action = 'capture' and a.event_type = 'started';
  insert into public.payment_attempts (payment_id, action, event_type, amount_cents, idempotency_key)
  values (v_payment.id, 'capture', 'started', v_amount, v_key);
  return query select v_key, v_amount, v_payment.stripe_payment_intent_id;
end;
$$;

-- The money was taken. Compared with the amount we asked for, not with a new sum: goods
-- can get lost while Stripe is working, and the charge must be on record all the same.
-- Returns false if it already was.
create function public.record_capture_succeeded(p_idempotency_key text, p_captured_cents integer)
returns boolean
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_attempt public.payment_attempts;
  v_order   public.orders;
  v_payment public.payments;
begin
  select * into v_attempt from public.payment_attempts a
  where a.idempotency_key = p_idempotency_key and a.action = 'capture' and a.event_type = 'started';
  if not found then
    raise exception 'unknown capture attempt';
  end if;
  select o.* into strict v_order from public.orders o
  join public.payments p on p.order_id = o.id where p.id = v_attempt.payment_id for update of o;
  select * into strict v_payment from public.payments p where p.id = v_attempt.payment_id for update;

  if v_payment.captured_cents > 0 then
    return false;
  end if;
  if p_captured_cents is distinct from v_attempt.amount_cents then
    raise exception 'captured amount does not match the attempt';
  end if;

  update public.payments set status = 'succeeded', captured_cents = p_captured_cents where id = v_payment.id;
  insert into public.payment_attempts (payment_id, action, event_type, amount_cents, idempotency_key)
  values (v_payment.id, 'capture', 'succeeded', p_captured_cents, p_idempotency_key)
  on conflict do nothing;
  insert into public.ledger_entries (order_id, event_type, account, amount_cents, idempotency_key)
  values (v_order.id, 'capture', 'stripe_cash', p_captured_cents, p_idempotency_key),
         (v_order.id, 'capture', 'order_clearing', -p_captured_cents, p_idempotency_key);
  insert into public.notifications (customer_id, order_id, event_type, message_snapshot, idempotency_key)
  values (v_order.customer_id, v_order.id, 'payment_captured',
          'Your payment of ' || public.format_cents(p_captured_cents) || ' was taken. Thank you.',
          'order-' || v_order.id || '-captured');
  -- Too late for an order that ended in the meantime: it goes back.
  perform public.refund_ended_order(v_order.id);
  return true;
end;
$$;

-- "$8 payment for Shop A and Shop B", for the messages below.
create function public.capture_description(p_order_id uuid, p_amount_cents integer) returns text
language sql
stable
security definer
set search_path = ''
as $$
  select public.format_cents(p_amount_cents) || ' payment for '
         || public.join_names(array_agg(s.shop_name_snapshot order by s.shop_name_snapshot, s.id))
  from public.order_slices s where s.order_id = p_order_id and s.status = 'handed_over';
$$;

-- Definitely not taken. The next attempt gets a new key. The customer hears of it once,
-- while the order is still on its way. Returns false if the attempt has a result.
create function public.record_capture_failed(p_idempotency_key text, p_stripe_error_code text)
returns boolean
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_attempt public.payment_attempts;
  v_order   public.orders;
begin
  select * into v_attempt from public.payment_attempts a
  where a.idempotency_key = p_idempotency_key and a.action = 'capture' and a.event_type = 'started';
  if not found then
    raise exception 'unknown capture attempt';
  end if;
  select o.* into strict v_order from public.orders o
  join public.payments p on p.order_id = o.id where p.id = v_attempt.payment_id for update of o;
  if exists (select 1 from public.payment_attempts r
             where r.idempotency_key = p_idempotency_key and r.event_type in ('succeeded', 'failed')) then
    return false;
  end if;

  insert into public.payment_attempts (payment_id, action, event_type, amount_cents, stripe_error_code, idempotency_key)
  values (v_attempt.payment_id, 'capture', 'failed', v_attempt.amount_cents, p_stripe_error_code, p_idempotency_key);
  if v_order.status = 'out_for_delivery' then
    insert into public.notifications (customer_id, order_id, event_type, message_snapshot, idempotency_key)
    values (v_order.customer_id, v_order.id, 'capture_retrying',
            'We could not take your ' || public.capture_description(v_order.id, v_attempt.amount_cents)
              || ' yet. Your order is still on its way and we are retrying the payment.',
            'order-' || v_order.id || '-capture-retrying')
    on conflict (idempotency_key) do nothing;
  end if;
  return true;
end;
$$;

-- The hold is gone and nothing was taken: the platform bears what the shops are owed.
-- An order still on its way is cancelled; one that was delivered stays delivered.
-- Returns false if there is nothing to settle.
create function public.settle_expired_hold(p_order_id uuid) returns boolean
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_order   public.orders;
  v_payment public.payments;
  v_amount  integer;
  v_key     text := 'order-' || p_order_id || '-hold-expired';
begin
  select * into v_order from public.orders o where o.id = p_order_id for update;
  if not found then
    raise exception 'unknown order';
  end if;
  select * into strict v_payment from public.payments p where p.order_id = p_order_id for update;
  v_amount := public.capture_amount_cents(p_order_id);
  if v_payment.status <> 'canceled' or v_payment.captured_cents > 0 or v_amount = 0
     or v_order.status not in ('out_for_delivery', 'delivered')
     or exists (select 1 from public.ledger_entries l where l.idempotency_key = v_key) then
    return false;
  end if;

  insert into public.ledger_entries (order_id, event_type, account, amount_cents, idempotency_key)
  values (p_order_id, 'loss', 'order_clearing', -v_amount, v_key),
         (p_order_id, 'loss', 'platform_loss', v_amount, v_key);

  if v_order.status = 'delivered' then
    insert into public.notifications (customer_id, order_id, event_type, message_snapshot, idempotency_key)
    values (v_order.customer_id, p_order_id, 'capture_stopped',
            'We could not take your ' || public.capture_description(p_order_id, v_amount)
              || ' and have stopped trying. You will not be charged for this order.', v_key);
    return true;
  end if;

  update public.orders set status = 'cancelled' where id = p_order_id;
  update public.driver_assignments set status = 'cancelled', ended_at = now()
  where order_id = p_order_id and status = 'active';
  insert into public.order_events (order_id, event_type, details_snapshot)
  values (p_order_id, 'order_cancelled', '{"reason": "payment_expired"}');
  insert into public.notifications (customer_id, order_id, event_type, message_snapshot, idempotency_key)
  values (v_order.customer_id, p_order_id, 'payment_expired',
          'Your payment hold expired, so your order was cancelled. You have not been charged.', v_key);
  return true;
end;
$$;

revoke execute on function
  public.capture_amount_cents(uuid),
  public.open_capture_key(uuid),
  public.capture_description(uuid, integer),
  public.orders_awaiting_capture(),
  public.start_capture(uuid),
  public.record_capture_succeeded(text, integer),
  public.record_capture_failed(text, text),
  public.settle_expired_hold(uuid)
from public, anon, authenticated;

grant execute on function
  public.orders_awaiting_capture(),
  public.start_capture(uuid),
  public.record_capture_succeeded(text, integer),
  public.record_capture_failed(text, text),
  public.settle_expired_hold(uuid)
to service_role;
