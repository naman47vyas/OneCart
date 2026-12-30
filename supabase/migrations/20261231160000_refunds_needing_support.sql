-- Refunds the timer has given up on, oldest first, for a person to settle:
--   failed_twice  Stripe refused or reversed it twice; the customer was told that
--                 support will contact them
--   no_answer     we asked 23 hours ago or more and never heard whether it was paid.
--                 Look the PaymentIntent up at Stripe before paying anything.
-- Support runs: select * from list_refunds_needing_support();
create function public.list_refunds_needing_support()
returns table (refund_id uuid, order_id uuid, customer_id uuid, amount_cents integer, reason text,
               stripe_payment_intent_id text, stripe_refund_id text, last_error_code text, waiting_since timestamptz)
language sql
stable
security definer
set search_path = ''
as $$
  select r.id, o.id, o.customer_id, r.amount_cents,
         case when f.failures >= 2 then 'failed_twice' else 'no_answer' end,
         p.stripe_payment_intent_id, r.stripe_refund_id, f.last_error_code,
         case when f.failures >= 2 then f.last_failed_at else u.asked_at end
  from public.refunds r
  join public.payments p on p.id = r.payment_id
  join public.orders o on o.id = p.order_id
  cross join lateral (
    select count(*) as failures, max(a.created_at) as last_failed_at,
           (array_agg(a.stripe_error_code order by a.id desc))[1] as last_error_code
    from public.refund_attempts a where a.refund_id = r.id and a.event_type = 'failed') f
  cross join lateral (
    select min(a.created_at) as asked_at
    from public.refund_attempts a
    where a.refund_id = r.id and a.event_type = 'started' and a.created_at < now() - interval '23 hours'
      and not exists (select 1 from public.refund_attempts x
                      where x.idempotency_key = a.idempotency_key and x.event_type in ('pending', 'succeeded', 'failed'))) u
  where r.status in ('pending', 'failed') and (f.failures >= 2 or u.asked_at is not null)
  order by 9, 1;
$$;

revoke execute on function public.list_refunds_needing_support() from public, anon, authenticated;
grant execute on function public.list_refunds_needing_support() to service_role;
