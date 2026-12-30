-- Claims on delivered goods, and sending refunds to Stripe.

-- The customer says a shop's goods never arrived. One claim per slice, at any time after
-- delivery, but not once the door code confirmed the receipt. Returns the claim's ID.
create function public.open_claim(p_order_id uuid, p_slice_id uuid) returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_order public.orders;
  v_id    uuid;
begin
  select * into v_order from public.orders o where o.id = p_order_id and o.customer_id = auth.uid() for update;
  if not found or not exists (select 1 from public.order_slices s where s.id = p_slice_id and s.order_id = p_order_id) then
    raise exception 'order not found' using errcode = '42501';
  end if;
  if v_order.status <> 'delivered'
     or not exists (select 1 from public.order_slices s where s.id = p_slice_id and s.status = 'handed_over') then
    raise exception 'only delivered goods can be claimed';
  end if;
  if exists (select 1 from public.order_events e where e.order_id = p_order_id and e.event_type = 'receipt_confirmed') then
    raise exception 'the receipt was confirmed with the door code';
  end if;
  if exists (select 1 from public.claims c where c.slice_id = p_slice_id and c.event_type = 'opened') then
    raise exception 'there is already a claim for these goods';
  end if;

  insert into public.claims (order_id, slice_id, delivery_id, event_type, actor_user_id)
  select p_order_id, p_slice_id, d.id, 'opened', auth.uid()
  from public.deliveries d where d.order_id = p_order_id and d.event_type = 'delivered'
  returning id into strict v_id;
  return v_id;
end;
$$;

-- A support operator decides, once. Never someone with a part in the order. The backend
-- passes the operator's login ID. An accepted claim refunds what the customer paid for
-- the slice; the shop stays owed and the platform bears it.
create function public.decide_claim(p_claim_id uuid, p_accept boolean, p_reason text, p_operator_id uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_claim     public.claims;
  v_order     public.orders;
  v_slice     public.order_slices;
  v_payment   public.payments;
  v_value     integer;
  v_refund_id uuid;
  v_refund    integer;
  v_message   text;
begin
  if p_accept is null or coalesce(trim(p_reason), '') = '' then
    raise exception 'a decision needs an answer and a reason';
  end if;
  if not exists (select 1 from auth.users u where u.id = p_operator_id) then
    raise exception 'unknown operator';
  end if;
  select * into v_claim from public.claims c where c.id = p_claim_id and c.event_type = 'opened';
  if not found then
    raise exception 'unknown claim';
  end if;
  select * into strict v_order from public.orders o where o.id = v_claim.order_id for update;
  select * into strict v_slice from public.order_slices s where s.id = v_claim.slice_id;
  if p_operator_id = v_order.customer_id
     or public.is_shop_member_of_order(v_order.id, p_operator_id)
     or exists (select 1 from public.driver_assignments a where a.order_id = v_order.id and a.driver_id = p_operator_id) then
    raise exception 'someone with a part in the order cannot decide about it' using errcode = '42501';
  end if;
  if exists (select 1 from public.claims c where c.claim_id = p_claim_id) then
    raise exception 'this claim is already decided';
  end if;
  select * into strict v_payment from public.payments p where p.order_id = v_order.id for update;
  if v_payment.status = 'requires_capture' then
    raise exception 'the payment is still being taken, decide afterwards';
  end if;

  insert into public.claims (order_id, slice_id, delivery_id, claim_id, event_type, actor_user_id, decision_reason)
  values (v_order.id, v_slice.id, v_claim.delivery_id, p_claim_id,
          case when p_accept then 'accepted' else 'rejected' end, p_operator_id, trim(p_reason));

  if p_accept then
    v_value := public.slice_amount_cents(v_slice.id);
    v_refund_id := public.create_refund(v_order.id, v_value, p_claim_id => p_claim_id);
    v_message := 'was accepted. ';
    if v_refund_id is null then
      -- Never charged: the hold expired, and that loss is already booked.
      v_message := v_message || 'You will not be charged the ' || public.format_cents(v_value) || ' for them.';
    else
      select r.amount_cents into strict v_refund from public.refunds r where r.id = v_refund_id;
      insert into public.ledger_entries (order_id, event_type, account, amount_cents, idempotency_key)
      values (v_order.id, 'loss', 'order_clearing', -v_refund, 'claim-' || p_claim_id || '-loss'),
             (v_order.id, 'loss', 'platform_loss', v_refund, 'claim-' || p_claim_id || '-loss');
      v_message := v_message || 'You will be refunded ' || public.format_cents(v_refund) || '.';
    end if;
  else
    v_message := 'was rejected. Reason: ' || rtrim(trim(p_reason), '.') || '.';
  end if;
  insert into public.notifications (customer_id, order_id, slice_id, event_type, message_snapshot, idempotency_key)
  values (v_order.customer_id, v_order.id, v_slice.id, case when p_accept then 'claim_accepted' else 'claim_rejected' end,
          'Your claim for ' || v_slice.shop_name_snapshot || '''s items ' || v_message, 'claim-' || p_claim_id || '-decided');
end;
$$;

-- Sending refunds -------------------------------------------------------------

-- Refunds that need a call to Stripe: never asked, no answer, or failed once. A refund
-- that Stripe is still working on waits for the webhook. After a second failure it is
-- up to support. An unanswered attempt is left alone after 23 hours: Stripe forgets
-- keys after 24, and asking again could then pay out twice.
create function public.list_pending_refunds() returns table (refund_id uuid)
language sql
stable
security definer
set search_path = ''
as $$
  select r.id
  from public.refunds r
  where r.status in ('pending', 'failed')
    and (select count(*) from public.refund_attempts a where a.refund_id = r.id and a.event_type = 'failed') < 2
    and not exists (
      select 1 from public.refund_attempts a
      where a.refund_id = r.id
        and (a.event_type = 'pending' or (a.event_type = 'started' and a.created_at < now() - interval '23 hours'))
        and not exists (select 1 from public.refund_attempts x
                        where x.idempotency_key = a.idempotency_key and x.event_type in ('succeeded', 'failed')))
  order by r.created_at, r.id;
$$;

-- Call before asking Stripe. Same counting as the payment attempts: no answer keeps the
-- key, a failure moves on to started rows + 1.
create function public.start_refund(p_refund_id uuid)
returns table (refund_key text, amount_cents integer, stripe_payment_intent_id text)
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_refund public.refunds;
  v_key    text;
begin
  select * into v_refund from public.refunds r where r.id = p_refund_id for update;
  if not found then
    raise exception 'unknown refund';
  end if;
  if not exists (select 1 from public.list_pending_refunds() l where l.refund_id = p_refund_id) then
    raise exception 'this refund is not waiting to be sent';
  end if;

  select a.idempotency_key into v_key
  from public.refund_attempts a
  where a.refund_id = p_refund_id and a.event_type = 'started'
    and not exists (select 1 from public.refund_attempts x
                    where x.idempotency_key = a.idempotency_key and x.event_type in ('succeeded', 'failed'));
  if v_key is null then
    select 'refund-' || p_refund_id || '-attempt-' || (count(*) + 1) into v_key
    from public.refund_attempts a where a.refund_id = p_refund_id and a.event_type = 'started';
    insert into public.refund_attempts (refund_id, event_type, idempotency_key) values (p_refund_id, 'started', v_key);
  end if;
  return query select v_key, v_refund.amount_cents, p.stripe_payment_intent_id
               from public.payments p where p.id = v_refund.payment_id;
end;
$$;

-- What Stripe said about one attempt, from its answer or a webhook. A success can still
-- fail later: that is a new row, the money comes back in the ledger, and the customer
-- is corrected. Returns false if it changes nothing.
create function public.record_refund_result(p_refund_id uuid, p_idempotency_key text, p_stripe_refund_id text,
                                            p_status text, p_error_code text)
returns boolean
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_refund        public.refunds;
  v_order         public.orders;
  v_status        text := case p_status when 'requires_action' then 'pending' when 'canceled' then 'failed' else p_status end;
  v_was_succeeded boolean;
  v_failures      integer;
  v_amount        text;
  v_stored        text;
begin
  if v_status is null or v_status not in ('pending', 'succeeded', 'failed') then
    raise exception 'unknown refund status %', p_status;
  end if;
  select * into v_refund from public.refunds r where r.id = p_refund_id for update;
  if not found or not exists (select 1 from public.refund_attempts a
                              where a.refund_id = p_refund_id and a.idempotency_key = p_idempotency_key and a.event_type = 'started') then
    raise exception 'unknown refund attempt';
  end if;
  v_was_succeeded := exists (select 1 from public.refund_attempts a where a.idempotency_key = p_idempotency_key and a.event_type = 'succeeded');
  -- A failure is the end of an attempt, and nothing goes back to pending.
  if exists (select 1 from public.refund_attempts a where a.idempotency_key = p_idempotency_key and a.event_type in ('failed', v_status))
     or (v_status = 'pending' and v_was_succeeded) then
    return false;
  end if;

  insert into public.refund_attempts (refund_id, event_type, stripe_error_code, idempotency_key, stripe_refund_id)
  values (p_refund_id, v_status, p_error_code, p_idempotency_key, p_stripe_refund_id);
  update public.refunds set status = v_status, stripe_refund_id = coalesce(p_stripe_refund_id, stripe_refund_id)
  where id = p_refund_id;

  select o.* into strict v_order from public.orders o join public.payments p on p.order_id = o.id where p.id = v_refund.payment_id;
  v_amount := public.format_cents(v_refund.amount_cents);
  if v_status = 'succeeded' then
    insert into public.ledger_entries (order_id, event_type, account, amount_cents, idempotency_key)
    values (v_order.id, 'refund', 'stripe_cash', -v_refund.amount_cents, p_idempotency_key),
           (v_order.id, 'refund', 'order_clearing', v_refund.amount_cents, p_idempotency_key);
    insert into public.notifications (customer_id, order_id, event_type, message_snapshot, idempotency_key)
    values (v_order.customer_id, v_order.id, 'refund_issued', 'Your refund of ' || v_amount || ' has been issued.', p_idempotency_key || '-issued');
  elsif v_status = 'failed' then
    if v_was_succeeded then
      insert into public.ledger_entries (order_id, event_type, account, amount_cents, idempotency_key)
      values (v_order.id, 'refund', 'stripe_cash', v_refund.amount_cents, p_idempotency_key || '-reversal'),
             (v_order.id, 'refund', 'order_clearing', -v_refund.amount_cents, p_idempotency_key || '-reversal');
    end if;
    select count(*) into v_failures from public.refund_attempts a where a.refund_id = p_refund_id and a.event_type = 'failed';
    -- A first failure the customer never heard a success about is retried quietly.
    if v_failures >= 2 or v_was_succeeded then
      insert into public.notifications (customer_id, order_id, event_type, message_snapshot, idempotency_key)
      values (v_order.customer_id, v_order.id, case when v_failures >= 2 then 'refund_failed' else 'refund_retrying' end,
              case when v_failures >= 2 then 'Your ' || v_amount || ' refund failed again. Support will contact you.'
                   else 'We told you your ' || v_amount || ' refund was complete, but it failed. We are retrying it.' end,
              p_idempotency_key || '-failed');
    end if;
  end if;

  -- A webhook can overtake the answer that told us the refund's ID. It was stored then,
  -- and is applied now.
  if p_stripe_refund_id is not null then
    select e.payload #>> '{data,object,status}' into v_stored from public.stripe_events e
    where e.stripe_object_id = p_stripe_refund_id and e.event_type in ('refund.updated', 'refund.failed')
    order by e.occurred_at desc, e.created_at desc limit 1;
    if v_stored in ('succeeded', 'failed', 'canceled') and v_stored <> p_status then
      perform public.record_refund_result(p_refund_id, p_idempotency_key, p_stripe_refund_id, v_stored, p_error_code);
    end if;
  end if;
  return true;
end;
$$;

-- From the webhook, which only knows Stripe's ID. Returns false for a refund that is not
-- ours, or that a newer attempt has replaced: the event is stored, and that is all.
create function public.record_refund_event(p_stripe_refund_id text, p_status text, p_error_code text)
returns boolean
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_refund_id uuid;
  v_key       text;
begin
  select r.id into v_refund_id from public.refunds r where r.stripe_refund_id = p_stripe_refund_id for update;
  if not found then
    return false;
  end if;
  select a.idempotency_key into strict v_key from public.refund_attempts a
  where a.refund_id = v_refund_id and a.stripe_refund_id = p_stripe_refund_id
  order by a.id desc limit 1;
  return public.record_refund_result(v_refund_id, v_key, p_stripe_refund_id, p_status, p_error_code);
end;
$$;

revoke execute on function
  public.open_claim(uuid, uuid),
  public.decide_claim(uuid, boolean, text, uuid),
  public.list_pending_refunds(),
  public.start_refund(uuid),
  public.record_refund_result(uuid, text, text, text, text),
  public.record_refund_event(text, text, text)
from public, anon, authenticated;

grant execute on function public.open_claim(uuid, uuid) to authenticated;
grant execute on function
  public.decide_claim(uuid, boolean, text, uuid),
  public.list_pending_refunds(),
  public.start_refund(uuid),
  public.record_refund_result(uuid, text, text, text, text),
  public.record_refund_event(text, text, text)
to service_role;
