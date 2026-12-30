-- As before, and now also orders on their way or delivered with nothing to charge,
-- because only free goods were handed over. No capture will ever come, so without this
-- the money stayed held on the card until the hold expired. Every slice is settled by
-- then, so the amount cannot go up again.
create or replace function public.list_unreleased_holds()
returns table (order_id uuid, stripe_payment_intent_id text)
language sql
stable
security definer
set search_path = ''
as $$
  select o.id, p.stripe_payment_intent_id
  from public.orders o
  join public.payments p on p.order_id = o.id
  where (o.status in ('cancelled', 'delivery_failed')
         or (o.status in ('out_for_delivery', 'delivered') and public.capture_amount_cents(o.id) = 0))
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
