-- A driver gives up a delivery on purpose. A driver who just goes silent is not
-- handled here: the handover and delivery deadlines catch that.

-- "Shop A", "Shop A and Shop B", "Shop A, Shop B and Shop C"
create function public.join_names(p_names text[]) returns text
language sql
immutable
set search_path = ''
as $$
  select case when cardinality(p_names) < 2 then p_names[1]
              else array_to_string(p_names[1:cardinality(p_names) - 1], ', ') || ' and ' || p_names[cardinality(p_names)] end;
$$;

-- What was collected is lost: the shop stays owed, the customer does not pay, and the
-- platform bears it. What was not collected waits up to 15 minutes for another driver,
-- with the handover deadline paused. With nothing left to collect the order is
-- cancelled at once.
-- A customer who was already charged is refunded in full.
create function public.drop_out_delivery(p_order_id uuid) returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_order      public.orders;
  v_assignment public.driver_assignments;
  v_lost       uuid[];
  v_waiting    boolean;
begin
  select * into v_order from public.orders o where o.id = p_order_id for update;
  select * into v_assignment from public.driver_assignments a
  where a.order_id = p_order_id and a.driver_id = auth.uid() and a.status = 'active'
  for update;
  if not found then
    raise exception 'delivery not found' using errcode = '42501';
  end if;

  update public.driver_assignments set status = 'dropped_out', ended_at = now() where id = v_assignment.id;
  insert into public.order_events (order_id, driver_id, event_type, actor_user_id)
  values (p_order_id, v_assignment.driver_id, 'driver_dropped_out', v_assignment.driver_id);

  with lost as (
    update public.order_slices s set status = 'lost'
    where s.order_id = p_order_id and s.status = 'handed_over'
    returning s.id
  )
  select array_agg(l.id) into v_lost from lost l;
  update public.order_slices set handover_paused_at = now()
  where order_id = p_order_id and status = 'accepted';
  v_waiting := found;

  insert into public.order_events (order_id, slice_id, driver_id, event_type)
  select p_order_id, id, v_assignment.driver_id, 'slice_lost' from unnest(v_lost) id;
  -- Takes exactly what the handover put on order_clearing, so the customer's side of
  -- it is closed and the shop's is untouched.
  insert into public.ledger_entries (order_id, slice_id, event_type, account, amount_cents, idempotency_key)
  select p_order_id, l.slice_id, 'loss', x.account, x.sign * l.amount_cents, 'slice-' || l.slice_id || '-lost'
  from public.ledger_entries l
  cross join (values ('order_clearing', -1), ('platform_loss', 1)) x (account, sign)
  where l.slice_id = any (v_lost) and l.event_type = 'handover' and l.account = 'order_clearing';

  if not v_waiting then
    update public.orders set status = 'cancelled' where id = p_order_id;
    insert into public.order_events (order_id, event_type, details_snapshot)
    values (p_order_id, 'order_cancelled', '{"reason": "goods_lost"}');
    insert into public.notifications (customer_id, order_id, event_type, message_snapshot, idempotency_key)
    values (v_order.customer_id, p_order_id, 'goods_lost',
            v_assignment.driver_name_snapshot || ' was unable to complete your delivery. Your order is cancelled and you will not be charged. If a charge was already taken, it will be refunded in full.',
            'order-' || p_order_id || '-goods-lost');
    perform public.create_refund(p_order_id, (select p.captured_cents from public.payments p where p.order_id = p_order_id),
                                 p_dropout_assignment_id => v_assignment.id);
    return;
  end if;

  update public.orders set replacement_deadline = now() + interval '15 minutes' where id = p_order_id;
  if v_lost is null then
    insert into public.notifications (customer_id, order_id, event_type, message_snapshot, idempotency_key)
    values (v_order.customer_id, p_order_id, 'driver_dropped_out',
            v_assignment.driver_name_snapshot || ' is no longer delivering your order. We are looking for another driver.',
            'assignment-' || v_assignment.id || '-dropped-out');
    return;
  end if;
  insert into public.notifications (customer_id, order_id, event_type, message_snapshot, idempotency_key)
  select v_order.customer_id, p_order_id, 'slices_lost',
         public.join_names(array_agg(s.shop_name_snapshot order by s.shop_name_snapshot, s.id) filter (where s.status = 'lost'))
           || '''s goods were lost in transit. You will not be charged the '
           || public.format_cents((select coalesce(-sum(e.amount_cents), 0)::integer from public.ledger_entries e
                                   where e.slice_id = any (v_lost) and e.account = 'shop_payable'))
           || ' for them. A replacement driver is being arranged to collect your remaining items from '
           || public.join_names(array_agg(s.shop_name_snapshot order by s.shop_name_snapshot, s.id) filter (where s.status = 'accepted')) || '.',
         'assignment-' || v_assignment.id || '-slices-lost'
  from public.order_slices s
  where s.id = any (v_lost) or (s.order_id = p_order_id and s.status = 'accepted');
end;
$$;

-- Timeout job. No replacement in time: what was still waiting is not handed over. What
-- the first driver had is lost, so nothing is left to deliver and the order is
-- cancelled. Returns the orders.
create function public.expire_replacement_search() returns table (order_id uuid)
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
    where o.status = 'open' and o.replacement_deadline <= now()
      and not exists (select 1 from public.driver_assignments a where a.order_id = o.id and a.status = 'active')
    for update skip locked
  loop
    -- Again now that the order is locked: a driver may have claimed it just before.
    continue when exists (select 1 from public.driver_assignments a where a.order_id = v_order.id and a.status = 'active');

    -- The lost goods and the ones still waiting.
    select coalesce((select -sum(e.amount_cents) from public.ledger_entries e
                     join public.order_slices s on s.id = e.slice_id
                     where s.order_id = v_order.id and s.status = 'lost' and e.account = 'shop_payable'), 0)
         + coalesce((select sum(d.quantity * d.unit_price_cents) from public.order_slices s
                     cross join lateral public.slice_deliverables(s.id) d
                     where s.order_id = v_order.id and s.status = 'accepted'), 0)
    into v_total;

    insert into public.order_events (order_id, slice_id, event_type, details_snapshot)
    select v_order.id, s.id, 'slice_not_handed_over', '{"reason": "no_replacement_driver"}'
    from public.order_slices s where s.order_id = v_order.id and s.status = 'accepted';
    update public.order_slices s set status = 'not_handed_over' where s.order_id = v_order.id and s.status = 'accepted';
    update public.orders set status = 'cancelled' where id = v_order.id;
    insert into public.order_events (order_id, event_type, details_snapshot)
    values (v_order.id, 'order_cancelled', '{"reason": "no_replacement_driver"}');
    insert into public.notifications (customer_id, order_id, event_type, message_snapshot, idempotency_key)
    values (v_order.customer_id, v_order.id, 'no_replacement_driver',
            'No replacement driver was available. Your order is cancelled and you will not be charged the '
              || public.format_cents(v_total) || '.',
            'order-' || v_order.id || '-no-replacement-driver');
    return query select v_order.id;
  end loop;
end;
$$;

revoke execute on function
  public.join_names(text[]),
  public.drop_out_delivery(uuid),
  public.expire_replacement_search()
from public, anon, authenticated;

grant execute on function public.drop_out_delivery(uuid) to authenticated;
grant execute on function public.expire_replacement_search() to service_role;
