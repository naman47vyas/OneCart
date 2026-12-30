-- The database image creates Supabase's roles without passwords and runs this file at
-- the end of its first start.
\set pgpass `echo "$POSTGRES_PASSWORD"`
alter user postgres with password :'pgpass';
alter user authenticator with password :'pgpass';
alter user supabase_auth_admin with password :'pgpass';

-- Same defaults as the Supabase CLI: a new table or function is closed to the API until
-- a migration grants it. The image alone would open everything.
alter default privileges for role postgres in schema public
  revoke select, insert, update, delete on tables from anon, authenticated, service_role;
alter default privileges for role postgres in schema public
  revoke usage, select on sequences from anon, authenticated, service_role;
alter default privileges for role postgres in schema public
  revoke execute on functions from anon, authenticated, service_role;
