-- The customer cancels. Before any handover that is the whole order. After one, it is
-- everything not handed over yet: what the driver has keeps coming and is charged,
-- because the shop is owed for it. Once all of it is on its way there is nothing to
-- cancel; goods refused at the door go through record_failed_delivery.
-- Returns cancelled, or partly_cancelled if something is still coming.
create function public.cancel_order(p_order_id uuid) returns text
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_order     public.orders;
  v_slice_ids uuid[];
  v_value     integer;
begin
  -- Order first, then slices, like every function that changes both.
  select * into v_order from public.orders o where o.id = p_order_id and o.customer_id = auth.uid() for update;
  if not found then
    raise exception 'order not found' using errcode = '42501';
  end if;
  if v_order.status = 'out_for_delivery' then
    raise exception 'everything is already on its way; you can refuse it at the door';
  end if;
  if v_order.status not in ('awaiting_payment', 'open') then
    raise exception 'this order can no longer be cancelled';
  end if;

  select array_agg(l.id) into v_slice_ids
  from (select s.id from public.order_slices s
        where s.order_id = p_order_id and s.status in ('pending', 'awaiting_customer_confirmation', 'accepted')
        order by s.id for update) l;
  -- What they will not pay. Until a shop's part is settled that is all of it.
  select coalesce(sum(case when s.status = 'accepted' then public.slice_amount_cents(s.id)
                           else public.slice_total_cents(s.id) end), 0)::integer
  into v_value
  from public.order_slices s where s.id = any (v_slice_ids);

  update public.order_slices set status = 'cancelled' where id = any (v_slice_ids);
  insert into public.order_events (order_id, slice_id, event_type, actor_user_id)
  select p_order_id, id, 'slice_cancelled', v_order.customer_id from unnest(v_slice_ids) id;

  if exists (select 1 from public.order_slices s where s.order_id = p_order_id and s.status = 'handed_over') then
    insert into public.notifications (customer_id, order_id, event_type, message_snapshot, idempotency_key)
    select v_order.customer_id, p_order_id, 'partly_cancelled',
           public.join_names(array_agg(s.shop_name_snapshot order by s.shop_name_snapshot, s.id) filter (where s.id = any (v_slice_ids)))
             || '''s items are cancelled and you will not be charged the ' || public.format_cents(v_value) || ' for them. '
             || public.join_names(array_agg(s.shop_name_snapshot order by s.shop_name_snapshot, s.id) filter (where s.status = 'handed_over'))
             || '''s items were already collected, so they are still coming and you will be charged '
             || public.format_cents(public.capture_amount_cents(p_order_id)) || '.',
           'order-' || p_order_id || '-partly-cancelled'
    from public.order_slices s
    where s.order_id = p_order_id and (s.id = any (v_slice_ids) or s.status = 'handed_over');
    -- Nothing is left to wait for, so this sends the order out.
    perform public.settle_handovers(p_order_id, '{}');
    return 'partly_cancelled';
  end if;

  update public.orders set status = 'cancelled' where id = p_order_id;
  update public.driver_assignments set status = 'cancelled', ended_at = now()
  where order_id = p_order_id and status = 'active';
  insert into public.order_events (order_id, event_type, actor_user_id, details_snapshot)
  values (p_order_id, 'order_cancelled', v_order.customer_id, '{"reason": "customer_cancelled"}');
  insert into public.notifications (customer_id, order_id, event_type, message_snapshot, idempotency_key)
  values (v_order.customer_id, p_order_id, 'customer_cancelled',
          'Your order is cancelled and you will not be charged the ' || public.format_cents(v_value) || '.',
          'order-' || p_order_id || '-customer-cancelled');
  return 'cancelled';
end;
$$;

revoke execute on function public.cancel_order(uuid) from public, anon, authenticated;
grant execute on function public.cancel_order(uuid) to authenticated;
