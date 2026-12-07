# ADR 0020: Private badge and a default for new notebooks

Status: accepted

## Context

ADR 0017 made notebooks private, but left two things out of scope that owners need once they rely on it (libarrie#14):

- **No notebook list shows which notebooks are private.** The only way to tell is to open each notebook's editor.
- **There is no default.** An owner who keeps most notes private has to tick "Private notebook" on every notebook they create. One forgotten tick, and search snippets and MCP `get_text` hand that notebook's text to agents.

This ADR adds both, on the web, iOS and Android:

- a "Private" badge in the notebook lists;
- an account-wide default for whether new notebooks are private, applied when a notebook is created.

The constraints that shape it:

- **Older apps must keep working.** API changes are additive (DESIGN.md section 11, the fixtures README).
- **The badge must not rely on colour.** Status is shown in words, never colour alone (section 13), and the web is audited with axe-core.
- **The native editors always send `private`** (ADR 0017), so a server-side default alone never reaches them.
- **Neither privacy nor this setting is journaled** (#8).

## Decision

### The badge

- **Where:** the notebook lists on the web (`/notebooks`), on iOS and on Android (the Notebooks screen). It reads the `private` field the list already returns. Public notebooks show none. So does a notebook from a server that sends no `private`.
- **What:** the word "Private", never a colour or an icon alone, in each platform's existing badge style:
  - **Web:** the `.badge muted` badge that the API-key form already puts on private notebooks (ADR 0018). One function draws both.
  - **Apps:** a small `PrivateBadge` view, beside `StatusBadge`, with the same look and a lock. It is a sibling, not a special status value, so processing statuses and their "Status: …" label are untouched.
- **How assistive technology reads it:** as part of the notebook's row, not as a status.
  - **Web:** it sits inside the card's link, after the heading. The link reads "Diary Private", and the heading stays the name.
  - **iOS:** it is read as "Private" inside the row's combined accessibility element.
  - **Android:** it has no semantics node of its own, so the row's single TalkBack stop includes it.

  Processing statuses still read "Status: …".
- **Nowhere else:** pickers, the notebook's own page and search results stay as ADR 0017 left them.

### The default

- **Storage:** `accounts.new_notebooks_private`, a boolean, `not null default false`, added by migration `0004`. Existing accounts read false, so nothing changes until an owner turns it on. The migration sets a 5-second `lock_timeout`, as `0002` does.
- **API:** `GET /v1/settings` returns `new_notebooks_private` next to `auto_process_deferred`, and `PUT /v1/settings` sets it.
  - In a `PUT`, an omitted or null key leaves its setting unchanged, so a request that sends one setting never changes the other. Older apps send only `auto_process_deferred`.
  - A value that is not a boolean is a 400 that changes nothing.
  - The settings code moves from `deferred.gleam` into an `account_settings` module that reads and writes both settings.
- **The create rule:** `POST /v1/notebooks` with `private` omitted or null creates a notebook with the account's default. An explicit `private` always wins.
  - The insert reads the default after the account row is locked in the same transaction, so a concurrent settings change applies wholly before or after the create.
  - An idempotent replay returns the notebook as first created.
  - `PATCH /v1/notebooks/{id}` is unchanged: an omitted `private` means no change.
  - This changes one rule of ADR 0017's ("omitted or null is false on create"), and only for accounts that turn the default on.
- **Only a create applies it.** Changing the default changes no existing notebook.
- **One create path:** every way of creating a notebook goes through `notebooks.create`, which is the only one today. A future import, duplicate or starter notebook must use it too, or the default is silently skipped. A test fails if a second `insert into notebooks` appears in the server's sources.
- **Who can change it:** only the account's owner, through `/v1` or the web, with a CSRF check. API keys and MCP tokens never reach `/v1` (ADR 0012, ADR 0017). Changing it does not require a recent sign-in, in either direction, as with the Processing setting. This is deliberate: turning it off makes nothing that is already private readable. It affects only notebooks created afterwards, each of which shows its privacy in the create form and then the badge.

### The clients

- **Web Settings:** a "New notebooks" form with one checkbox, "Make new notebooks private", and a hint. It posts to its own route and changes only this setting, as the Processing form does.
- **Web create form:** its "Private notebook" box starts from the default. The form always says whether the box was shown, so the server reads the box, never the default.
- **Web errors:** if the server cannot read the settings, the Settings and Notebooks pages show an error, rather than unticked boxes that a save would act on.
- **iOS and Android Settings:** a "Make new notebooks private" toggle under the processing toggle.
  - It is shown only once the server's settings include the key, so an older server shows none.
  - A save sends only this setting.
  - A failed save, or one answered without the key (an old replica mid-deploy), puts the toggle back and shows the error. The client library, not the screen, decides that a response without the key is a failure.
- **iOS and Android new-notebook editors:** "New notebook" reads the settings, then opens the editor with its toggle set from the default.
  - While the read runs, the button is disabled.
  - If the read fails, no editor opens, and the error shows on the list. An editor that silently dropped the default could make public a notebook the owner meant to be private.
  - Reading on each tap keeps it current after a change made elsewhere.
  - The decision lives in the client libraries (`LibarrieKit` and Android `core`), not in the screens, so tests cover it: the setting on, the setting off, a server without the key, and a failed read that opens nothing. The screens only open what it returns, or show its error.
  - An existing notebook's editor still starts from its own flag.
- **The hint (all three clients):** the default applies to notebooks created from now on, on the web and in up-to-date apps. Existing notebooks keep their setting. It also says what private does, and that agents can still see a private notebook's name and page numbers.

### Older builds, mixed versions, rollback and restores

- **Older apps with ADR 0017's private toggle** start it off and always send `private`, so their new notebooks are public unless the owner ticks it. Apps from before that toggle omit `private`, so the default applies.
- **During a rolling deploy,** an old replica:
  - creates a public notebook when `private` is omitted;
  - ignores the new key in a `PUT` (the apps report a failed save);
  - answers the web's new route with 404;
  - serves an unticked create form.

  Every one of these fails toward public, the behaviour before this release, and stops once all replicas are upgraded. The badge shows what each notebook got.
- **Rolling back** past this release keeps column `0004`, and older builds ignore it. No `/mcp` block is needed, because a build with private notebooks honours `private`.
  - While rolled back, new notebooks start public whatever the default says, and they stay public after the upgrade returns.
  - So the operator docs (`docs/self-hosting.md` and the Helm README) say to warn owners before going back, and afterwards to have owners who use the default re-check new notebooks by the badge.
- **Restores:** a database restore can bring back an older default (#8). The restore steps in ADR 0017, `docs/self-hosting.md`, `docs/runbooks/r2-storage-and-journal.md` and the Helm README ask owners to re-check it, along with which notebooks are private.

### The contract and the docs

- **The contract:** `contracts/openapi.yaml` documents both settings, the `PUT` rules and the create rule. The `settings` fixture is regenerated, and the apps decode it, as well as a response from an older server.
- **ADR 0017:** its create rule and its out-of-scope list point here.

## Alternatives

- **A per-device default in each app.** It would not reach the web or API callers, and it would differ between an owner's devices.
- **Applying the default in the clients only.** API callers and older apps that omit `private` would ignore the owner's choice.
- **Having the native editors omit `private` for new notebooks,** so the server applies the default. The editor could no longer show a truthful starting state, and ADR 0017 has the editors always send `private`.
- **A colour or lock icon alone for the badge.** It breaks the "never colour alone" rule and the accessibility audit.
- **Applying the default to existing notebooks,** or a bulk "make all private". A setting that silently changes existing notebooks is surprising, and owners can already change each notebook.
- **Advertising the setting in `/v1/client-configuration`.** ADR 0017 declined this for the flag. The settings response's own key says whether the server has it, at the moment it is used.

## Consequences

- **Easier:** owners can see at a glance which notebooks are private, and the owners most at risk of a forgotten tick can make private the default. An account setting covers every client and API callers.
- **Harder:**
  - **Notebook creation has a second input,** the account default, so tests cover `private` omitted, null, true and false under both defaults.
  - **The native "New notebook" makes a request first,** so on a slow network the editor opens after a short delay.
  - **Every future way of creating a notebook must go through `notebooks.create`.**
- **Risks, all failing toward public and documented for operators:**
  - older app builds with the ADR 0017 toggle;
  - an old replica mid-deploy;
  - a rollback;
  - a restore.
- **Not covered by tests:** the iOS and Android screens are compiled but not run by tests yet (#15, #16). Review covers how the rows group the badge for screen readers, the toggles' revert, the "New notebook" button's disabled state, where its error shows, and the one statement that opens the editor. The decisions they rely on (the new notebook's starting privacy, a failed read opening nothing, a save sending only its key, a save without the key failing) are tested in `LibarrieKit` and `core`.
- **Follow-ups:**
  - Saying in the editors' privacy hint and the API-key screen that agents can list a private notebook's name and page numbers (ADR 0017's follow-up).
  - Journaling privacy and this setting (#8).
