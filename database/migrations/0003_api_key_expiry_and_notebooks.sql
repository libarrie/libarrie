-- API key expiry and notebook limits (libarrie#6, ADR 0018). The schema only
-- expands, so old and new builds can share it during a rolling deploy.
-- Existing keys read a null expires_at and all_notebooks = true, so they
-- never expire and keep reaching every notebook.
--
-- Locks are taken in this order: ACCESS EXCLUSIVE on api_keys for the alter,
-- then SHARE ROW EXCLUSIVE on notebooks for the new table's foreign key. The
-- first queues /mcp authentication and key changes. The second blocks
-- notebook writes, such as the numbering bump on every upload, but not
-- reads. The lock timeout caps each wait, so the worst case is about 10
-- seconds of queued /mcp requests: up to 5 waiting for api_keys, then up to
-- 5 holding it while waiting for notebooks. On a timeout the file rolls
-- back and migrate can be run again. A finishing account purge deletes from
-- notebooks and then from api_keys, the opposite order, so it can deadlock
-- with this file. Postgres then aborts one of them: this file rolls back and
-- the migration is retried, or the purge's transaction retries.
set local lock_timeout = '5s';

-- A null expires_at means the key never expires. all_notebooks = true means
-- every notebook in the account, now and later. false limits the key to its
-- api_key_notebooks rows, and with no rows the key reaches no notebook.
alter table api_keys
  add column expires_at timestamptz,
  add column all_notebooks boolean not null default true,
  add constraint api_keys_account_id_id_key unique (account_id, id);

-- The notebooks a limited key reaches. The composite foreign keys keep them
-- in the key's account. The cascades drop a row when its key is revoked or
-- its notebook is purged, so a purged notebook leaves every limit.
create table api_key_notebooks (
  api_key_id uuid not null,
  account_id uuid not null,
  notebook_id uuid not null,
  primary key (api_key_id, notebook_id),
  foreign key (account_id, api_key_id) references api_keys (account_id, id) on delete cascade,
  foreign key (account_id, notebook_id) references notebooks (account_id, id) on delete cascade
);
-- So the cascade from a notebook purge doesn't scan the table.
create index api_key_notebooks_notebook on api_key_notebooks (account_id, notebook_id);
