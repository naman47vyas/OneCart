-- For the release sweep: orders that ended, with a PaymentIntent that is not canceled
-- yet.
-- This is what catches a cancel that failed after its order was already cancelled.
-- Not while a capture has no result yet: that has to be found out first.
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
  where o.status in ('cancelled', 'delivery_failed')
    and p.stripe_payment_intent_id is not null
    and p.status <> 'canceled'
    and p.captured_cents = 0
    and not exists (select 1 from public.payment_attempts a
                    where a.payment_id = p.id and a.action = 'capture' and a.event_type = 'started'
                      and not exists (select 1 from public.payment_attempts r
                                      where r.idempotency_key = a.idempotency_key
                                        and r.event_type in ('succeeded', 'failed')))
  order by o.created_at, o.id;
$$;

revoke execute on function public.list_unreleased_holds() from public, anon, authenticated;
grant execute on function public.list_unreleased_holds() to service_role;
