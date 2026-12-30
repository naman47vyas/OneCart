-- Timer job. Tells the customer, once per refund, that Stripe never answered. We do not
-- know whether it was paid, so this says neither that it failed nor that it worked.
-- Returns the refunds whose customer was told just now.
create function public.notify_unanswered_refunds() returns table (refund_id uuid)
language sql
security definer
set search_path = ''
as $$
  with told as (
    insert into public.notifications (customer_id, order_id, event_type, message_snapshot, idempotency_key)
    select l.customer_id, l.order_id, 'refund_unanswered',
           'We are still checking your ' || public.format_cents(l.amount_cents)
             || ' refund with our payment provider. You do not need to do anything; support will contact you.',
           'refund-' || l.refund_id || '-no-answer'
    from public.list_refunds_needing_support() l
    where l.reason = 'no_answer'
    on conflict (idempotency_key) do nothing
    returning idempotency_key
  )
  select substr(t.idempotency_key, 8, 36)::uuid from told t;
$$;

revoke execute on function public.notify_unanswered_refunds() from public, anon, authenticated;
grant execute on function public.notify_unanswered_refunds() to service_role;
