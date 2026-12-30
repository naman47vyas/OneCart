-- For the release sweep: cancelled orders whose PaymentIntent is not canceled yet.
-- This is what catches a cancel that failed after its order was already cancelled.
create function public.list_unreleased_holds()
returns table (order_id uuid, stripe_payment_intent_id text)
language sql
stable
security definer
set search_path = ''
as $$
  select o.id, p.stripe_payment_intent_id
  from public.orders o
  join public.payments p on p.order_id = o.id
  where o.status = 'cancelled'
    and p.stripe_payment_intent_id is not null
    and p.status <> 'canceled'
    and p.captured_cents = 0
  order by o.created_at, o.id;
$$;

revoke execute on function public.list_unreleased_holds() from public, anon, authenticated;
grant execute on function public.list_unreleased_holds() to service_role;
