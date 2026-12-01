-- A default privacy for new notebooks (libarrie#14, ADR 0019). A create
-- request that omits `private`, or sends null, takes the account's
-- setting. Existing accounts read false, so nothing changes until an
-- owner turns it on. Adding a column with a constant default rewrites
-- nothing, but the alter takes a brief ACCESS EXCLUSIVE lock on
-- accounts, which nearly every request reads. The lock timeout bounds
-- how long requests queue behind it while it waits; on a timeout the
-- file rolls back and migrate can be run again.
set local lock_timeout = '5s';
alter table accounts add column new_notebooks_private boolean not null default false;
