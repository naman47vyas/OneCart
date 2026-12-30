-- One order, split into one slice per shop, each slice holding its items.
-- Amounts are integer cents. *_snapshot columns are frozen when the order is placed.

create table public.orders (
  id                        uuid primary key default gen_random_uuid(),
  customer_id               uuid not null references public.customers (user_id),
  status                    text not null default 'awaiting_payment'
    check (status in ('awaiting_payment', 'open', 'out_for_delivery',
                      'delivered', 'delivery_failed', 'cancelled')),
  delivery_address_snapshot text not null,
  -- Compared with the location in the driver's delivery proof.
  delivery_latitude         double precision not null check (delivery_latitude between -90 and 90),
  delivery_longitude        double precision not null check (delivery_longitude between -180 and 180),
  driver_deadline           timestamptz,
  delivery_deadline         timestamptz,
  idempotency_key           text not null,
  created_at                timestamptz not null default now(),
  updated_at                timestamptz not null default now(),
  -- A retried checkout finds the first order instead of making a second one.
  unique (customer_id, idempotency_key),
  check (status <> 'out_for_delivery' or delivery_deadline is not null)
);

create table public.order_slices (
  id                      uuid primary key default gen_random_uuid(),
  order_id                uuid not null references public.orders (id),
  shop_id                 uuid not null references public.shops (id),
  status                  text not null default 'pending'
    check (status in ('pending', 'accepted', 'awaiting_customer_confirmation',
                      'handed_over', 'lost', 'rejected', 'timed_out',
                      'cancelled', 'not_handed_over')),
  shop_name_snapshot      text not null,
  pickup_address_snapshot text not null,
  -- Null until the payment is authorized. Shops cannot see the slice before that,
  -- so the authorization function must set this in the same transaction.
  response_deadline       timestamptz,
  -- Null until a driver is assigned.
  handover_deadline       timestamptz,
  handover_paused_at      timestamptz,
  created_at              timestamptz not null default now(),
  updated_at              timestamptz not null default now(),
  unique (order_id, shop_id),
  -- Targets for composite foreign keys.
  unique (id, order_id),
  unique (id, shop_id)
);

create index order_slices_shop_id_idx on public.order_slices (shop_id);

create table public.order_items (
  id                    uuid primary key default gen_random_uuid(),
  slice_id              uuid not null,
  shop_id               uuid not null,
  product_id            uuid not null,
  product_name_snapshot text not null,
  quantity              integer not null check (quantity > 0),
  -- Null until the shop responds.
  accepted_quantity     integer check (accepted_quantity between 0 and quantity),
  unit_price_cents      integer not null check (unit_price_cents >= 0),
  created_at            timestamptz not null default now(),
  updated_at            timestamptz not null default now(),
  -- Slice, item and product must all belong to the same shop.
  foreign key (slice_id, shop_id)   references public.order_slices (id, shop_id),
  foreign key (product_id, shop_id) references public.products (id, shop_id),
  unique (slice_id, product_id),
  -- Targets for composite foreign keys.
  unique (id, shop_id),
  -- Once a substitution references this pair, the item's price cannot change.
  unique (id, unit_price_cents)
);

create trigger set_updated_at before update on public.orders
  for each row execute function public.set_updated_at();
create trigger set_updated_at before update on public.order_slices
  for each row execute function public.set_updated_at();
create trigger set_updated_at before update on public.order_items
  for each row execute function public.set_updated_at();

-- Access ---------------------------------------------------------------------
-- Drivers get both addresses from a function that comes with driver_assignments:
-- a column grant would show them to every other login that can read the row.

alter table public.orders       enable row level security;
alter table public.order_slices enable row level security;
alter table public.order_items  enable row level security;

revoke all on public.orders, public.order_slices, public.order_items
  from anon, authenticated;

grant select on public.orders, public.order_items to authenticated;

-- Every column except pickup_address_snapshot.
grant select (id, order_id, shop_id, status, shop_name_snapshot,
              response_deadline, handover_deadline, handover_paused_at,
              created_at, updated_at)
  on public.order_slices to authenticated;

create policy "customers read their own orders" on public.orders
  for select to authenticated
  using (customer_id = (select auth.uid()));

create policy "customers read slices of their own orders" on public.order_slices
  for select to authenticated
  using (order_id in (select id from public.orders
                      where customer_id = (select auth.uid())));

create policy "members read their shop's authorized slices" on public.order_slices
  for select to authenticated
  using (response_deadline is not null
         and shop_id in (select shop_id from public.shop_members
                         where user_id = (select auth.uid())));

-- The subquery runs under the order_slices policies above, so whoever can read
-- a slice can read its items, and nobody else can.
create policy "items follow their slice" on public.order_items
  for select to authenticated
  using (slice_id in (select id from public.order_slices));
