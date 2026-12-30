-- Rules every table must follow, so a table added later cannot miss them.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path = public, extensions;
select plan(7);

select is((select count(*)::int from pg_class where relnamespace = 'public'::regnamespace and relkind = 'r'), 24, '24 tables');
select is_empty($$select relname from pg_class
  where relnamespace = 'public'::regnamespace and relkind = 'r' and not relrowsecurity$$, 'RLS is on for every table');
select is_empty($$select c.relname, r.rolname, p.priv
  from pg_class c, (values ('anon'), ('authenticated')) r (rolname),
       (values ('INSERT'), ('UPDATE'), ('DELETE'), ('TRUNCATE')) p (priv)
  where c.relnamespace = 'public'::regnamespace and c.relkind = 'r'
    and (has_table_privilege(r.rolname, c.oid, p.priv)
         or (p.priv in ('INSERT', 'UPDATE') and has_any_column_privilege(r.rolname, c.oid, p.priv)))$$,
  'no client login can write to any table');
select is_empty($$select c.relname from pg_class c
  where c.relnamespace = 'public'::regnamespace and c.relkind = 'r'
    and has_any_column_privilege('anon', c.oid, 'SELECT')$$, 'anon can read no table');
select set_eq($$select tgrelid::regclass::text from pg_trigger where tgname = 'forbid_mutation'$$,
  array['order_events', 'substitutions', 'handover_confirmations', 'deliveries', 'claims', 'notifications',
        'payment_attempts', 'refund_attempts', 'stripe_events', 'ledger_entries'],
  'all ten event tables are append-only');

-- Adding a function clients may call means adding it here on purpose.
select set_eq($$select p.proname::text from pg_proc p
  where p.pronamespace = 'public'::regnamespace and has_function_privilege('authenticated', p.oid, 'EXECUTE')$$,
  array['get_my_shop', 'get_my_deliveries', 'get_my_delivery_items', 'get_claims_on_my_deliveries', 'place_order',
        'respond_to_slice', 'amend_slice', 'answer_confirmation',
        'get_available_orders', 'claim_delivery', 'mark_shop_handover', 'mark_driver_received',
        'drop_out_delivery', 'get_my_order', 'record_delivery', 'record_failed_delivery', 'open_claim', 'cancel_order',
        'get_my_shop_owed', 'get_my_shop_owed_total'],
  'clients can call only these functions');
select is_empty($$select p.proname from pg_proc p
  where p.pronamespace = 'public'::regnamespace and has_function_privilege('anon', p.oid, 'EXECUTE')$$,
  'anon can call no function');

select * from finish();
rollback;
