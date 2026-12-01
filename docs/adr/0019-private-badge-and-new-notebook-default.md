# ADR 0019: Private badge and a default for new notebooks

Status: accepted

ADR 0017 made notebooks private, but left two things owners need once they
rely on it out of scope. No notebook list showed which notebooks are
private, so the only way to tell was to open a notebook's editor. And an
owner who keeps most notes private had to tick "Private notebook" for every
notebook they created: one forgotten tick, and search snippets and MCP
`get_text` hand that notebook's text to agents. libarrie#14 adds both, on
the web, iOS and Android: a "Private" badge in the notebook lists, and an
account-wide default, applied when a notebook is created.

## The badge

- **Where:** the notebook lists on the web (`/notebooks`) and in the iOS
  and Android apps (the Notebooks screen). It comes from the `private`
  field the list already returns. Public notebooks show none, and so does
  a notebook from a server older than private notebooks, which sends no
  `private`.
- **Style:** a word, never a color or an icon alone.
  - **Web:** `.badge muted`, the badge the API-key form already puts on
    private notebooks (ADR 0018). One function draws both.
  - **Apps:** `StatusBadge`'s style with a lock, in a second form for a
    badge that isn't a processing status.
- **Assistive technology reads it with the row's name,** not as a
  processing status:
  - **Web:** it is inside the card's link, after the heading. The link
    reads "Diary Private", and the heading stays the name.
  - **iOS:** it is read as the word alone, inside the row's combined
    accessibility element: "Diary, Private, …".
  - **Android:** it has no semantics node of its own, so the list item's
    `clickable` merges the word into the row's one TalkBack stop. A
    processing status keeps its own stop, read as "Status: …".
- **Nowhere else:** not in pickers and selections, on the notebook's own
  page or in search results, which ADR 0017 leaves unmarked on purpose.

## The default

- **Storage:** `accounts.new_notebooks_private`, a boolean that defaults
  to false (`database/migrations/0004_new_notebooks_private.sql`).
  Existing accounts read false, so nothing changes until an owner turns
  it on.
- **API:** `GET /v1/settings` returns it next to `auto_process_deferred`,
  and `PUT /v1/settings` sets it. In a `PUT`, an omitted or null key
  leaves its setting unchanged, so a request that sends one setting never
  changes the other. A value that isn't a boolean is a 400 that changes
  nothing.
- **The create rule:** `POST /v1/notebooks` with `private` omitted or null
  creates a notebook with the account's default. An explicit `private`
  always wins.
  - `notebooks.create` reads the default in its insert, after
    `accounts.lock_active` has locked the account row in the same
    transaction. A settings change also updates that row, so it applies
    wholly before or wholly after a create.
  - An idempotent replay returns the notebook as it was first created.
  - `PATCH /v1/notebooks/{id}` is unchanged: an omitted `private` is no
    change.
- **No existing notebook changes** when the default changes. Only a create
  applies it.
- **An account setting,** so it applies on every client, and to API
  callers that omit `private`.
- **One create path, as a rule:** every path that creates a notebook goes
  through `notebooks.create`, which applies the default. A later path that
  inserted notebooks directly, such as an import, a "duplicate notebook"
  action or a starter notebook at sign-up, would silently skip it. The
  comment on `create` says so.
- **The Settings hint** says that the default applies to notebooks created
  from then on, on the web and in up-to-date apps, and what private does.
  It also says that agents can still see a private notebook's name and
  page numbers. The editors' privacy hint and the text where an owner
  creates an API key still don't, which ADR 0017 leaves to a follow-up.

## Clients

- **Web:**
  - Settings has a "New notebooks" form with one checkbox. It posts to
    `POST /settings/new-notebooks`, which checks the CSRF token and Origin
    and, like Processing, changes only its own setting.
  - The create form's "Private notebook" checkbox starts from the default.
    The form always posts `private_shown`, so the server reads the box, and
    without this the default would never reach notebooks created on the
    web.
  - The Settings page shows an error page when it can't read the settings,
    instead of an unticked processing box that the next save would turn
    off.
- **iOS and Android settings:** a "Make new notebooks private" toggle
  under the processing one, shown once `GET /v1/settings` returns the key,
  so a server too old to send it shows none. A save sends only this
  setting. A failed save, or one answered without the key, puts the toggle
  back and shows the error. iOS now shows such errors on the Settings
  screen itself, as Android already did.
- **iOS and Android new-notebook editors:** ADR 0017 makes the native
  editors always send `private`, so the server's rule never reaches them.
  - Tapping "New notebook" reads `GET /v1/settings` and opens the editor
    with its toggle set from `new_notebooks_private`. A response without
    the key starts it off, which the editor shows.
  - If the read fails, no editor opens, and the error shows at the top of
    the list. An editor that dropped the default could make public a
    notebook the owner meant to be private, and creating needs the server
    anyway.
  - The button is disabled while the read runs. A tap while an editor is
    open or opening does nothing, so it can't replace one the owner is
    typing in.
  - Reading on each tap, rather than with the list, keeps the toggle
    current after a change in Settings or on another device.
  - Each app's editor has one constructor for an existing notebook and one
    for a new notebook that takes the default, so no caller can open a new
    notebook's editor without stating it.
- **Existing notebooks' editors** are unchanged: they start from the saved
  flag and always send it.
- **Where the rules live:** on `ServerSettings`, in `LibarrieKit` and
  `core`, where tests reach them. The starting value reads a missing key as
  off, and `savedNewNotebooksPrivate()` throws for a response without the
  key, with the message the toggle shows.

## Older builds and mixed versions

- **Older app builds:**
  - **With ADR 0017's private toggle** (iOS since `035c407`, Android since
    `afb64fa`): they start the toggle off and always send `private`. Their
    new notebooks are public whatever the default is, unless the owner
    ticks the box. That is why the Settings hint says "up-to-date apps".
  - **From before the toggle:** they omit `private`, so the default applies
    to their new notebooks. That errs toward private.
- **An older replica's web create form** posts `private_shown` with its box
  unticked, so it creates a public notebook.
- **During a rolling deploy,** an old replica:
  - creates a public notebook for an API request that omits `private`;
  - ignores the new key in a `PUT`, which the apps report as a failed save;
  - answers `POST /settings/new-notebooks` with 404, and nothing changes;
  - answers a new app's `GET /v1/settings` without the key, even for an
    owner who has already turned the default on through a new replica.
    That editor starts with its toggle off, which it shows.

  All of these fail toward public, the behavior before this release, and
  they stop once every replica runs it. A notebook created meanwhile keeps
  the privacy it got, and the badge shows it.
- **A new app on an older server** shows no toggle, and its editor starts
  off.

## Rolling back past this release

- **Needs no `/mcp` block of its own.** A build with private notebooks
  honors `private`, so every notebook that is private stays private. Going
  back past private notebooks still needs ADR 0017's block. The column
  stays, so the default returns with the upgrade.
- **New notebooks start public** whatever the default says.
  - On the web nothing says so. The older create form leaves "Private
    notebook" unticked inside the collapsed "Description, color and
    privacy", so the Create button alone makes a public notebook. That
    build has no badge and no "New notebooks" setting.
  - API callers that omit `private` get public notebooks too, and the
    apps' editors show their toggle off.
- **Those notebooks stay public** after the upgrade returns, because the
  default never changes an existing notebook. Agents can then read their
  pages through `search` snippets and `get_text`.
- **So the operator's step:** before going back, tell owners that new
  notebooks will start public, so they tick "Private notebook" themselves.
  Once this release is back, ask owners who turned the default on to
  re-check the notebooks they created in between: those without the
  "Private" badge are public. The upgrade sections of
  `docs/self-hosting.md` and the Helm README say so.

## Database restores

Like the flag, the default isn't journaled (#8). A restore can bring back
an older value, and notebooks created afterwards take it. So ADR 0017's
restore procedure, and the restore steps in `docs/self-hosting.md`,
`docs/runbooks/r2-storage-and-journal.md` and the Helm README, ask owners
to re-check their default for new notebooks along with which notebooks are
private.

## The changed contract

This changes one documented rule, ADR 0017's "an omitted or null `private`
is false on create". It changes nothing for an account that leaves the
default off. For one that turns it on, it only makes more notebooks
private, which is what the owner asked for. ADR 0017 now points here.
Responses only gain a key, `new_notebooks_private` in `/v1/settings`, so
this is no departure from DESIGN.md section 3 or 11, or from the fixtures
README.

## Out of scope

- Marking private notebooks anywhere but the three notebook lists: the
  pickers and selections (capture, move page, search filter, exports, an
  API key's notebook choices, which ADR 0018 already labels), the
  notebook's own page and search results.
- Changing existing notebooks when the default changes, or a bulk "make
  all private" action.
- Everything else on ADR 0017's out-of-scope list: hiding the notebook
  name, per-page privacy, privacy per API key, and keeping private
  notebooks out of OCR, indexing or embedding.
- Telling owners, in the editors' privacy hint and where they create an
  API key, that agents can list a private notebook's name and page
  numbers. ADR 0017 leaves that to a follow-up.
- MCP changes: MCP never sets `private` and creates no notebooks.
- Journaling privacy changes, the flag and the default (#8).
- Advertising the setting in `GET /v1/client-configuration` or `/v1/me`,
  as ADR 0017 declined to for the flag. The settings response's own key
  says whether the server has the setting, at the moment it's used.

## Verification

- **Server:** `private_notebooks_test` covers the setting's `GET` and `PUT`
  rules: off by default, set and cleared, omitted or null leaving either
  setting unchanged, and a non-boolean refused. It checks the column's
  type and default. It creates notebooks with `private` omitted, null,
  true and false under both defaults, renames one without `private`, and
  flips both defaults afterwards, which changes no notebook's flag,
  version or `updated_at`.
- **Web:** `web_management_test` covers the badge (in the private
  notebook's link, absent from a public one), the Settings form (the CSRF
  check, each form changing only its own setting, and both boxes in both
  states) and the create form's starting state, with posts as shown,
  unticked and without the control.
- **Accessibility:** the snapshots include the notebook list with a private
  notebook and the Settings page with the new form. axe-core reported no
  violations in either theme.
- **Contract and apps:** `contract_fixtures_test` checks the regenerated
  `settings` fixture, which both apps' fixture tests decode, along with a
  response from an older server. Both apps test that each settings save
  sends only its own key, and that a save answered without the key fails
  with the message. iOS `PresentationTests` and Android `NotebookDraftTest`
  pin the new-notebook editor's starting value under both defaults, an
  existing notebook's, and the request a save sends.
- **Not run by tests:** the app screens. iOS's SwiftUI views and Android's
  `app` module are compiled but not run (#15, #16), so the toolbar's read,
  the toggles' revert and the rows' accessibility grouping were checked by
  review.
- **Migration on existing data:** `0004` was applied once by hand to a
  scratch database at `0003`, with an account row in place. The account
  read `new_notebooks_private = false`, and `migrate` recorded `0004`.
