-- Handover: the shop says what it gave, the driver says what they got. Only when both
-- have spoken is the shop owed anything, and then the smaller quantity of each item.

-- As before, but security definer. The check runs at commit, as the user who made the
-- request, and no client can read the ledger: without this, a handover confirmed by a
-- shop's or driver's login would fail at commit.
create or replace function public.check_ledger_balanced() returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if (select sum(amount_cents) from public.ledger_entries
      where idempotency_key = new.idempotency_key) <> 0 then
    raise exception 'ledger movement % does not sum to zero', new.idempotency_key;
  end if;
  return null;
end;
$$;

-- What the driver has to collect from a slice: accepted quantities, and replacements
-- the customer confirmed.
create function public.slice_deliverables(p_slice_id uuid)
returns table (order_item_id uuid, substitution_id uuid, product_name text, quantity integer, unit_price_cents integer)
language sql
stable
security definer
set search_path = ''
as $$
  select i.id, sub.id,
         coalesce(sub.replacement_name_snapshot, i.product_name_snapshot),
         coalesce(sub.replacement_quantity, i.accepted_quantity),
         coalesce(sub.replacement_unit_price_cents, i.unit_price_cents)
  from public.order_items i
  join public.order_slices s on s.id = i.slice_id
  left join public.substitutions sub on sub.order_item_id = i.id
    and exists (select 1 from public.customer_confirmations c
                where c.order_id = s.order_id and c.status = 'confirmed')
  where i.slice_id = p_slice_id
    and coalesce(sub.replacement_quantity, i.accepted_quantity) > 0;
$$;

-- As before, but a confirmed replacement shows its own name and quantity, so the
-- driver knows what to collect.
create or replace function public.get_my_delivery_items()
returns table (
  assignment_id     uuid,
  slice_id          uuid,
  order_item_id     uuid,
  product_name      text,
  quantity          integer,
  accepted_quantity integer
)
language sql
stable
security definer
set search_path = ''
as $$
  select a.id, s.id, i.id,
         coalesce(sub.replacement_name_snapshot, i.product_name_snapshot),
         coalesce(sub.replacement_quantity, i.quantity),
         coalesce(sub.replacement_quantity, i.accepted_quantity)
  from public.driver_assignments a
  join public.order_slices s on s.order_id = a.order_id
  join public.order_items i  on i.slice_id = s.id
  left join public.substitutions sub on sub.order_item_id = i.id
    and exists (select 1 from public.customer_confirmations c
                where c.order_id = s.order_id and c.status = 'confirmed')
  where a.driver_id = (select auth.uid())
    and (a.status <> 'active'
         or s.status in ('accepted', 'awaiting_customer_confirmation', 'handed_over'));
$$;

-- Call after slices are resolved, with the order row locked. p_failed_slice_ids are the
-- ones that were just not handed over; the customer is told about them here. After the
-- last slice the order goes out for delivery, or, if the driver has nothing, is
-- cancelled, and then one message about the order replaces the ones about its slices.
create function public.settle_handovers(p_order_id uuid, p_failed_slice_ids uuid[]) returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_customer_id uuid;
begin
  if exists (select 1 from public.order_slices s
             where s.order_id = p_order_id and s.status in ('accepted', 'handed_over')) then
    perform public.notify_not_handed_over(id) from unnest(p_failed_slice_ids) id;
    if exists (select 1 from public.order_slices s
               where s.order_id = p_order_id and s.status = 'accepted') then
      return;
    end if;

    update public.orders set status = 'out_for_delivery', delivery_deadline = now() + interval '2 hours'
    where id = p_order_id returning customer_id into strict v_customer_id;
    insert into public.order_events (order_id, driver_id, event_type)
    select p_order_id, a.driver_id, 'order_out_for_delivery'
    from public.driver_assignments a where a.order_id = p_order_id and a.status = 'active';
    insert into public.notifications (customer_id, order_id, event_type, message_snapshot, idempotency_key)
    values (v_customer_id, p_order_id, 'order_out_for_delivery',
            'Your order is out for delivery and should arrive within 2 hours.',
            'order-' || p_order_id || '-out-for-delivery');
    return;
  end if;

  update public.orders set status = 'cancelled' where id = p_order_id
  returning customer_id into strict v_customer_id;
  -- The driver is free again, and no longer sees the customer's address.
  update public.driver_assignments set status = 'cancelled', ended_at = now()
  where order_id = p_order_id and status = 'active';
  insert into public.order_events (order_id, event_type, details_snapshot)
  values (p_order_id, 'order_cancelled', '{"reason": "nothing_handed_over"}');
  insert into public.notifications (customer_id, order_id, event_type, message_snapshot, idempotency_key)
  select v_customer_id, p_order_id, 'nothing_handed_over',
         string_agg(s.shop_name_snapshot || ' did not hand over your items. ', '' order by s.shop_name_snapshot, s.id)
           || 'Nothing remains to deliver, so your order is cancelled and you will not be charged.',
         'order-' || p_order_id || '-nothing-handed-over'
  from public.order_slices s where s.id = any (p_failed_slice_ids);
end;
$$;

create function public.notify_not_handed_over(p_slice_id uuid) returns void
language sql
security definer
set search_path = ''
as $$
  insert into public.notifications (customer_id, order_id, slice_id, event_type, message_snapshot, idempotency_key)
  select o.customer_id, o.id, s.id, 'slice_not_handed_over',
         s.shop_name_snapshot || ' did not hand over your items. You will not be charged the '
           || public.format_cents((select sum(d.quantity * d.unit_price_cents)::integer from public.slice_deliverables(s.id) d))
           || ' for them. The rest of your order is not affected.',
         'slice-' || s.id || '-not-handed-over'
  from public.order_slices s join public.orders o on o.id = s.order_id
  where s.id = p_slice_id;
$$;

-- Call with the order and slice rows locked. Does nothing until both sides have
-- confirmed for this assignment. Then it resolves the slice and, if anything changed
-- hands, records what the shop is owed.
create function public.complete_handover(p_slice_id uuid, p_assignment_id uuid) returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_order    public.orders;
  v_slice    public.order_slices;
  v_driver   uuid;
  v_quantity integer;
  v_expected integer;
  v_owed     integer;
  v_due      integer;
begin
  if (select count(distinct h.event_type)
      from public.handover_confirmations h
      join public.order_items i on i.id = h.order_item_id
      where i.slice_id = p_slice_id and h.driver_assignment_id = p_assignment_id) < 2 then
    return;
  end if;
  select * into strict v_slice from public.order_slices s where s.id = p_slice_id;
  select * into strict v_order from public.orders o where o.id = v_slice.order_id;
  select a.driver_id into strict v_driver from public.driver_assignments a where a.id = p_assignment_id;

  select sum(d.quantity), sum(d.quantity * d.unit_price_cents),
         sum(h.agreed), sum(h.agreed * d.unit_price_cents)
  into strict v_expected, v_due, v_quantity, v_owed
  from public.slice_deliverables(p_slice_id) d
  join lateral (select min(c.quantity) as agreed from public.handover_confirmations c
                where c.order_item_id = d.order_item_id
                  and c.driver_assignment_id = p_assignment_id) h on true;

  update public.order_slices
  set status = case when v_quantity > 0 then 'handed_over' else 'not_handed_over' end
  where id = p_slice_id;
  insert into public.order_events (order_id, slice_id, driver_id, event_type, actor_user_id, details_snapshot)
  values (v_order.id, p_slice_id, v_driver,
          case when v_quantity > 0 then 'slice_handed_over' else 'slice_not_handed_over' end,
          auth.uid(), jsonb_build_object('owed_cents', v_owed));

  if v_owed > 0 then
    insert into public.ledger_entries (order_id, slice_id, shop_id, event_type, account, amount_cents, idempotency_key)
    values (v_order.id, p_slice_id, v_slice.shop_id, 'handover', 'shop_payable', -v_owed, 'slice-' || p_slice_id || '-handover'),
           (v_order.id, p_slice_id, null, 'handover', 'order_clearing', v_owed, 'slice-' || p_slice_id || '-handover');
  end if;

  if v_quantity > 0 and v_quantity < v_expected then
    insert into public.notifications (customer_id, order_id, slice_id, event_type, message_snapshot, idempotency_key)
    values (v_order.customer_id, v_order.id, p_slice_id, 'slice_partially_handed_over',
            v_slice.shop_name_snapshot || ' could not supply all of your items. You will not be charged the '
              || public.format_cents(v_due - v_owed)
              || ' for the missing ones. The rest of your order is not affected.',
            'slice-' || p_slice_id || '-partially-handed-over');
  end if;
  perform public.settle_handovers(v_order.id, case when v_quantity = 0 then array[p_slice_id] else '{}' end);
end;
$$;

-- One side of a handover. p_side is shop_handed_over or driver_received.
create function public.confirm_handover_side(p_slice_id uuid, p_side text, p_items jsonb) returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_user       uuid := auth.uid();
  v_order      public.orders;
  v_slice      public.order_slices;
  v_assignment public.driver_assignments;
  v_is_member  boolean;
  v_expected   integer;
begin
  select * into v_slice from public.order_slices s where s.id = p_slice_id;
  -- Order first, then slice, like every function that changes both.
  select * into v_order from public.orders o where o.id = v_slice.order_id for update;
  select * into v_slice from public.order_slices s where s.id = p_slice_id for update;
  select * into v_assignment from public.driver_assignments a
  where a.order_id = v_order.id and a.status = 'active';
  v_is_member := exists (select 1 from public.shop_members m
                         where m.shop_id = v_slice.shop_id and m.user_id = v_user);

  if (p_side = 'shop_handed_over' and not v_is_member)
     or (p_side = 'driver_received' and not exists (
           select 1 from public.driver_assignments a
           where a.order_id = v_order.id and a.driver_id = v_user)) then
    raise exception 'slice not found' using errcode = '42501';
  end if;
  -- The claim already refuses this, but someone can join the shop afterwards.
  if v_is_member and v_assignment.driver_id = v_user then
    raise exception 'one person cannot be both the shop and the driver' using errcode = '42501';
  end if;
  -- A driver whose assignment has ended, because the order was just cancelled for
  -- example, knows the slice, but cannot confirm anything.
  if v_order.status <> 'open' or v_slice.status <> 'accepted' or v_assignment.id is null
     or (p_side = 'driver_received' and v_assignment.driver_id <> v_user)
     or v_slice.handover_paused_at is not null
     or v_slice.handover_deadline is null or v_slice.handover_deadline <= now() then
    raise exception 'this slice is not awaiting a handover';
  end if;
  if exists (select 1 from public.handover_confirmations h
             join public.order_items i on i.id = h.order_item_id
             where i.slice_id = p_slice_id and h.driver_assignment_id = v_assignment.id
               and h.event_type = p_side) then
    raise exception 'you have already confirmed this handover';
  end if;

  -- Every item has to be named, with 0 for one that is missing, so that nothing is
  -- handed over or left out by omission.
  if jsonb_typeof(p_items) is distinct from 'array' then
    raise exception 'list the quantity of every item';
  end if;
  select count(*) into v_expected from public.slice_deliverables(p_slice_id);
  if jsonb_array_length(p_items) <> v_expected
     or (select count(distinct d.order_item_id)
         from jsonb_to_recordset(p_items) as x (order_item_id uuid, quantity integer)
         join public.slice_deliverables(p_slice_id) d on d.order_item_id = x.order_item_id) <> v_expected then
    raise exception 'list the quantity of every item';
  end if;
  if exists (select 1
             from jsonb_to_recordset(p_items) as x (order_item_id uuid, quantity integer)
             join public.slice_deliverables(p_slice_id) d on d.order_item_id = x.order_item_id
             where x.quantity is null or x.quantity < 0 or x.quantity > d.quantity) then
    raise exception 'a quantity must be between 0 and what the shop accepted';
  end if;

  insert into public.handover_confirmations (shop_id, driver_id, order_item_id, substitution_id,
                                             driver_assignment_id, event_type, actor_user_id, quantity)
  select v_slice.shop_id, v_assignment.driver_id, d.order_item_id, d.substitution_id,
         v_assignment.id, p_side, v_user, x.quantity
  from jsonb_to_recordset(p_items) as x (order_item_id uuid, quantity integer)
  join public.slice_deliverables(p_slice_id) d on d.order_item_id = x.order_item_id;

  perform public.complete_handover(p_slice_id, v_assignment.id);
end;
$$;

-- p_items for both: [{"order_item_id": "...", "quantity": 1}, ...]
create function public.mark_shop_handover(p_slice_id uuid, p_items jsonb) returns void
language sql
security definer
set search_path = ''
as $$ select public.confirm_handover_side(p_slice_id, 'shop_handed_over', p_items); $$;

create function public.mark_driver_received(p_slice_id uuid, p_items jsonb) returns void
language sql
security definer
set search_path = ''
as $$ select public.confirm_handover_side(p_slice_id, 'driver_received', p_items); $$;

-- Timeout job. A slice that both sides have not confirmed by its deadline was not
-- handed over, also if one of them did confirm. Returns the slices.
create function public.expire_handovers() returns table (order_id uuid, slice_id uuid)
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_order_id  uuid;
  v_slice_ids uuid[];
begin
  for v_order_id in
    select o.id from public.orders o
    where o.status = 'open'
      and exists (select 1 from public.order_slices s
                  where s.order_id = o.id and s.status = 'accepted'
                    and s.handover_deadline <= now() and s.handover_paused_at is null)
    for update skip locked
  loop
    with expired as (
      update public.order_slices s set status = 'not_handed_over'
      where s.order_id = v_order_id and s.status = 'accepted'
        and s.handover_deadline <= now() and s.handover_paused_at is null
      returning s.id
    )
    select array_agg(e.id) into v_slice_ids from expired e;
    -- The second side confirmed just before we got the lock.
    continue when v_slice_ids is null;

    insert into public.order_events (order_id, slice_id, event_type, details_snapshot)
    select v_order_id, id, 'slice_not_handed_over', '{"reason": "handover_timed_out"}' from unnest(v_slice_ids) id;
    perform public.settle_handovers(v_order_id, v_slice_ids);
    return query select v_order_id, id from unnest(v_slice_ids) id;
  end loop;
end;
$$;

revoke execute on function
  public.expire_handovers(),
  public.settle_handovers(uuid, uuid[]),
  public.notify_not_handed_over(uuid),
  public.slice_deliverables(uuid),
  public.complete_handover(uuid, uuid),
  public.confirm_handover_side(uuid, text, jsonb),
  public.mark_shop_handover(uuid, jsonb),
  public.mark_driver_received(uuid, jsonb)
from public, anon, authenticated;

grant execute on function
  public.mark_shop_handover(uuid, jsonb),
  public.mark_driver_received(uuid, jsonb)
to authenticated;
grant execute on function public.expire_handovers() to service_role;
