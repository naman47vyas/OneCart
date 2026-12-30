-- A shop accepts or rejects its whole slice, or 15 minutes of silence reject it.
-- Accepting a part, and substitutions, come with their own function.

-- $2 for whole dollars, $2.50 otherwise. Every amount in a customer message goes
-- through this.
create function public.format_cents(p_cents integer) returns text
language sql
immutable
set search_path = ''
as $$
  select '$' || p_cents / 100
         || case when p_cents % 100 = 0 then '' else '.' || lpad((p_cents % 100)::text, 2, '0') end;
$$;

create function public.slice_total_cents(p_slice_id uuid) returns integer
language sql
stable
security definer
set search_path = ''
as $$
  select coalesce(sum(i.quantity * i.unit_price_cents), 0)::integer
  from public.order_items i where i.slice_id = p_slice_id;
$$;

-- Call after changing slices, with the order row locked. Once no shop is left to
-- answer: cancels the order if nobody accepted, otherwise starts the 30 minutes to
-- find a driver. Returns true if it cancelled the order.
-- The release sweep cancels the PaymentIntent of a cancelled order.
create function public.settle_slice_responses(p_order_id uuid) returns boolean
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_customer_id uuid;
begin
  if exists (select 1 from public.order_slices s
             where s.order_id = p_order_id
               and s.status in ('pending', 'awaiting_customer_confirmation')) then
    return false;
  end if;

  if exists (select 1 from public.order_slices s
             where s.order_id = p_order_id and s.status not in ('rejected', 'timed_out')) then
    update public.orders set driver_deadline = now() + interval '30 minutes'
    where id = p_order_id and driver_deadline is null
      and exists (select 1 from public.order_slices s
                  where s.order_id = p_order_id and s.status = 'accepted');
    return false;
  end if;

  update public.orders set status = 'cancelled' where id = p_order_id
  returning customer_id into strict v_customer_id;
  insert into public.order_events (order_id, event_type, details_snapshot)
  values (p_order_id, 'order_cancelled', '{"reason": "no_shop_accepted"}');
  insert into public.notifications (customer_id, order_id, event_type, message_snapshot, idempotency_key)
  values (v_customer_id, p_order_id, 'no_shop_accepted',
          'No shop could fulfil your order. It is cancelled and you will not be charged the '
            || public.format_cents(public.order_total_cents(p_order_id)) || '.',
          'order-' || p_order_id || '-no-shop-accepted');
  return true;
end;
$$;

-- Called by the shop's own login. Accepts or rejects the whole slice, once.
-- Returns the slice's new status.
create function public.respond_to_slice(p_slice_id uuid, p_accept boolean) returns text
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_order public.orders;
  v_slice public.order_slices;
begin
  if p_accept is null then
    raise exception 'say whether the slice is accepted';
  end if;

  -- Order first, then slice, like every function that changes both. A slice without
  -- a response_deadline is not paid for, and the shop does not know it exists.
  select o.* into v_order
  from public.orders o
  join public.order_slices s on s.order_id = o.id
  where s.id = p_slice_id and s.response_deadline is not null
    and exists (select 1 from public.shop_members m
                where m.shop_id = s.shop_id and m.user_id = auth.uid())
  for update of o;
  if not found then
    raise exception 'slice not found' using errcode = '42501';
  end if;
  select * into strict v_slice from public.order_slices s where s.id = p_slice_id for update;

  if v_order.status <> 'open' or v_slice.status <> 'pending' or v_slice.response_deadline <= now() then
    raise exception 'this slice is not awaiting a response';
  end if;

  v_slice.status := case when p_accept then 'accepted' else 'rejected' end;
  update public.order_slices set status = v_slice.status where id = p_slice_id;
  update public.order_items
  set accepted_quantity = case when p_accept then quantity else 0 end
  where slice_id = p_slice_id;
  insert into public.order_events (order_id, slice_id, event_type, actor_user_id)
  values (v_order.id, p_slice_id, 'slice_' || v_slice.status, auth.uid());

  -- When this rejection cancels the order, the order's message replaces this one,
  -- which says the rest of the order is not affected.
  if not public.settle_slice_responses(v_order.id) and not p_accept then
    insert into public.notifications (customer_id, order_id, slice_id, event_type, message_snapshot, idempotency_key)
    values (v_order.customer_id, v_order.id, p_slice_id, 'slice_rejected',
            v_slice.shop_name_snapshot || ' rejected your items. You will not be charged the '
              || public.format_cents(public.slice_total_cents(p_slice_id))
              || ' for them. The rest of your order is not affected.',
            'slice-' || p_slice_id || '-rejected');
  end if;
  return v_slice.status;
end;
$$;

-- Timeout job. Silence until the deadline is a rejection, recorded as its own event.
-- Returns the slices that timed out.
create function public.expire_slice_responses()
returns table (order_id uuid, slice_id uuid)
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_order     public.orders;
  v_slice_ids uuid[];
begin
  for v_order in
    select * from public.orders o
    where o.status = 'open'
      and exists (select 1 from public.order_slices s
                  where s.order_id = o.id and s.status = 'pending' and s.response_deadline <= now())
    for update skip locked
  loop
    with expired as (
      update public.order_slices s set status = 'timed_out'
      where s.order_id = v_order.id and s.status = 'pending' and s.response_deadline <= now()
      returning s.id
    )
    select array_agg(e.id) into v_slice_ids from expired e;
    -- A shop answered just before we got the lock.
    continue when v_slice_ids is null;

    update public.order_items i set accepted_quantity = 0 where i.slice_id = any (v_slice_ids);
    insert into public.order_events (order_id, slice_id, event_type)
    select v_order.id, id, 'slice_timed_out' from unnest(v_slice_ids) id;

    if not public.settle_slice_responses(v_order.id) then
      insert into public.notifications (customer_id, order_id, slice_id, event_type, message_snapshot, idempotency_key)
      select v_order.customer_id, v_order.id, s.id, 'slice_timed_out',
             s.shop_name_snapshot || ' did not respond. You will not be charged the '
               || public.format_cents(public.slice_total_cents(s.id))
               || ' for its items. The rest of your order is not affected.',
             'slice-' || s.id || '-timed-out'
      from public.order_slices s where s.id = any (v_slice_ids);
    end if;

    return query select v_order.id, id from unnest(v_slice_ids) id;
  end loop;
end;
$$;

revoke execute on function
  public.format_cents(integer),
  public.slice_total_cents(uuid),
  public.settle_slice_responses(uuid),
  public.respond_to_slice(uuid, boolean),
  public.expire_slice_responses()
from public, anon, authenticated;

grant execute on function public.respond_to_slice(uuid, boolean) to authenticated;
grant execute on function public.expire_slice_responses() to service_role;
