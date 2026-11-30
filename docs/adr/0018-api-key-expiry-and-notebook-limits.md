# ADR 0018: API key expiry and notebook limits

Status: accepted

API keys (ADR 0012) connect an AI agent to `/mcp`. A key used to reach
every notebook in its owner's account, and to work until it was revoked,
so a leaked or forgotten key exposed all of the owner's notes
indefinitely. The owner asked to bound that exposure (libarrie#6): an
expiry chosen when a key is created, and an optional limit to chosen
notebooks, both enforced on every `/mcp` request. Privacy (ADR 0017)
keeps applying inside the limit, and both settings are fixed when the key
is created. The owner dropped a read-only scope: every MCP tool is
read-only already.

## Expiry

- **Choices:** 7, 30 or 90 days, 1 year (365 days), or Never. The create
  form preselects 90 days, and there's no maximum. The server accepts only
  these values. Any other is a form error and creates no key.
- **Counted from creation:** `expires_at` is the creation time plus the
  chosen number of 24-hour days, set in the insert that sets `created_at`.
- **Checked by database time on every request,** in both protocol
  revisions, before any session or tool handling. An expired key gets a
  revoked key's answer: 401 with the `WWW-Authenticate: Bearer` challenge
  and `error="invalid_token"`. No tool runs, and a refused request doesn't
  update `last_used_at`. A session the key opened is refused from the key's
  first request after expiry.
- **Listed until revoked:** an expired key stays in the list, marked
  "Expired" next to its date. It can be revoked, and it counts toward the
  25-key limit. Nothing deletes expired keys on its own.
- **Older keys:** keys that exist before the upgrade never expire. The
  90-day default applies only to keys created after it.

## The notebook limit

- **Choices:** "All notebooks", the default and the old behavior, reaches
  every notebook in the account, including ones created later. Otherwise
  the owner ticks one or more notebooks outside the trash, private ones
  included. A limited key never reaches notebooks created later.
- **Refused choices:** ticking no notebook, or one that doesn't exist,
  belongs to another account or is in the trash, is a form error and
  creates no key. So is "All notebooks" with notebooks ticked: the form
  doesn't silently create the wider key.
- **To a limited key, every other notebook seems not to exist:**
  - `search` returns only hits from its notebooks, with or without the
    `notebook` argument;
  - `get_text` serves only pages in its notebooks;
  - naming another notebook, by name or ID, gives the usual
    unknown-notebook error, which lists only the key's notebooks;
  - a name that one of its notebooks shares with a notebook outside the
    limit isn't reported as ambiguous.
- **Privacy still applies inside the limit.** A hit from a private
  notebook in the limit has no snippet, and `get_text` refuses its pages
  (ADR 0017). There's no per-key override of privacy.
- **Every key can read its owner's identity.** `get_me` returns the
  owner's user ID, name and email address, and the account's ID and
  status, to any valid key: limited or not, and even one that reaches no
  notebook. The settings page says so.
- **Older keys** keep reaching every notebook.
- **Fixed at creation:** nothing changes a key's expiry or limit. To change
  either, the owner creates a new key and revokes the old one.

## Storage

Migration `0003` only expands the schema, so old and new builds can share
it during a rolling deploy (DESIGN.md section 15):

- **`api_keys.expires_at`:** null means never.
- **`api_keys.all_notebooks`,** default true: "every notebook" is this
  flag, never the absence of rows. Existing rows read true.
- **`api_key_notebooks (api_key_id, account_id, notebook_id)`:** one row
  per chosen notebook.
  - Composite foreign keys to `api_keys (account_id, id)` and `notebooks
    (account_id, id)` keep a key's notebooks in its account (DESIGN.md
    section 5).
  - Both cascade, so revoking a key, purging a notebook and purging an
    account clean up without code.
- **`api_keys.create` writes both columns.** Their defaults (never, and
  every notebook) are for older rows and older builds, never for new keys.

A key with `all_notebooks` false and no rows, because all its notebooks
were purged, reaches no notebook. It still authenticates. Its limit never
widens to every notebook.

## Principal and sessions

An API key's MCP principal is `key:` followed by the key's ID. An access
token's stays the bare user ID, which can't start with `key:`. gleam_mcp
binds a 2025-11-25 session to the principal that opened it, and answers
any other principal 404 "Unknown MCP session". So a key's session is
bound to that key: no other key of the same user, and no access token,
can use it, and the key can't use theirs. In the 2026-07-28 protocol each
request carries its own principal.

An access token's session stays bound to its user, so any of the user's
tokens can use it, which token refresh relies on. That's safe only because
tokens have no limit. If tokens ever get scopes, their principal must name
the grant, as `key:` does. Otherwise a narrower token could use a wider
one's session.

## When the limit is read

Every tool call reads the key's user and limit again (`api_keys.access`),
but only while the key exists and hasn't expired. A call from a key
revoked or expired since it authenticated is refused like an
unauthenticated one. So a trash, restore or purge applies from the next
call.

The tools apply the limit where they already apply privacy, so ADR 0017's
"When the flag is read" covers both:

1. **Resolving a `notebook` argument** considers only notebooks the caller
   reaches.
2. **Search candidates** are filtered to the limit in SQL, before they're
   truncated (DESIGN.md section 9). So a limited key gets its best matches
   from its own notebooks. A requested notebook outside the limit leaves
   nothing to search.
3. **The final read:**
   - `search.hit` reads whether the page's current notebook is still in the
     limit, in the statement that reads its private flag, after the
     candidate queries. It drops a hit that has left the limit.
   - `pages.transcript_text` reads the limit in the statement that reads
     the text, before the private flag. A page that moved out of the limit
     is answered like a missing page, which never names the notebook it
     moved to, even a private one.
   - The browse tools (libarrie#7) bind the limit in each read's own
     statement. `list_notebooks` lists through `notebooks.list_within`,
     which also lists the notebooks an unknown-notebook error names, and
     `list_pages` through `pages.list_entries`. So a list never shows a
     notebook or page outside the limit. `get_adjacent_page` binds it in
     `pages.adjacent`'s lookup, then reads the text through
     `pages.transcript_text`. Resolution has already applied the limit
     before that lookup, so its binding there is defense in depth. Keep
     it: it keeps the lookup safe for a caller that skips resolution.

The limit itself is read before the candidate queries. That's safe: it can
only lose notebooks, through a purge, and a purged notebook has no pages
left to match.

Every read point takes the limit as an `api_keys.Notebooks`,
`AllNotebooks` or `OnlyNotebooks(ids)`, so "every notebook" is always
chosen on purpose. Each binds it through `api_keys.notebooks_parameter`,
which gives null only for `AllNotebooks`, so an empty limit can't read as
every notebook.

## Trash and purge

- **Trash:** while a notebook in a key's limit is in the trash, the key
  can't reach it, because the reads already skip trashed notebooks. The key
  list keeps naming it, marked "in trash".
- **Restore:** the key reaches the notebook again.
- **Purge:** the notebook leaves the limit through the cascade. Once all of
  a key's notebooks are purged, the list says "None" for it.

## Choosing notebooks

- **The form lists** the account's notebooks outside the trash, up to 100,
  as other web screens do. Notebooks beyond that can't be chosen; the list
  isn't paginated.
- **Private notebooks** are labeled.
- **Same-named notebooks:** names aren't unique. When another listed
  notebook has the same name, compared trimmed and ignoring case as
  `notebooks.named` does, the form also shows each one's page count and
  creation date. So does the key list, comparing against all of the
  account's notebooks, in the trash or not.
- **Residual risk:** two notebooks can share their page count and creation
  date as well, and then they look the same. Granting the wrong one would
  give an agent the wrong notes. The remedy is to rename one of them in its
  notebook settings before creating the key.
- **No script:** the page runs no script under the CSP (ADR 0004), so
  every checkbox is always shown. A radio, "All notebooks" or "Only the
  notebooks ticked below", keeps "no notebook" from ever meaning "every
  notebook". The export form, by contrast, treats an empty selection as
  everything.

## Rules for future MCP tools

- Every MCP tool or resource sees only the notebooks its caller reaches.
  The `tool` helper in `mcp.gleam` hands each tool a `Caller` that carries
  the limit, never a bare user ID. The tool applies `caller.notebooks`
  wherever it resolves, searches, lists or reads a notebook or page.
- Each new tool needs a test with a limited key, next to its privacy test
  (ADR 0017).
- The browse tools of #7, `list_notebooks`, `list_pages` and
  `get_adjacent_page`, resolve, list and read only within
  `caller.notebooks`.

Comments where `mcp.gleam` registers its tools, and at the pinned tool
list in `mcp_test.gleam`, point here.

## Rolling deploys, rollback and restores

### Older builds refuse new keys

An older build ignores `expires_at` and `api_key_notebooks`. It would serve
a limited key across every notebook and an expired key forever: on old
replicas during a rolling deploy, and everywhere after a rollback.

So keys created from this release on are stored under a tagged hash,
`SHA-256("libarrie-api-key-v2:" <> key)`. This release looks a key up
under both the tagged hash and the plain `SHA-256(key)`. An older build
computes only the plain one, so it never finds a key created since, and
answers 401. Keys from before the upgrade keep the plain hash. They never
expire and reach every notebook, so an older build serves them correctly.
The key format, its displayed prefix and the 25-key limit don't change.

So rolling back past this release needs no `/mcp` block for this feature.
Keys created since the upgrade stop working on the older build, and owners
create new ones there. ADR 0017's block is still needed when going back
past private notebooks.

### Forms that cross versions

The create form posts to `POST /settings/api-keys/create`, a path older
builds don't route.

- **This build's form on an older replica** gets 404 and creates nothing.
  The owner opens the settings page again.
- **An older replica's form on this build** posts to `POST
  /settings/api-keys`. This build creates nothing, whatever the form
  holds. It answers 422 with "This form was out of date, so no key was
  created. Create the key again below." above its own form, which keeps
  the name. The message doesn't say to reload, because that would send
  the POST again, perhaps to an older replica.
- **An older replica's form on an older replica** still creates a key that
  never expires and reaches every notebook. That's what its form offered,
  and the new list shows the key that way.

A later release can drop the old route.

### Sessions during a rollout

A 2025-11-25 session that an API key opened on an older build is bound to
the user ID. On this build the key's principal is `key:<id>`, so the
session gets 404 "Unknown MCP session", and the client initializes a new
one, as the protocol specifies. Routing isn't sticky, so while both builds
serve traffic, these 404s can repeat until the rollout ends. Expect them
during a deploy. They fail closed and stop once every replica runs this
build. Access-token sessions are unaffected.

### The migration

`0003` takes an ACCESS EXCLUSIVE lock on `api_keys` for its `alter`, then
a SHARE ROW EXCLUSIVE lock on `notebooks` for the new table's foreign key.
The first queues `/mcp` authentication and key changes. The second blocks
notebook writes, such as the numbering bump on every upload, but not
reads.

- `lock_timeout = '5s'` caps each wait. The worst case is about 10 seconds
  of queued `/mcp` requests and 5 seconds of queued notebook writes. On a
  timeout the file rolls back, and the Helm migration Job retries it.
- A finishing account purge deletes from `notebooks` and then from
  `api_keys`, the opposite order, so it can deadlock with the migration.
  Postgres aborts one of them: the migration rolls back and is retried, or
  the purge's transaction retries, since a deadlock is a transient error.

### Database restores

- A restore can bring back a key revoked after the recovery point, as ADR
  0017 documents. It can't extend an expiry, because `expires_at` is an
  absolute time.
- Replaying a journaled purge removes the notebook from every limit,
  through the cascade.
- Page moves aren't journaled (ADR 0017). After a restore, a page moved out
  of a key's notebooks after the recovery point is back inside them, and
  the key can read it. So limits rely on ADR 0017's restore procedure, as
  privacy does: `/mcp` stays blocked until owners have re-checked their
  notebooks and moved pages again.

## Out of scope

- Read-only and per-tool scopes, which the owner dropped.
- A per-key override of notebook privacy.
- Changing a key's expiry or limit after creation.
- Deleting expired keys automatically, or not counting them toward the
  limit.
- Warning owners before a key expires.
- Telling an agent its own key's expiry or limit, for example through
  `get_me`.
- Expiry and scopes for OAuth access tokens, which come from the identity
  provider.
- Keys on `/v1` or in the web app (ADR 0012), and managing keys in the
  native apps.
- Journaling key revocation so that restores keep it (#8).

## Verification

- **Expiry:** `mcp_test` covers the form's choices and default, the stored
  expiry for each choice and the new-key card's wording, refused values,
  the key list's Expires column, the refusal of an expired key in both
  protocols with the revoked key's challenge and no `last_used_at` update,
  and expired keys staying listed, counted and revocable.
- **Notebook limit:** `mcp_test` covers the form's notebook choices and
  refused choices, the key list's Notebooks column with same-named
  notebooks and trashed ones, a limited key's search and `get_text`, names,
  IDs and error lists, notebooks created later, a page moved out of the
  limit between lookup and read, sessions bound to the key, and trash,
  restore and purge. It checks that the limit filters search candidates
  before truncation and that an empty limit matches nothing.
- **Upgrades:** `mcp_test` covers a key stored as an older build stored
  it, which authenticates, never expires and reaches every notebook; that
  no new key matches the plain hash; an old form, which creates nothing;
  and the create route's CSRF and Origin checks with an inert notebook
  name.
- **Account purge:** `lifecycle_test` gives a closing account a key limited
  to its notebook. The purge removes the key's notebook row and completes.
- **Accessibility:** the snapshots include the key list with an expired,
  limited key and a private notebook among the form's choices, and the page
  after creating a key. axe-core reported no violations in either theme.
- **Migration on existing data:** `0003` was applied once by hand to a
  scratch database at `0002`, with a key row in place. The key read a null
  `expires_at` and `all_notebooks` true, with no `api_key_notebooks` rows.
