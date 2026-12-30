-- What happened to the goods. Every table here except order_otps is append-only:
-- a correction is a new row.

create function public.forbid_mutation() returns trigger
language plpgsql
set search_path = ''
as $$
begin
  raise exception '% is append-only', tg_table_name;
end;
$$;

revoke execute on function public.forbid_mutation() from public, anon, authenticated;

-- The code is stored readable because the customer must see it again at the door.
create table public.order_otps (
  order_id        uuid primary key references public.orders (id),
  code            text not null,
  -- 5 wrong guesses lock the code for good. The row belongs to the order, so a
  -- replacement driver does not get a fresh count.
  failed_attempts integer not null default 0 check (failed_attempts between 0 and 5),
  created_at      timestamptz not null default now(),
  updated_at      timestamptz not null default now()
);

create trigger set_updated_at before update on public.order_otps
  for each row execute function public.set_updated_at();

create table public.order_events (
  id               bigserial primary key,
  order_id         uuid not null references public.orders (id),
  slice_id         uuid,
  driver_id        uuid references public.drivers (user_id),
  event_type       text not null check (event_type in (
    'order_placed', 'payment_authorized', 'payment_failed',
    'slice_accepted', 'slice_partially_accepted', 'slice_substitution_offered',
    'slice_rejected', 'slice_timed_out',
    'confirmation_requested', 'confirmation_confirmed',
    'confirmation_declined', 'confirmation_timed_out',
    'driver_assigned', 'driver_dropped_out',
    'slice_handed_over', 'slice_not_handed_over', 'slice_lost', 'slice_cancelled',
    'order_out_for_delivery', 'order_delivered', 'order_delivery_failed',
    'order_cancelled', 'receipt_confirmed')),
  -- Null means the system did it.
  actor_user_id    uuid references auth.users (id),
  details_snapshot jsonb,
  created_at       timestamptz not null default now(),
  foreign key (slice_id, order_id) references public.order_slices (id, order_id),
  check (event_type not like 'slice\_%' or slice_id is not null)
);

create index order_events_order_id_idx on public.order_events (order_id);

-- A shop responds once per slice, and a timeout counts as the response.
create unique index order_events_one_response_per_slice
  on public.order_events (slice_id)
  where event_type in ('slice_accepted', 'slice_partially_accepted',
                       'slice_substitution_offered', 'slice_rejected', 'slice_timed_out');
create unique index order_events_one_receipt_per_order
  on public.order_events (order_id) where event_type = 'receipt_confirmed';

create table public.substitutions (
  id                         uuid primary key default gen_random_uuid(),
  shop_id                    uuid not null,
  order_item_id              uuid not null,
  replacement_product_id     uuid not null,
  replacement_name_snapshot  text not null,
  actor_user_id              uuid not null references auth.users (id),
  original_quantity          integer not null check (original_quantity > 0),
  original_unit_price_cents  integer not null,
  replacement_quantity       integer not null check (replacement_quantity > 0),
  replacement_unit_price_cents integer not null check (replacement_unit_price_cents >= 0),
  original_price_cents       integer not null
    generated always as (original_quantity * original_unit_price_cents) stored,
  replacement_price_cents    integer not null
    generated always as (replacement_quantity * replacement_unit_price_cents) stored,
  created_at                 timestamptz not null default now(),
  -- Item and replacement both belong to the shop making the offer.
  foreign key (order_item_id, shop_id) references public.order_items (id, shop_id),
  foreign key (replacement_product_id, shop_id) references public.products (id, shop_id),
  -- The original price is the item's real price, and is now locked.
  foreign key (order_item_id, original_unit_price_cents)
    references public.order_items (id, unit_price_cents),
  -- Totals, so a larger replacement quantity cannot get past the check.
  check (replacement_price_cents <= original_price_cents),
  unique (order_item_id, replacement_product_id),
  unique (id, order_item_id)
);

-- One row from each side. The smaller quantity counts; one side alone is nothing.
create table public.handover_confirmations (
  id                   uuid primary key default gen_random_uuid(),
  shop_id              uuid not null,
  driver_id            uuid not null,
  order_item_id        uuid not null,
  substitution_id      uuid,
  driver_assignment_id uuid not null,
  event_type           text not null check (event_type in ('shop_handed_over', 'driver_received')),
  actor_user_id        uuid not null references auth.users (id),
  quantity             integer not null check (quantity >= 0),
  created_at           timestamptz not null default now(),
  foreign key (order_item_id, shop_id) references public.order_items (id, shop_id),
  foreign key (driver_assignment_id, driver_id) references public.driver_assignments (id, driver_id),
  foreign key (substitution_id, order_item_id) references public.substitutions (id, order_item_id),
  unique nulls not distinct (order_item_id, substitution_id, driver_assignment_id, event_type)
);

create index handover_confirmations_driver_id_idx on public.handover_confirmations (driver_id);

create table public.deliveries (
  id                   uuid primary key default gen_random_uuid(),
  order_id             uuid not null references public.orders (id),
  driver_assignment_id uuid not null,
  event_type           text not null check (event_type in ('delivered', 'failed')),
  failure_reason       text
    check (failure_reason in ('nobody_answered', 'undeliverable', 'deadline_passed')),
  actor_user_id        uuid references auth.users (id),
  proof_at             timestamptz,
  latitude             double precision check (latitude between -90 and 90),
  longitude            double precision check (longitude between -180 and 180),
  photo_url            text,
  signature_url        text,
  created_at           timestamptz not null default now(),
  foreign key (driver_assignment_id, order_id) references public.driver_assignments (id, order_id),
  check ((event_type = 'failed') = (failure_reason is not null)),
  -- Proof is complete or absent.
  check (num_nonnulls(proof_at, latitude, longitude, photo_url, signature_url) = 0
         or (num_nonnulls(proof_at, latitude, longitude) = 3
             and num_nonnulls(photo_url, signature_url) >= 1)),
  check (event_type <> 'delivered' or proof_at is not null),
  unique (id, order_id)
);

create index deliveries_order_id_idx on public.deliveries (order_id);

-- Nobody answering can happen again. Any other outcome ends the order.
create unique index deliveries_one_final_outcome_per_order
  on public.deliveries (order_id)
  where failure_reason is distinct from 'nobody_answered';

create table public.claims (
  id              uuid primary key default gen_random_uuid(),
  order_id        uuid not null references public.orders (id),
  slice_id        uuid not null,
  -- Null when the claim was opened before any delivery was recorded.
  delivery_id     uuid,
  -- On a decision: the claim it decides.
  claim_id        uuid,
  event_type      text not null check (event_type in ('opened', 'accepted', 'rejected')),
  actor_user_id   uuid not null references auth.users (id),
  decision_reason text,
  created_at      timestamptz not null default now(),
  foreign key (slice_id, order_id) references public.order_slices (id, order_id),
  foreign key (delivery_id, order_id) references public.deliveries (id, order_id),
  foreign key (claim_id, slice_id) references public.claims (id, slice_id),
  check ((event_type = 'opened') = (claim_id is null)),
  check (event_type = 'opened' or decision_reason is not null),
  -- One decision per claim.
  unique (claim_id),
  unique (id, slice_id)
);

create index claims_order_id_idx on public.claims (order_id);
create unique index claims_one_opened_per_slice
  on public.claims (slice_id) where event_type = 'opened';

-- Lets a notification prove it is addressed to the order's own customer.
alter table public.orders add unique (id, customer_id);

create table public.notifications (
  id               bigserial primary key,
  customer_id      uuid not null,
  order_id         uuid not null,
  slice_id         uuid,
  event_type       text not null,
  message_snapshot text not null,
  idempotency_key  text not null unique,
  created_at       timestamptz not null default now(),
  foreign key (order_id, customer_id) references public.orders (id, customer_id),
  foreign key (slice_id, order_id) references public.order_slices (id, order_id)
);

create index notifications_customer_id_idx on public.notifications (customer_id);

-- Append-only ----------------------------------------------------------------

create trigger forbid_mutation before update or delete or truncate on public.order_events
  for each statement execute function public.forbid_mutation();
create trigger forbid_mutation before update or delete or truncate on public.substitutions
  for each statement execute function public.forbid_mutation();
create trigger forbid_mutation before update or delete or truncate on public.handover_confirmations
  for each statement execute function public.forbid_mutation();
create trigger forbid_mutation before update or delete or truncate on public.deliveries
  for each statement execute function public.forbid_mutation();
create trigger forbid_mutation before update or delete or truncate on public.claims
  for each statement execute function public.forbid_mutation();
create trigger forbid_mutation before update or delete or truncate on public.notifications
  for each statement execute function public.forbid_mutation();

-- Access ---------------------------------------------------------------------
-- order_events, deliveries and claims have no client grants.

alter table public.order_otps             enable row level security;
alter table public.order_events           enable row level security;
alter table public.substitutions          enable row level security;
alter table public.handover_confirmations enable row level security;
alter table public.deliveries             enable row level security;
alter table public.claims                 enable row level security;
alter table public.notifications          enable row level security;

revoke all on public.order_otps, public.order_events, public.substitutions,
              public.handover_confirmations, public.deliveries, public.claims,
              public.notifications
  from anon, authenticated;
revoke all on all sequences in schema public from anon, authenticated;

grant select (order_id, code) on public.order_otps to authenticated;
grant select on public.substitutions, public.notifications to authenticated;

-- Every column except the two that hold login IDs.
grant select (id, shop_id, order_item_id, substitution_id, driver_assignment_id,
              event_type, quantity, created_at)
  on public.handover_confirmations to authenticated;

create policy "customers read the door code of their own orders" on public.order_otps
  for select to authenticated
  using (order_id in (select id from public.orders
                      where customer_id = (select auth.uid())));

-- The subquery runs under the order_items policy: the order's customer and the
-- item's shop.
create policy "substitutions follow their item" on public.substitutions
  for select to authenticated
  using (order_item_id in (select id from public.order_items));

create policy "drivers read the handovers they confirmed" on public.handover_confirmations
  for select to authenticated
  using (driver_id = (select auth.uid()) and actor_user_id = (select auth.uid()));

-- Both sides' rows, so a shop can see why a handover did or did not count.
create policy "members read their shop's handovers" on public.handover_confirmations
  for select to authenticated
  using (shop_id in (select shop_id from public.shop_members
                     where user_id = (select auth.uid())));

create policy "customers read their own notifications" on public.notifications
  for select to authenticated
  using (customer_id = (select auth.uid()));

-- Only the driver whose assignment delivered the order sees claims against it.
create function public.get_claims_on_my_deliveries()
returns table (
  claim_id        uuid,
  order_id        uuid,
  slice_id        uuid,
  opened_at       timestamptz,
  decision        text,
  decision_reason text,
  decided_at      timestamptz
)
language sql
stable
security definer
set search_path = ''
as $$
  select c.id, c.order_id, c.slice_id, c.created_at,
         r.event_type, r.decision_reason, r.created_at
  from public.driver_assignments a
  join public.deliveries d on d.driver_assignment_id = a.id and d.event_type = 'delivered'
  join public.claims c     on c.order_id = d.order_id and c.event_type = 'opened'
  left join public.claims r on r.claim_id = c.id
  where a.driver_id = (select auth.uid());
$$;

revoke execute on function public.get_claims_on_my_deliveries() from public, anon;
grant execute on function public.get_claims_on_my_deliveries() to authenticated;
