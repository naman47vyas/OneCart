-- Money: mirrors of Stripe objects, every attempt we made, and the ledger.

-- Mirrors: status follows the Stripe object with the same ID.
create table public.payments (
  id                       uuid primary key default gen_random_uuid(),
  order_id                 uuid not null unique references public.orders (id),
  status                   text not null default 'requires_payment_method'
    check (status in ('requires_payment_method', 'requires_confirmation', 'requires_action',
                      'processing', 'requires_capture', 'succeeded', 'canceled')),
  authorized_cents         integer not null default 0 check (authorized_cents >= 0),
  captured_cents           integer not null default 0 check (captured_cents >= 0),
  -- When the hold expires, from Stripe.
  capture_deadline         timestamptz,
  stripe_payment_intent_id text unique,
  created_at               timestamptz not null default now(),
  updated_at               timestamptz not null default now(),
  check (captured_cents <= authorized_cents)
);

create table public.refunds (
  id               uuid primary key default gen_random_uuid(),
  payment_id       uuid not null references public.payments (id),
  -- A refund has exactly one cause, and each cause refunds at most once.
  delivery_id      uuid unique references public.deliveries (id),
  claim_id         uuid unique references public.claims (id),
  status           text not null default 'pending'
    check (status in ('pending', 'requires_action', 'succeeded', 'failed', 'canceled')),
  amount_cents     integer not null check (amount_cents > 0),
  -- Null until Stripe replies.
  stripe_refund_id text unique,
  created_at       timestamptz not null default now(),
  updated_at       timestamptz not null default now(),
  check (num_nonnulls(delivery_id, claim_id) = 1)
);

create index refunds_payment_id_idx on public.refunds (payment_id);

create trigger set_updated_at before update on public.payments
  for each row execute function public.set_updated_at();
create trigger set_updated_at before update on public.refunds
  for each row execute function public.set_updated_at();

-- Attempts: 'started' is written before calling Stripe, the result after.
create table public.payment_attempts (
  id                bigserial primary key,
  payment_id        uuid not null references public.payments (id),
  action            text not null check (action in ('authorize', 'capture', 'cancel')),
  event_type        text not null check (event_type in ('started', 'succeeded', 'failed', 'unknown')),
  amount_cents      integer not null check (amount_cents >= 0),
  stripe_error_code text,
  idempotency_key   text not null,
  created_at        timestamptz not null default now(),
  check (action <> 'capture' or amount_cents > 0)
);

create index payment_attempts_payment_id_idx on public.payment_attempts (payment_id);
create unique index payment_attempts_one_capture_per_payment
  on public.payment_attempts (payment_id)
  where action = 'capture' and event_type = 'succeeded';
create unique index payment_attempts_one_start_per_key
  on public.payment_attempts (idempotency_key) where event_type = 'started';
create unique index payment_attempts_one_result_per_key
  on public.payment_attempts (idempotency_key) where event_type in ('succeeded', 'failed');

create table public.refund_attempts (
  id                bigserial primary key,
  refund_id         uuid not null references public.refunds (id),
  event_type        text not null
    check (event_type in ('started', 'pending', 'succeeded', 'failed', 'unknown')),
  stripe_error_code text,
  idempotency_key   text not null,
  stripe_refund_id  text,
  created_at        timestamptz not null default now()
);

create index refund_attempts_refund_id_idx on public.refund_attempts (refund_id);
-- Unlike a payment, a refund can succeed and fail later, so one key may hold both.
create unique index refund_attempts_one_of_each_per_key
  on public.refund_attempts (idempotency_key, event_type) where event_type <> 'unknown';

-- The primary key makes a webhook that Stripe delivers twice count once.
create table public.stripe_events (
  stripe_event_id  text primary key,
  event_type       text not null,
  occurred_at      timestamptz not null,
  stripe_object_id text not null,
  payload          jsonb not null,
  created_at       timestamptz not null default now()
);

create index stripe_events_object_idx on public.stripe_events (stripe_object_id);

-- Lines sharing an idempotency_key are one movement and sum to zero.
create table public.ledger_entries (
  id              bigserial primary key,
  order_id        uuid not null references public.orders (id),
  slice_id        uuid,
  shop_id         uuid,
  event_type      text not null
    check (event_type in ('handover', 'handover_reversal', 'capture', 'refund', 'loss')),
  account         text not null
    check (account in ('stripe_cash', 'shop_payable', 'order_clearing', 'platform_loss')),
  amount_cents    integer not null check (amount_cents <> 0),
  idempotency_key text not null,
  created_at      timestamptz not null default now(),
  foreign key (slice_id, order_id) references public.order_slices (id, order_id),
  foreign key (slice_id, shop_id) references public.order_slices (id, shop_id),
  -- Only a handover, or its reversal, changes what a shop is owed.
  check (account <> 'shop_payable'
         or (event_type in ('handover', 'handover_reversal')
             and slice_id is not null and shop_id is not null)),
  unique nulls not distinct (idempotency_key, account, slice_id)
);

create index ledger_entries_order_id_idx on public.ledger_entries (order_id);
create index ledger_entries_shop_id_idx on public.ledger_entries (shop_id);

create function public.check_ledger_balanced() returns trigger
language plpgsql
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

revoke execute on function public.check_ledger_balanced() from public, anon, authenticated;

-- Deferred to commit, so the lines can be inserted one at a time.
create constraint trigger check_ledger_balanced
  after insert on public.ledger_entries
  deferrable initially deferred
  for each row execute function public.check_ledger_balanced();

create trigger forbid_mutation before update or delete or truncate on public.payment_attempts
  for each statement execute function public.forbid_mutation();
create trigger forbid_mutation before update or delete or truncate on public.refund_attempts
  for each statement execute function public.forbid_mutation();
create trigger forbid_mutation before update or delete or truncate on public.stripe_events
  for each statement execute function public.forbid_mutation();
create trigger forbid_mutation before update or delete or truncate on public.ledger_entries
  for each statement execute function public.forbid_mutation();

-- Access ---------------------------------------------------------------------
-- Customers see what they paid and were refunded. The attempts, webhooks and
-- ledger have no client grants.

alter table public.payments         enable row level security;
alter table public.refunds          enable row level security;
alter table public.payment_attempts enable row level security;
alter table public.refund_attempts  enable row level security;
alter table public.stripe_events    enable row level security;
alter table public.ledger_entries   enable row level security;

revoke all on public.payments, public.refunds, public.payment_attempts,
              public.refund_attempts, public.stripe_events, public.ledger_entries
  from anon, authenticated;
revoke all on all sequences in schema public from anon, authenticated;

grant select (id, order_id, status, authorized_cents, captured_cents, created_at, updated_at)
  on public.payments to authenticated;
grant select (id, payment_id, status, amount_cents, created_at, updated_at)
  on public.refunds to authenticated;

create policy "customers read payments of their own orders" on public.payments
  for select to authenticated
  using (order_id in (select id from public.orders
                      where customer_id = (select auth.uid())));

-- The subquery runs under the payments policy above.
create policy "refunds follow their payment" on public.refunds
  for select to authenticated
  using (payment_id in (select id from public.payments));
