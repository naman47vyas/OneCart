-- Drivers pick their own deliveries. An order is on offer from the moment nothing is
-- left to ask a shop or the customer, which is what sets driver_deadline, until a
-- driver claims it or 30 minutes pass.

-- For the search after a driver drops out, which has its own 15 minutes. Null until
-- then. driver_deadline stays what it was: the end of the first search.
alter table public.orders add column replacement_deadline timestamptz;

-- What the customer is due to pay now, as far as anyone knows: accepted items, and
-- replacements only if the customer confirmed them.
create function public.current_total_cents(p_order_id uuid) returns integer
language sql
stable
security definer
set search_path = ''
as $$
  select public.amended_total_cents(p_order_id, exists (
    select 1 from public.customer_confirmations c where c.order_id = p_order_id and c.status = 'confirmed'));
$$;

-- Whether a driver can claim this order now. The hold has to outlast the 2 hours the
-- shops get to hand over, or there would be nothing left to capture.
create function public.is_awaiting_driver(p_order_id uuid) returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1
    from public.orders o
    join public.payments p on p.order_id = o.id
    where o.id = p_order_id
      and o.status = 'open'
      -- After a driver dropped out, only the search for a replacement counts.
      and coalesce(o.replacement_deadline, o.driver_deadline) > now()
      and p.status = 'requires_capture'
      and (p.capture_deadline is null or p.capture_deadline > now() + interval '2 hours')
      and not exists (select 1 from public.driver_assignments a
                      where a.order_id = o.id and a.status = 'active'));
$$;

-- A driver may not collect from their own shop: they would confirm both sides of the
-- handover. The handover checks it again.
create function public.is_shop_member_of_order(p_order_id uuid, p_user_id uuid) returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (select 1 from public.order_slices s
                 join public.shop_members m on m.shop_id = s.shop_id
                 where s.order_id = p_order_id and m.user_id = p_user_id);
$$;

-- A driver who gave an order up does not get it back.
create function public.has_dropped_out(p_order_id uuid, p_driver_id uuid) returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (select 1 from public.driver_assignments a
                 where a.order_id = p_order_id and a.driver_id = p_driver_id and a.status = 'dropped_out');
$$;

-- Orders on offer, for drivers only. The customer's address comes after the claim,
-- from get_my_deliveries.
create function public.get_available_orders()
returns table (order_id uuid, driver_deadline timestamptz, slice_count integer, pickups jsonb)
language sql
stable
security definer
set search_path = ''
as $$
  select o.id, coalesce(o.replacement_deadline, o.driver_deadline), count(*)::integer,
         jsonb_agg(jsonb_build_object('shop_name', s.shop_name_snapshot,
                                      'pickup_address', s.pickup_address_snapshot) order by s.shop_name_snapshot, s.id)
  from public.orders o
  join public.order_slices s on s.order_id = o.id and s.status = 'accepted'
  where o.status = 'open' and coalesce(o.replacement_deadline, o.driver_deadline) > now()
    and public.is_awaiting_driver(o.id)
    and exists (select 1 from public.drivers d where d.user_id = (select auth.uid()))
    and not public.is_shop_member_of_order(o.id, (select auth.uid()))
    and not public.has_dropped_out(o.id, (select auth.uid()))
  group by o.id
  order by 2, 1;
$$;

-- First come, first served, and at most 3 active deliveries per driver. PT409 makes
-- the API answer HTTP 409. An order that does not exist gets the same answer as one
-- that is taken. Returns the assignment ID.
create function public.claim_delivery(p_order_id uuid) returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_driver        public.drivers;
  v_assignment_id uuid;
begin
  select * into v_driver from public.drivers d where d.user_id = auth.uid();
  if not found then
    raise exception 'only drivers can claim a delivery' using errcode = '42501';
  end if;

  -- The second of two drivers waits here, then sees the first one's assignment.
  perform 1 from public.orders o where o.id = p_order_id for update;
  if not public.is_awaiting_driver(p_order_id) then
    raise exception 'this delivery is no longer available' using errcode = 'PT409';
  end if;

  if public.is_shop_member_of_order(p_order_id, v_driver.user_id) then
    raise exception 'you belong to a shop in this order' using errcode = '42501';
  end if;
  if public.has_dropped_out(p_order_id, v_driver.user_id) then
    raise exception 'you have already given up this delivery' using errcode = 'PT409';
  end if;

  -- Always after the order. Two claims by one driver, on different orders, take turns
  -- here, so each counts the other.
  perform 1 from public.drivers d where d.user_id = v_driver.user_id for update;
  if (select count(*) from public.driver_assignments a
      where a.driver_id = v_driver.user_id and a.status = 'active') >= 3 then
    raise exception 'you already have 3 active deliveries' using errcode = 'PT409';
  end if;

  insert into public.driver_assignments (order_id, driver_id, driver_name_snapshot)
  values (p_order_id, v_driver.user_id, v_driver.display_name)
  returning id into v_assignment_id;
  -- 2 hours for the first driver. A replacement gets what was left when it was paused.
  update public.order_slices
  set handover_deadline = coalesce(handover_deadline + (now() - handover_paused_at), now() + interval '2 hours'),
      handover_paused_at = null
  where order_id = p_order_id and status = 'accepted';
  update public.orders set replacement_deadline = null where id = p_order_id;
  insert into public.order_events (order_id, driver_id, event_type, actor_user_id)
  values (p_order_id, v_driver.user_id, 'driver_assigned', v_driver.user_id);
  insert into public.notifications (customer_id, order_id, event_type, message_snapshot, idempotency_key)
  select o.customer_id, o.id, 'driver_assigned',
         v_driver.display_name || ' is collecting your order and will deliver it.',
         'assignment-' || v_assignment_id || '-driver-assigned'
  from public.orders o where o.id = p_order_id;
  return v_assignment_id;
exception
  -- Cannot happen while everyone locks the order first. The index is the last word.
  when unique_violation then
    raise exception 'this delivery is no longer available' using errcode = 'PT409';
end;
$$;

-- Timeout job. Cancels orders for which no driver was ever found. The release sweep
-- cancels their PaymentIntents. Returns the orders it cancelled.
create function public.expire_driver_search() returns table (order_id uuid)
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_order public.orders;
  v_total integer;
begin
  for v_order in
    select * from public.orders o
    where o.status = 'open' and o.driver_deadline <= now()
      and not exists (select 1 from public.driver_assignments a where a.order_id = o.id)
    for update skip locked
  loop
    -- Again now that the order is locked: a driver may have claimed it just before.
    continue when exists (select 1 from public.driver_assignments a where a.order_id = v_order.id);

    -- Before the slices change, since only accepted ones count.
    v_total := public.current_total_cents(v_order.id);
    update public.orders set status = 'cancelled' where id = v_order.id;
    update public.order_slices s set status = 'cancelled' where s.order_id = v_order.id and s.status = 'accepted';
    insert into public.order_events (order_id, event_type, details_snapshot)
    values (v_order.id, 'order_cancelled', '{"reason": "no_driver_available"}');
    insert into public.notifications (customer_id, order_id, event_type, message_snapshot, idempotency_key)
    values (v_order.customer_id, v_order.id, 'no_driver_available',
            'No driver was available within 30 minutes. Your order is cancelled and you will not be charged the '
              || public.format_cents(v_total) || '.',
            'order-' || v_order.id || '-no-driver-available');
    return query select v_order.id;
  end loop;
end;
$$;

revoke execute on function
  public.current_total_cents(uuid),
  public.is_awaiting_driver(uuid),
  public.is_shop_member_of_order(uuid, uuid),
  public.has_dropped_out(uuid, uuid),
  public.get_available_orders(),
  public.claim_delivery(uuid),
  public.expire_driver_search()
from public, anon, authenticated;

grant execute on function
  public.get_available_orders(),
  public.claim_delivery(uuid)
to authenticated;
grant execute on function public.expire_driver_search() to service_role;
