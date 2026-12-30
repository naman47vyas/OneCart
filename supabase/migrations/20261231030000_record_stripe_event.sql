-- Every Stripe webhook goes through here first. Returns true for a new event and
-- false for one we already have, which the caller must then skip.
-- Call it in the same transaction as the handling: if that fails, the event is
-- rolled back too, and Stripe's retry counts as new.
create function public.record_stripe_event(
  p_stripe_event_id  text,
  p_event_type       text,
  p_occurred_at      timestamptz,
  p_stripe_object_id text,
  p_payload          jsonb
) returns boolean
language plpgsql
security definer
set search_path = ''
as $$
begin
  insert into public.stripe_events (stripe_event_id, event_type, occurred_at, stripe_object_id, payload)
  values (p_stripe_event_id, p_event_type, p_occurred_at, p_stripe_object_id, p_payload)
  on conflict (stripe_event_id) do nothing;
  return found;
end;
$$;

revoke execute on function public.record_stripe_event(text, text, timestamptz, text, jsonb)
  from public, anon, authenticated;
grant execute on function public.record_stripe_event(text, text, timestamptz, text, jsonb)
  to service_role;
