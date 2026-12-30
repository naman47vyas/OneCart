-- Everything a customer may know about their order, in one call: what is coming, what
-- is not, when, and what they paid.

-- What a slice adds to the bill as things stand. Before the shop answers that is all of
-- it, after the handover what changed hands, and nothing once it is not coming.
create function public.slice_amount_cents(p_slice_id uuid) returns integer
language sql
stable
security definer
set search_path = ''
as $$
  select case
    when o.status in ('cancelled', 'delivery_failed') then 0
    when s.status = 'pending' then public.slice_total_cents(s.id)
    when s.status in ('accepted', 'awaiting_customer_confirmation') then
      (select coalesce(sum(d.quantity * d.unit_price_cents), 0)::integer from public.slice_deliverables(s.id) d)
    when s.status = 'handed_over' then
      (select coalesce(-sum(l.amount_cents), 0)::integer from public.ledger_entries l
       where l.slice_id = s.id and l.account = 'shop_payable')
    else 0 end
  from public.order_slices s join public.orders o on o.id = s.order_id
  where s.id = p_slice_id;
$$;

-- No login IDs in here: events, claims and the assignment hold those of shop staff,
-- drivers and support. The door code has its own table, order_otps.
create function public.get_my_order(p_order_id uuid) returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_order public.orders;
begin
  select * into v_order from public.orders o where o.id = p_order_id and o.customer_id = auth.uid();
  if not found then
    raise exception 'order not found' using errcode = '42501';
  end if;

  return jsonb_build_object(
    'order_id', v_order.id,
    'status', v_order.status,
    'delivery_address', v_order.delivery_address_snapshot,
    'created_at', v_order.created_at,
    'current_total_cents', (select coalesce(sum(public.slice_amount_cents(s.id)), 0)
                            from public.order_slices s where s.order_id = v_order.id),
    -- Whoever is driving now, or drove last. Not a driver who gave up.
    'driver_name', (select a.driver_name_snapshot from public.driver_assignments a
                    where a.order_id = v_order.id and a.status <> 'dropped_out'
                    order by a.created_at desc limit 1),
    'deadlines', jsonb_build_object(
      'payment', v_order.payment_deadline,
      'confirmation', (select c.response_deadline from public.customer_confirmations c
                       where c.order_id = v_order.id and c.status = 'pending'),
      'driver', coalesce(v_order.replacement_deadline, v_order.driver_deadline),
      'delivery', v_order.delivery_deadline),
    'slices', (
      select coalesce(jsonb_agg(jsonb_build_object(
               'slice_id', s.id,
               'shop_name', s.shop_name_snapshot,
               'status', s.status,
               'amount_cents', public.slice_amount_cents(s.id),
               'response_deadline', s.response_deadline,
               'handover_deadline', s.handover_deadline,
               'handover_paused', s.handover_paused_at is not null,
               'items', (
                 select coalesce(jsonb_agg(jsonb_build_object(
                          'name', i.product_name_snapshot,
                          'quantity', i.quantity,
                          'accepted_quantity', i.accepted_quantity,
                          'unit_price_cents', i.unit_price_cents,
                          'replacement', case when sub.id is not null then jsonb_build_object(
                            'name', sub.replacement_name_snapshot,
                            'quantity', sub.replacement_quantity,
                            'price_cents', sub.replacement_price_cents) end)
                        order by i.product_name_snapshot, i.id), '[]')
                 from public.order_items i
                 left join public.substitutions sub on sub.order_item_id = i.id
                   and exists (select 1 from public.customer_confirmations c
                               where c.order_id = v_order.id and c.status = 'confirmed')
                 where i.slice_id = s.id))
             order by s.shop_name_snapshot, s.id), '[]')
      from public.order_slices s where s.order_id = v_order.id),
    'events', (
      select coalesce(jsonb_agg(jsonb_build_object('event_type', e.event_type, 'created_at', e.created_at) order by e.id), '[]')
      from public.order_events e where e.order_id = v_order.id),
    'payment', (
      select jsonb_build_object('status', p.status, 'authorized_cents', p.authorized_cents,
                                'captured_cents', p.captured_cents, 'decline_reason', p.decline_reason)
      from public.payments p where p.order_id = v_order.id),
    'refunds', (
      select coalesce(jsonb_agg(jsonb_build_object('status', r.status, 'amount_cents', r.amount_cents) order by r.created_at, r.id), '[]')
      from public.refunds r join public.payments p on p.id = r.payment_id where p.order_id = v_order.id),
    'claims', (
      select coalesce(jsonb_agg(jsonb_build_object('slice_id', c.slice_id, 'event_type', c.event_type,
                                                   'decision_reason', c.decision_reason, 'created_at', c.created_at)
                                order by c.created_at, c.id), '[]')
      from public.claims c where c.order_id = v_order.id));
end;
$$;

revoke execute on function public.slice_amount_cents(uuid), public.get_my_order(uuid)
  from public, anon, authenticated;
grant execute on function public.get_my_order(uuid) to authenticated;
