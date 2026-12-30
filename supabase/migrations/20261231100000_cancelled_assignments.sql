-- An assignment that ended because its order was cancelled. completed means the
-- driver delivered.
alter table public.driver_assignments
  drop constraint driver_assignments_status_check,
  add constraint driver_assignments_status_check
    check (status in ('active', 'dropped_out', 'completed', 'cancelled'));
