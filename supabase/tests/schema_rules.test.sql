-- Rules every table must follow, so a table added later cannot miss them.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path = public, extensions;
select plan(5);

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

select * from finish();
rollback;
