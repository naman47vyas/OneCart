-- What a shop is owed, for its own members. Read from the ledger, which stays closed to
-- clients. Nothing here about the customer or the driver.

-- One row per slice that was handed over. Goods lost afterwards are still owed. Free
-- goods have no ledger lines and show 0.
create function public.get_my_shop_owed()
returns table (order_id uuid, slice_id uuid, owed_cents bigint, handed_over_at timestamptz)
language sql
stable
security definer
set search_path = ''
as $$
  select s.order_id, s.id,
         (select coalesce(-sum(l.amount_cents), 0) from public.ledger_entries l
          where l.slice_id = s.id and l.account = 'shop_payable'),
         e.created_at
  from public.shop_members m
  join public.order_slices s on s.shop_id = m.shop_id
  join public.order_events e on e.slice_id = s.id and e.event_type = 'slice_handed_over'
  where m.user_id = (select auth.uid())
  order by e.created_at desc, s.id;
$$;

-- The sum of the above for each of the caller's shops, 0 for one that is owed nothing.
create function public.get_my_shop_owed_total()
returns table (shop_id uuid, owed_cents bigint)
language sql
stable
security definer
set search_path = ''
as $$
  select m.shop_id,
         (select coalesce(-sum(l.amount_cents), 0) from public.ledger_entries l
          where l.shop_id = m.shop_id and l.account = 'shop_payable')
  from public.shop_members m
  where m.user_id = (select auth.uid())
  order by m.shop_id;
$$;

revoke execute on function public.get_my_shop_owed(), public.get_my_shop_owed_total()
  from public, anon, authenticated;
grant execute on function public.get_my_shop_owed(), public.get_my_shop_owed_total() to authenticated;
