-- Checkout. An order that is still awaiting_payment at payment_deadline is
-- cancelled along with its PaymentIntent.
alter table public.orders
  add column payment_deadline timestamptz not null default now() + interval '30 minutes';

-- p_items: [{"product_id": "...", "quantity": 2}, ...]. Prices are never taken
-- from the caller. The same key returns the same order, so a retry is safe; the
-- same key with a different basket or address is refused.
create function public.place_order(
  p_idempotency_key    text,
  p_delivery_address   text,
  p_delivery_latitude  double precision,
  p_delivery_longitude double precision,
  p_items              jsonb
) returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_customer_id uuid := auth.uid();
  v_order_id    uuid;
  v_basket      jsonb;  -- {"<product_id>": quantity}
begin
  if not exists (select 1 from public.customers where user_id = v_customer_id) then
    raise exception 'only customers can place orders' using errcode = '42501';
  end if;
  if coalesce(trim(p_idempotency_key), '') = '' then
    raise exception 'an idempotency key is required';
  end if;
  if coalesce(trim(p_delivery_address), '') = '' then
    raise exception 'a delivery address is required';
  end if;
  if jsonb_typeof(p_items) is distinct from 'array' or jsonb_array_length(p_items) = 0 then
    raise exception 'an order needs at least one item';
  end if;
  if exists (select 1
             from jsonb_to_recordset(p_items) as i (product_id uuid, quantity integer)
             where i.product_id is null or i.quantity is null or i.quantity <= 0) then
    raise exception 'every item needs a product and a quantity above zero';
  end if;

  -- A product listed twice becomes one line.
  select jsonb_object_agg(product_id, quantity) into v_basket
  from (select i.product_id, sum(i.quantity) as quantity
        from jsonb_to_recordset(p_items) as i (product_id uuid, quantity integer)
        group by i.product_id) b;

  if exists (select 1 from jsonb_object_keys(v_basket) k
             where not exists (select 1 from public.products p where p.id = k::uuid)) then
    raise exception 'unknown product';
  end if;

  -- Two requests with one key: the second waits here, then finds the first's order.
  insert into public.orders (customer_id, delivery_address_snapshot,
                             delivery_latitude, delivery_longitude, idempotency_key)
  values (v_customer_id, p_delivery_address,
          p_delivery_latitude, p_delivery_longitude, p_idempotency_key)
  on conflict (customer_id, idempotency_key) do nothing
  returning id into v_order_id;

  if v_order_id is null then
    select o.id into v_order_id
    from public.orders o
    where o.customer_id = v_customer_id
      and o.idempotency_key = p_idempotency_key
      and o.delivery_address_snapshot = p_delivery_address
      and o.delivery_latitude = p_delivery_latitude
      and o.delivery_longitude = p_delivery_longitude
      and v_basket = (select jsonb_object_agg(i.product_id, i.quantity)
                      from public.order_items i
                      join public.order_slices s on s.id = i.slice_id
                      where s.order_id = o.id);
    if v_order_id is null then
      raise exception 'this checkout key was used for a different order; start a new checkout';
    end if;
    return v_order_id;
  end if;

  insert into public.order_slices (order_id, shop_id, shop_name_snapshot, pickup_address_snapshot)
  select v_order_id, s.id, s.name, s.pickup_address
  from public.shops s
  where s.id in (select p.shop_id from public.products p
                 where p.id in (select k::uuid from jsonb_object_keys(v_basket) k));

  insert into public.order_items (slice_id, shop_id, product_id, product_name_snapshot,
                                  quantity, unit_price_cents)
  select s.id, p.shop_id, p.id, p.name, b.value::integer, p.price_cents
  from jsonb_each_text(v_basket) b
  join public.products p     on p.id = b.key::uuid
  join public.order_slices s on s.order_id = v_order_id and s.shop_id = p.shop_id;

  insert into public.payments (order_id) values (v_order_id);

  insert into public.order_events (order_id, event_type, actor_user_id)
  values (v_order_id, 'order_placed', v_customer_id);

  return v_order_id;
end;
$$;

revoke execute on function public.place_order(text, text, double precision, double precision, jsonb)
  from public, anon;
grant execute on function public.place_order(text, text, double precision, double precision, jsonb)
  to authenticated;
