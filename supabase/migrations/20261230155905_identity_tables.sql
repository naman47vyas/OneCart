-- Identity: who the customers, shops and drivers are, and what shops sell.
-- Clients only ever get SELECT here. Every write goes through a function.

create function public.set_updated_at() returns trigger
language plpgsql
set search_path = ''
as $$
begin
  new.updated_at := now();
  return new;
end;
$$;

revoke execute on function public.set_updated_at() from public, anon, authenticated;

-- Tables ---------------------------------------------------------------------

create table public.customers (
  user_id      uuid primary key references auth.users (id),
  display_name text not null,
  created_at   timestamptz not null default now(),
  updated_at   timestamptz not null default now()
);

create table public.shops (
  id             uuid primary key default gen_random_uuid(),
  name           text not null,
  pickup_address text not null,
  created_at     timestamptz not null default now(),
  updated_at     timestamptz not null default now()
);

create table public.shop_members (
  shop_id    uuid not null references public.shops (id),
  user_id    uuid not null references auth.users (id),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  primary key (shop_id, user_id)
);

-- RLS looks members up by user, which the primary key cannot serve.
create index shop_members_user_id_idx on public.shop_members (user_id);

create table public.drivers (
  user_id      uuid primary key references auth.users (id),
  display_name text not null,
  created_at   timestamptz not null default now(),
  updated_at   timestamptz not null default now()
);

create table public.products (
  id          uuid primary key default gen_random_uuid(),
  shop_id     uuid not null references public.shops (id),
  name        text not null,
  price_cents integer not null check (price_cents >= 0),
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now(),
  -- Target for composite foreign keys: an order item cannot name one shop
  -- and another shop's product.
  unique (id, shop_id)
);

create index products_shop_id_idx on public.products (shop_id);

-- updated_at -----------------------------------------------------------------

create trigger set_updated_at before update on public.customers
  for each row execute function public.set_updated_at();
create trigger set_updated_at before update on public.shops
  for each row execute function public.set_updated_at();
create trigger set_updated_at before update on public.shop_members
  for each row execute function public.set_updated_at();
create trigger set_updated_at before update on public.drivers
  for each row execute function public.set_updated_at();
create trigger set_updated_at before update on public.products
  for each row execute function public.set_updated_at();

-- Access ---------------------------------------------------------------------

alter table public.customers    enable row level security;
alter table public.shops        enable row level security;
alter table public.shop_members enable row level security;
alter table public.drivers      enable row level security;
alter table public.products     enable row level security;

revoke all on public.customers, public.shops, public.shop_members,
              public.drivers, public.products
  from anon, authenticated;

-- Private: own rows only.
grant select on public.customers, public.shop_members, public.drivers
  to authenticated;

create policy "customers read themselves" on public.customers
  for select to authenticated
  using (user_id = (select auth.uid()));

create policy "drivers read themselves" on public.drivers
  for select to authenticated
  using (user_id = (select auth.uid()));

create policy "members read their own membership" on public.shop_members
  for select to authenticated
  using (user_id = (select auth.uid()));

-- Catalogue: every logged-in user, listed columns only.
grant select (id, name) on public.shops to authenticated;
grant select (id, shop_id, name, price_cents) on public.products to authenticated;

create policy "logged-in users read all shops" on public.shops
  for select to authenticated
  using ((select auth.uid()) is not null);

create policy "logged-in users read all products" on public.products
  for select to authenticated
  using ((select auth.uid()) is not null);

-- pickup_address is not in the catalogue grant, so shop members read their own
-- full shop row here. Returns one row per shop the caller belongs to.
create function public.get_my_shop()
returns table (id uuid, name text, pickup_address text)
language sql
stable
security definer
set search_path = ''
as $$
  select s.id, s.name, s.pickup_address
  from public.shops s
  join public.shop_members m on m.shop_id = s.id
  where m.user_id = (select auth.uid());
$$;

revoke execute on function public.get_my_shop() from public, anon;
grant execute on function public.get_my_shop() to authenticated;
