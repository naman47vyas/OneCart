-- The end of an order: delivered with proof, or failed for good.

-- A driver who gives up after the customer was charged is a third cause for a refund.
alter table public.refunds
  add column dropout_assignment_id uuid unique references public.driver_assignments (id),
  drop constraint refunds_check,
  add constraint refunds_one_cause check (num_nonnulls(delivery_id, claim_id, dropout_assignment_id) = 1);

-- As before, and now also makes the door code. The customer reads it from order_otps
-- and gives it to the driver at the door.
create or replace function public.record_authorization_succeeded(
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
  -- 6 random digits. gen_random_uuid is a secure source; random() is not.
  insert into public.order_otps (order_id, code)
  values (v_order.id, lpad((('x' || substr(md5(gen_random_uuid()::text), 1, 8))::bit(32)::bigint % 1000000)::text, 6, '0'))
  on conflict (order_id) do nothing;
  return 'opened';
end;
$$;

-- Pays back what is left of the charge, at most p_amount_cents. Nothing charged, or
-- nothing left: no refund. The payment stays locked, so refunds made at the same time
-- cannot add up to more than was captured. Returns the refund's ID, or null.
create function public.create_refund(p_order_id uuid, p_amount_cents integer, p_delivery_id uuid default null,
                                     p_claim_id uuid default null, p_dropout_assignment_id uuid default null)
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_payment public.payments;
  v_amount  integer;
  v_id      uuid;
begin
  select * into strict v_payment from public.payments p where p.order_id = p_order_id for update;
  v_amount := least(p_amount_cents, v_payment.captured_cents - (
    select coalesce(sum(r.amount_cents), 0) from public.refunds r
    where r.payment_id = v_payment.id and r.status <> 'canceled'));
  if v_amount <= 0 then
    return null;
  end if;
  insert into public.refunds (payment_id, delivery_id, claim_id, dropout_assignment_id, amount_cents)
  values (v_payment.id, p_delivery_id, p_claim_id, p_dropout_assignment_id, v_amount)
  returning id into v_id;
  return v_id;
end;
$$;

-- For an order that ended while its payment was being taken. Called when the capture
-- turns out to have gone through.
create function public.refund_ended_order(p_order_id uuid) returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_delivery_id   uuid;
  v_assignment_id uuid;
begin
  select a.id into v_assignment_id
  from public.driver_assignments a join public.orders o on o.id = a.order_id
  where o.id = p_order_id and o.status = 'cancelled' and a.status = 'dropped_out'
  order by a.ended_at desc, a.created_at desc limit 1;
  if found then
    perform public.create_refund(p_order_id, (select p.captured_cents from public.payments p where p.order_id = p_order_id),
                                 p_dropout_assignment_id => v_assignment_id);
    return;
  end if;
  select d.id into v_delivery_id
  from public.deliveries d join public.orders o on o.id = d.order_id
  where o.id = p_order_id and o.status = 'delivery_failed'
    and d.event_type = 'failed' and d.failure_reason <> 'nobody_answered';
  if found then
    perform public.create_refund(p_order_id, (select p.captured_cents from public.payments p where p.order_id = p_order_id), v_delivery_id);
  end if;
end;
$$;

-- The delivery failed for good. Call with the order locked. The shops stay owed, so the
-- platform bears what was handed over, and the customer gets back what they paid.
create function public.fail_delivery(p_order_id uuid, p_assignment_id uuid, p_reason text, p_actor_user_id uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_order       public.orders;
  v_driver_id   uuid;
  v_delivery_id uuid;
  v_loss        integer;
  v_charged     boolean;
begin
  select * into strict v_order from public.orders o where o.id = p_order_id;
  v_loss := public.capture_amount_cents(p_order_id);

  insert into public.deliveries (order_id, driver_assignment_id, event_type, failure_reason, actor_user_id)
  values (p_order_id, p_assignment_id, 'failed', p_reason, p_actor_user_id)
  returning id into v_delivery_id;
  update public.orders set status = 'delivery_failed' where id = p_order_id;
  update public.driver_assignments set status = 'completed', ended_at = now()
  where id = p_assignment_id returning driver_id into strict v_driver_id;
  insert into public.order_events (order_id, driver_id, event_type, actor_user_id, details_snapshot)
  values (p_order_id, v_driver_id, 'order_delivery_failed', p_actor_user_id, jsonb_build_object('reason', p_reason));

  if v_loss > 0 then
    insert into public.ledger_entries (order_id, event_type, account, amount_cents, idempotency_key)
    values (p_order_id, 'loss', 'order_clearing', -v_loss, 'order-' || p_order_id || '-delivery-failed'),
           (p_order_id, 'loss', 'platform_loss', v_loss, 'order-' || p_order_id || '-delivery-failed');
  end if;
  select p.captured_cents > 0 into strict v_charged from public.payments p where p.order_id = p_order_id;
  perform public.create_refund(p_order_id, (select p.captured_cents from public.payments p where p.order_id = p_order_id), v_delivery_id);

  insert into public.notifications (customer_id, order_id, event_type, message_snapshot, idempotency_key)
  values (v_order.customer_id, p_order_id, 'delivery_failed',
          case p_reason when 'undeliverable' then 'The driver could not complete your delivery.'
                        else 'Your delivery could not be completed in time.' end
            || ' Your order is cancelled and '
            || case when v_charged then 'your payment will be refunded in full.' else 'you will not be charged.' end,
          'order-' || p_order_id || '-delivery-failed');
end;
$$;

-- Locks the order and returns the caller's active assignment, if it can still deliver.
create function public.lock_my_delivery(p_order_id uuid) returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_order         public.orders;
  v_assignment_id uuid;
begin
  select * into v_order from public.orders o where o.id = p_order_id for update;
  select a.id into v_assignment_id from public.driver_assignments a
  where a.order_id = p_order_id and a.driver_id = auth.uid()
  order by (a.status = 'active') desc limit 1
  for update;
  if not found then
    raise exception 'delivery not found' using errcode = '42501';
  end if;
  if v_order.status <> 'out_for_delivery' or v_order.delivery_deadline <= now()
     or not exists (select 1 from public.driver_assignments a where a.id = v_assignment_id and a.status = 'active') then
    raise exception 'this order is not out for delivery';
  end if;
  return v_assignment_id;
end;
$$;

-- The driver delivers. Proof is always required: where, and a photo or a signature.
-- With the customer's code the receipt is confirmed; without it the customer can still
-- claim. A wrong code is an answer and not an error, or the count would be rolled back.
-- Returns delivered, delivered_without_code, wrong_code or code_locked.
create function public.record_delivery(
  p_order_id      uuid,
  p_otp           text default null,
  p_lat           double precision default null,
  p_lng           double precision default null,
  p_photo_url     text default null,
  p_signature_url text default null
) returns text
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_assignment_id uuid;
  v_otp           public.order_otps;
  v_photo         text := nullif(trim(p_photo_url), '');
  v_signature     text := nullif(trim(p_signature_url), '');
begin
  v_assignment_id := public.lock_my_delivery(p_order_id);
  if p_lat is null or p_lng is null or (v_photo is null and v_signature is null) then
    raise exception 'delivery proof required';
  end if;

  if p_otp is not null then
    select * into strict v_otp from public.order_otps c where c.order_id = p_order_id for update;
    if v_otp.failed_attempts >= 5 then
      return 'code_locked';
    end if;
    if trim(p_otp) <> v_otp.code then
      update public.order_otps set failed_attempts = failed_attempts + 1 where order_id = p_order_id;
      return 'wrong_code';
    end if;
  end if;

  insert into public.deliveries (order_id, driver_assignment_id, event_type, actor_user_id,
                                 proof_at, latitude, longitude, photo_url, signature_url)
  values (p_order_id, v_assignment_id, 'delivered', auth.uid(), now(), p_lat, p_lng, v_photo, v_signature);
  update public.orders set status = 'delivered' where id = p_order_id;
  update public.driver_assignments set status = 'completed', ended_at = now() where id = v_assignment_id;
  insert into public.order_events (order_id, driver_id, event_type, actor_user_id)
  values (p_order_id, auth.uid(), 'order_delivered', auth.uid());
  if p_otp is not null then
    insert into public.order_events (order_id, driver_id, event_type, actor_user_id)
    values (p_order_id, auth.uid(), 'receipt_confirmed', auth.uid());
  end if;
  insert into public.notifications (customer_id, order_id, event_type, message_snapshot, idempotency_key)
  select o.customer_id, o.id, 'order_delivered', 'Your order has been delivered. Thank you.', 'order-' || o.id || '-delivered'
  from public.orders o where o.id = p_order_id;
  return case when p_otp is null then 'delivered_without_code' else 'delivered' end;
end;
$$;

-- nobody_answered leaves the order out for delivery, for another try before the
-- deadline. undeliverable ends it.
create function public.record_failed_delivery(p_order_id uuid, p_reason text) returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_assignment_id uuid;
  v_delivery_id   uuid;
begin
  if p_reason is null or p_reason not in ('nobody_answered', 'undeliverable') then
    raise exception 'the reason is nobody_answered or undeliverable';
  end if;
  v_assignment_id := public.lock_my_delivery(p_order_id);
  if p_reason = 'undeliverable' then
    perform public.fail_delivery(p_order_id, v_assignment_id, p_reason, auth.uid());
    return;
  end if;

  insert into public.deliveries (order_id, driver_assignment_id, event_type, failure_reason, actor_user_id)
  values (p_order_id, v_assignment_id, 'failed', p_reason, auth.uid())
  returning id into v_delivery_id;
  insert into public.order_events (order_id, driver_id, event_type, actor_user_id, details_snapshot)
  values (p_order_id, auth.uid(), 'order_delivery_failed', auth.uid(), jsonb_build_object('reason', p_reason));
  insert into public.notifications (customer_id, order_id, event_type, message_snapshot, idempotency_key)
  select o.customer_id, o.id, 'nobody_answered', 'The driver could not reach you. They will try again.',
         'delivery-' || v_delivery_id || '-nobody-answered'
  from public.orders o where o.id = p_order_id;
end;
$$;

-- Timeout job: no final outcome 2 hours after going out. Returns the orders.
create function public.expire_deliveries() returns table (order_id uuid)
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_order_id      uuid;
  v_assignment_id uuid;
begin
  for v_order_id in
    select o.id from public.orders o
    where o.status = 'out_for_delivery' and o.delivery_deadline <= now()
    for update skip locked
  loop
    select a.id into strict v_assignment_id from public.driver_assignments a
    where a.order_id = v_order_id and a.status = 'active' for update;
    perform public.fail_delivery(v_order_id, v_assignment_id, 'deadline_passed', null);
    return query select v_order_id;
  end loop;
end;
$$;

revoke execute on function
  public.create_refund(uuid, integer, uuid, uuid, uuid),
  public.refund_ended_order(uuid),
  public.fail_delivery(uuid, uuid, text, uuid),
  public.lock_my_delivery(uuid),
  public.record_delivery(uuid, text, double precision, double precision, text, text),
  public.record_failed_delivery(uuid, text),
  public.expire_deliveries()
from public, anon, authenticated;

grant execute on function
  public.record_delivery(uuid, text, double precision, double precision, text, text),
  public.record_failed_delivery(uuid, text)
to authenticated;
grant execute on function public.expire_deliveries() to service_role;
