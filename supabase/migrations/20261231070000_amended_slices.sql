-- A shop can supply part of an item or offer a replacement. Once every shop has
-- answered, the customer gets one question about all the changes.
--
-- A changed item has accepted_quantity below quantity. A replacement is always for
-- the whole item, so its accepted_quantity is 0. It counts only if the order's
-- confirmation ends up confirmed; substitutions itself is never updated.
--
-- An item that is missing without a replacement leaves nothing to ask: it is left out
-- whatever the customer says. A slice with only such changes is accepted at once.

-- What the order comes to over the slices still in play. p_with_changes: true if the
-- customer takes the changes, false if every changed item is left out.
create function public.amended_total_cents(p_order_id uuid, p_with_changes boolean) returns integer
language sql
stable
security definer
set search_path = ''
as $$
  select coalesce(sum(
           case when i.accepted_quantity = i.quantity or p_with_changes
                then i.accepted_quantity * i.unit_price_cents else 0 end
           + case when p_with_changes then coalesce(sub.replacement_price_cents, 0) else 0 end
         ), 0)::integer
  from public.order_slices s
  join public.order_items i on i.slice_id = s.id
  left join public.substitutions sub on sub.order_item_id = i.id
  where s.order_id = p_order_id and s.status in ('accepted', 'awaiting_customer_confirmation');
$$;

-- Replaces the version without a reason. Call after changing slices, with the order
-- row locked. While a shop has not answered: nothing. After the last answer it asks
-- the customer about changes, if there are any. With nothing left to ask it cancels
-- the order if no slice is accepted, or else starts the 30 minutes to find a driver.
-- p_reason says why the order would be cancelled. Returns true if it was.
-- The release sweep cancels the PaymentIntent of a cancelled order.
drop function public.settle_slice_responses(uuid);
create function public.settle_slice_responses(p_order_id uuid, p_reason text default 'no_shop_accepted')
returns boolean
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_customer_id     uuid;
  v_confirmation_id uuid;
  v_declined_total  integer;
  v_message         text;
begin
  if exists (select 1 from public.order_slices s
             where s.order_id = p_order_id and s.status = 'pending') then
    return false;
  end if;
  select o.customer_id into strict v_customer_id from public.orders o where o.id = p_order_id;

  -- Missing items, now that the total is known. Only the first time: after a decline
  -- the changed items are at 0 too, and that has its own message.
  if not exists (select 1 from public.customer_confirmations c where c.order_id = p_order_id) then
    insert into public.notifications (customer_id, order_id, slice_id, event_type, message_snapshot, idempotency_key)
    select v_customer_id, p_order_id, s.id, 'item_left_out',
           s.shop_name_snapshot || ' is out of the ' || i.quantity || ' ' || i.product_name_snapshot
             || ' you ordered. It will be left out and your order total is now '
             || public.format_cents(public.amended_total_cents(p_order_id, true)) || '.',
           'item-' || i.id || '-left-out'
    from public.order_slices s
    join public.order_items i on i.slice_id = s.id
    where s.order_id = p_order_id and s.status in ('accepted', 'awaiting_customer_confirmation')
      and i.accepted_quantity = 0
      and not exists (select 1 from public.substitutions sub where sub.order_item_id = i.id)
    order by s.id, i.id;
  end if;

  if exists (select 1 from public.order_slices s
             where s.order_id = p_order_id and s.status = 'awaiting_customer_confirmation') then
    insert into public.customer_confirmations (order_id, response_deadline)
    values (p_order_id, now() + interval '30 minutes')
    returning id into v_confirmation_id;
    insert into public.customer_confirmation_slices (confirmation_id, slice_id, original_value_cents, amended_value_cents)
    select v_confirmation_id, s.id, sum(i.quantity * i.unit_price_cents),
           sum(i.accepted_quantity * i.unit_price_cents + coalesce(sub.replacement_price_cents, 0))
    from public.order_slices s
    join public.order_items i on i.slice_id = s.id
    left join public.substitutions sub on sub.order_item_id = i.id
    where s.order_id = p_order_id and s.status = 'awaiting_customer_confirmation'
    group by s.id;
    insert into public.order_events (order_id, event_type) values (p_order_id, 'confirmation_requested');

    v_declined_total := public.amended_total_cents(p_order_id, false);
    insert into public.notifications (customer_id, order_id, event_type, message_snapshot, idempotency_key)
    values (v_customer_id, p_order_id, 'confirmation_requested',
            'Some items in your order changed. Please confirm within 30 minutes. If you confirm, your order total will be '
              || public.format_cents(public.amended_total_cents(p_order_id, true))
              || '. If you decline or do not answer, the changed items will be left out and '
              || case when v_declined_total = 0 then 'you will not be charged'
                      else 'your order total will be ' || public.format_cents(v_declined_total) end
              || '. You are only charged for items that are handed over to the driver.',
            'order-' || p_order_id || '-confirmation-requested');
    return false;
  end if;

  if exists (select 1 from public.order_slices s
             where s.order_id = p_order_id and s.status not in ('rejected', 'timed_out', 'cancelled')) then
    update public.orders set driver_deadline = now() + interval '30 minutes'
    where id = p_order_id and driver_deadline is null
      and exists (select 1 from public.order_slices s
                  where s.order_id = p_order_id and s.status = 'accepted');
    return false;
  end if;

  v_message := case p_reason
    when 'no_shop_accepted' then
      'No shop could fulfil your order. It is cancelled and you will not be charged the '
        || public.format_cents(public.order_total_cents(p_order_id)) || '.'
    when 'customer_declined' then
      'You declined the changes. Nothing remains to deliver, so your order is cancelled. You will not be charged.'
    when 'confirmation_timed_out' then
      'You did not confirm the changes within 30 minutes. Nothing remains to deliver, so your order is cancelled. You will not be charged.'
  end;
  if v_message is null then
    raise exception 'unknown cancellation reason %', p_reason;
  end if;

  update public.orders set status = 'cancelled' where id = p_order_id;
  insert into public.order_events (order_id, event_type, details_snapshot)
  values (p_order_id, 'order_cancelled', jsonb_build_object('reason', p_reason));
  insert into public.notifications (customer_id, order_id, event_type, message_snapshot, idempotency_key)
  values (v_customer_id, p_order_id, p_reason, v_message,
          'order-' || p_order_id || '-' || replace(p_reason, '_', '-'));
  return true;
end;
$$;

-- Called by the shop's own login instead of respond_to_slice, when it cannot supply
-- everything. p_changes lists only the changed items; the others are accepted in full:
--   [{"order_item_id": "...", "accepted_quantity": 1},
--    {"order_item_id": "...", "replacement_product_id": "...", "replacement_quantity": 1}]
-- Prices are never taken from the caller. Returns the slice's new status.
create function public.amend_slice(p_slice_id uuid, p_changes jsonb) returns text
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_order        public.orders;
  v_slice        public.order_slices;
  v_item         public.order_items;
  v_product      public.products;
  v_change       record;
  v_substituted  boolean := false;
  v_status       text := 'accepted'; -- until a change needs the customer's answer
begin
  if jsonb_typeof(p_changes) is distinct from 'array' or jsonb_array_length(p_changes) = 0 then
    raise exception 'list the changed items';
  end if;

  -- Same order of locks and same checks as respond_to_slice.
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

  update public.order_items set accepted_quantity = quantity where slice_id = p_slice_id;

  for v_change in
    select * from jsonb_to_recordset(p_changes)
      as c (order_item_id uuid, accepted_quantity integer, replacement_product_id uuid, replacement_quantity integer)
  loop
    select * into v_item from public.order_items i
    where i.id = v_change.order_item_id and i.slice_id = p_slice_id;
    if not found then
      raise exception 'every change needs an item of this slice';
    end if;
    if v_item.accepted_quantity <> v_item.quantity then
      raise exception 'an item can only be changed once';
    end if;

    if v_change.replacement_product_id is null and v_change.replacement_quantity is null then
      if v_change.accepted_quantity is null or v_change.accepted_quantity < 0
         or v_change.accepted_quantity >= v_item.quantity then
        raise exception 'a changed item needs a quantity below the one ordered';
      end if;
      update public.order_items set accepted_quantity = v_change.accepted_quantity where id = v_item.id;
      -- Missing altogether: settle_slice_responses tells the customer.
      continue when v_change.accepted_quantity = 0;
      v_status := 'awaiting_customer_confirmation';
      insert into public.notifications (customer_id, order_id, slice_id, event_type, message_snapshot, idempotency_key)
      values (v_order.customer_id, v_order.id, p_slice_id, 'item_partially_accepted',
              v_slice.shop_name_snapshot || ' can supply ' || v_change.accepted_quantity || ' of the '
                || v_item.quantity || ' ' || v_item.product_name_snapshot
                || ' you ordered. You will not be charged the '
                || public.format_cents((v_item.quantity - v_change.accepted_quantity) * v_item.unit_price_cents)
                || ' for the part they cannot supply.',
              'item-' || v_item.id || '-partially-accepted');
    else
      if v_change.accepted_quantity is not null then
        raise exception 'an item is either supplied in part or replaced, not both';
      end if;
      select * into v_product from public.products p
      where p.id = v_change.replacement_product_id and p.shop_id = v_slice.shop_id;
      if not found or v_product.id = v_item.product_id then
        raise exception 'a replacement must be another product of the same shop';
      end if;
      if v_change.replacement_quantity is null or v_change.replacement_quantity <= 0 then
        raise exception 'a replacement needs a quantity above zero';
      end if;
      if v_change.replacement_quantity::bigint * v_product.price_cents
         > v_item.quantity::bigint * v_item.unit_price_cents then
        raise exception 'a replacement cannot cost more than the item it replaces';
      end if;
      update public.order_items set accepted_quantity = 0 where id = v_item.id;
      insert into public.substitutions (shop_id, order_item_id, replacement_product_id, replacement_name_snapshot,
                                        actor_user_id, original_quantity, original_unit_price_cents,
                                        replacement_quantity, replacement_unit_price_cents)
      values (v_slice.shop_id, v_item.id, v_product.id, v_product.name, auth.uid(), v_item.quantity,
              v_item.unit_price_cents, v_change.replacement_quantity, v_product.price_cents);
      insert into public.notifications (customer_id, order_id, slice_id, event_type, message_snapshot, idempotency_key)
      values (v_order.customer_id, v_order.id, p_slice_id, 'item_substitution_offered',
              v_slice.shop_name_snapshot || ' is out of ' || v_item.product_name_snapshot || ' and offers '
                || v_product.name || ' instead, ' || v_change.replacement_quantity || ' for '
                || public.format_cents(v_change.replacement_quantity * v_product.price_cents)
                || ', replacing your ' || public.format_cents(v_item.quantity * v_item.unit_price_cents)
                || ' ' || v_item.product_name_snapshot || '.',
              'item-' || v_item.id || '-substitution-offered');
      v_substituted := true;
      v_status := 'awaiting_customer_confirmation';
    end if;
  end loop;

  if not v_substituted and not exists (select 1 from public.order_items i
                                       where i.slice_id = p_slice_id and i.accepted_quantity > 0) then
    raise exception 'nothing is left of this slice; reject it instead';
  end if;

  update public.order_slices set status = v_status where id = p_slice_id;
  -- One response per slice, so a slice with both kinds of change is recorded as a
  -- substitution. The details hold all of it.
  insert into public.order_events (order_id, slice_id, event_type, actor_user_id, details_snapshot)
  values (v_order.id, p_slice_id,
          case when v_substituted then 'slice_substitution_offered' else 'slice_partially_accepted' end,
          auth.uid(), jsonb_build_object('changes', p_changes));
  perform public.settle_slice_responses(v_order.id);
  return v_status;
end;
$$;

-- Ends a pending confirmation, with the order row locked. p_status is confirmed,
-- declined or timed_out.
create function public.resolve_confirmation(p_order_id uuid, p_status text, p_actor_user_id uuid) returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_customer_id uuid;
  v_slice_ids   uuid[];
  v_reason      text;
  v_total       text;
begin
  update public.customer_confirmations c
  set status = p_status, responded_at = case when p_status = 'timed_out' then null else now() end
  where c.order_id = p_order_id and c.status = 'pending';
  if not found then
    raise exception 'no confirmation is pending';
  end if;
  insert into public.order_events (order_id, event_type, actor_user_id)
  values (p_order_id, 'confirmation_' || p_status, p_actor_user_id);

  select array_agg(l.id) into v_slice_ids
  from (select s.id from public.order_slices s
        where s.order_id = p_order_id and s.status = 'awaiting_customer_confirmation'
        order by s.id for update) l;

  if p_status = 'confirmed' then
    update public.order_slices set status = 'accepted' where id = any (v_slice_ids);
  else
    -- Only the changed items drop. The rest of the slice is still delivered.
    update public.order_items set accepted_quantity = 0
    where slice_id = any (v_slice_ids) and accepted_quantity < quantity;
    update public.order_slices s
    set status = case when exists (select 1 from public.order_items i
                                   where i.slice_id = s.id and i.accepted_quantity > 0)
                      then 'accepted' else 'cancelled' end
    where s.id = any (v_slice_ids);
    insert into public.order_events (order_id, slice_id, event_type, actor_user_id)
    select p_order_id, s.id, 'slice_cancelled', p_actor_user_id
    from public.order_slices s where s.id = any (v_slice_ids) and s.status = 'cancelled';
  end if;

  v_reason := case p_status when 'timed_out' then 'confirmation_timed_out' else 'customer_declined' end;
  if public.settle_slice_responses(p_order_id, v_reason) then
    return; -- the cancellation has its own message
  end if;

  select o.customer_id into strict v_customer_id from public.orders o where o.id = p_order_id;
  v_total := public.format_cents(public.amended_total_cents(p_order_id, p_status = 'confirmed'));
  insert into public.notifications (customer_id, order_id, event_type, message_snapshot, idempotency_key)
  values (v_customer_id, p_order_id, 'confirmation_' || p_status,
          case p_status
            when 'confirmed' then 'You confirmed the changes. Your order total is now ' || v_total
              || '. You are only charged for items that are handed over to the driver.'
            when 'declined' then 'You declined the changes. The changed items will be left out and your order total is now '
              || v_total || '. The rest of your order is not affected.'
            when 'timed_out' then 'You did not confirm the changes within 30 minutes. The changed items will be left out and your order total is now '
              || v_total || '.'
          end,
          'order-' || p_order_id || '-confirmation-' || replace(p_status, '_', '-'));
end;
$$;

-- Called by the customer's own login: one answer for every change in the order.
create function public.answer_confirmation(p_order_id uuid, p_confirm boolean) returns text
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_order        public.orders;
  v_confirmation public.customer_confirmations;
  v_status       text;
begin
  if p_confirm is null then
    raise exception 'say whether the changes are confirmed';
  end if;
  select * into v_order from public.orders o
  where o.id = p_order_id and o.customer_id = auth.uid()
  for update;
  if not found then
    raise exception 'order not found' using errcode = '42501';
  end if;
  select * into v_confirmation from public.customer_confirmations c where c.order_id = p_order_id for update;
  if not found or v_order.status <> 'open' or v_confirmation.status <> 'pending'
     or v_confirmation.response_deadline <= now() then
    raise exception 'this order is not awaiting a confirmation';
  end if;

  v_status := case when p_confirm then 'confirmed' else 'declined' end;
  perform public.resolve_confirmation(p_order_id, v_status, auth.uid());
  return v_status;
end;
$$;

-- Timeout job. Silence leaves the changed items out, like a decline, but is recorded
-- as its own event. Returns the orders it resolved.
create function public.expire_confirmations() returns table (order_id uuid)
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_order_id uuid;
begin
  for v_order_id in
    select o.id from public.orders o
    where o.status = 'open'
      and exists (select 1 from public.customer_confirmations c
                  where c.order_id = o.id and c.status = 'pending' and c.response_deadline <= now())
    for update skip locked
  loop
    -- Again now that the order is locked: the customer may have answered just before.
    perform 1 from public.customer_confirmations c
    where c.order_id = v_order_id and c.status = 'pending' and c.response_deadline <= now()
    for update;
    continue when not found;
    perform public.resolve_confirmation(v_order_id, 'timed_out', null);
    return query select v_order_id;
  end loop;
end;
$$;

revoke execute on function
  public.amended_total_cents(uuid, boolean),
  public.settle_slice_responses(uuid, text),
  public.amend_slice(uuid, jsonb),
  public.resolve_confirmation(uuid, text, uuid),
  public.answer_confirmation(uuid, boolean),
  public.expire_confirmations()
from public, anon, authenticated;

grant execute on function
  public.amend_slice(uuid, jsonb),
  public.answer_confirmation(uuid, boolean)
to authenticated;
grant execute on function public.expire_confirmations() to service_role;
