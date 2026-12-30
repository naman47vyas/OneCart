-- Who is driving an order, and the customer's answer to an amended basket.

create table public.driver_assignments (
  id                   uuid primary key default gen_random_uuid(),
  order_id             uuid not null references public.orders (id),
  driver_id            uuid not null references public.drivers (user_id),
  driver_name_snapshot text not null,
  status               text not null default 'active'
    check (status in ('active', 'dropped_out', 'completed')),
  -- The cut-off for what this driver may still see.
  ended_at             timestamptz,
  created_at           timestamptz not null default now(),
  updated_at           timestamptz not null default now(),
  check ((status = 'active') = (ended_at is null)),
  -- Targets for composite foreign keys.
  unique (id, driver_id),
  unique (id, order_id)
);

create unique index driver_assignments_one_active_per_order
  on public.driver_assignments (order_id) where status = 'active';
create index driver_assignments_driver_id_idx on public.driver_assignments (driver_id);

create table public.customer_confirmations (
  id                uuid primary key default gen_random_uuid(),
  -- One confirmation per order covers every amended slice.
  order_id          uuid not null unique references public.orders (id),
  status            text not null default 'pending'
    check (status in ('pending', 'confirmed', 'declined', 'timed_out')),
  response_deadline timestamptz not null,
  responded_at      timestamptz,
  created_at        timestamptz not null default now(),
  updated_at        timestamptz not null default now(),
  -- A timeout is not a response.
  check ((status in ('confirmed', 'declined')) = (responded_at is not null))
);

-- A frozen snapshot of what the customer was asked: written once, never updated.
create table public.customer_confirmation_slices (
  confirmation_id      uuid not null references public.customer_confirmations (id),
  slice_id             uuid not null references public.order_slices (id),
  original_value_cents integer not null check (original_value_cents >= 0),
  amended_value_cents  integer not null check (amended_value_cents >= 0),
  created_at           timestamptz not null default now(),
  primary key (confirmation_id, slice_id),
  -- An amendment can never cost more than what was authorized.
  check (amended_value_cents <= original_value_cents)
);

create trigger set_updated_at before update on public.driver_assignments
  for each row execute function public.set_updated_at();
create trigger set_updated_at before update on public.customer_confirmations
  for each row execute function public.set_updated_at();

-- Access ---------------------------------------------------------------------

alter table public.driver_assignments           enable row level security;
alter table public.customer_confirmations       enable row level security;
alter table public.customer_confirmation_slices enable row level security;

revoke all on public.driver_assignments, public.customer_confirmations,
              public.customer_confirmation_slices
  from anon, authenticated;

grant select on public.customer_confirmations, public.customer_confirmation_slices
  to authenticated;

-- Every column except driver_id: customers read this table too, and they need
-- the driver's name, not the driver's login ID.
grant select (id, order_id, driver_name_snapshot, status, ended_at,
              created_at, updated_at)
  on public.driver_assignments to authenticated;

create policy "drivers read their own assignments" on public.driver_assignments
  for select to authenticated
  using (driver_id = (select auth.uid()));

create policy "customers read assignments of their own orders" on public.driver_assignments
  for select to authenticated
  using (order_id in (select id from public.orders
                      where customer_id = (select auth.uid())));

create policy "customers read confirmations of their own orders" on public.customer_confirmations
  for select to authenticated
  using (order_id in (select id from public.orders
                      where customer_id = (select auth.uid())));

-- The subquery runs under the customer_confirmations policy above.
create policy "confirmed slices follow their confirmation" on public.customer_confirmation_slices
  for select to authenticated
  using (confirmation_id in (select id from public.customer_confirmations));

-- Driver view ----------------------------------------------------------------
-- Keyed to the caller's own assignment row, so a driver who dropped out or
-- finished keeps the slices and pickup addresses. The customer's address and the
-- columns that keep changing come back null once the assignment has ended.

create function public.get_my_deliveries()
returns table (
  assignment_id      uuid,
  assignment_status  text,
  assigned_at        timestamptz,
  ended_at           timestamptz,
  order_id           uuid,
  delivery_address   text,
  delivery_latitude  double precision,
  delivery_longitude double precision,
  delivery_deadline  timestamptz,
  slice_id           uuid,
  shop_name          text,
  pickup_address     text,
  slice_status       text,
  handover_deadline  timestamptz
)
language sql
stable
security definer
set search_path = ''
as $$
  select a.id, a.status, a.created_at, a.ended_at,
         o.id,
         case when a.status = 'active' then o.delivery_address_snapshot end,
         case when a.status = 'active' then o.delivery_latitude end,
         case when a.status = 'active' then o.delivery_longitude end,
         case when a.status = 'active' then o.delivery_deadline end,
         s.id, s.shop_name_snapshot, s.pickup_address_snapshot,
         case when a.status = 'active' then s.status end,
         case when a.status = 'active' then s.handover_deadline end
  from public.driver_assignments a
  join public.orders o       on o.id = a.order_id
  join public.order_slices s on s.order_id = o.id
  where a.driver_id = (select auth.uid());
$$;

-- No prices. An active driver sees only slices still worth collecting or already
-- collected. A past driver sees every slice, so a slice that is later lost or
-- timed out does not erase their history.
create function public.get_my_delivery_items()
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
  select a.id, s.id, i.id, i.product_name_snapshot, i.quantity, i.accepted_quantity
  from public.driver_assignments a
  join public.order_slices s on s.order_id = a.order_id
  join public.order_items i  on i.slice_id = s.id
  where a.driver_id = (select auth.uid())
    and (a.status <> 'active'
         or s.status in ('accepted', 'awaiting_customer_confirmation', 'handed_over'));
$$;

revoke execute on function public.get_my_deliveries(), public.get_my_delivery_items()
  from public, anon;
grant execute on function public.get_my_deliveries(), public.get_my_delivery_items()
  to authenticated;
