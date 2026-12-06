# ADR 0020: Accessibility of the web UI's interactive states

Status: accepted
Date: 2026-12-06

## Context

The automated audit (ADR 0008) checks every web screen with axe as it is
first rendered. Nothing that changes after load had been audited (ADR 0004):
htmx swaps, polling, error fragments, announcements and the upload queue.
DESIGN.md §13 asks us to "verify focus, keyboard navigation and announced
status/error changes after fragment updates" (libarrie#17).

This is what the audit of those states found in the code:

| State | Finding |
| --- | --- |
| Errors after an `outerHTML` swap (create notebook, transcript conflict, restore) | Never focused or announced. `app.js` searched the *removed* element (`detail.target`); htmx 2.0.11 fires `afterSettle` on the new elements |
| Create, Save transcript, Mark as blank, Restore, Load more | The swap removes the focused control, so focus falls to `<body>` |
| Create notebook error (limit reached, blank name) | The form comes back empty (WCAG 2.2 3.3.7), and the field isn't linked to the error |
| Success and info messages | `role="alert"`, so `app.js` pulls focus to messages such as "Showing exact-word matches only" |
| Search results | Swapped into an `aria-live` container: the whole list is read, or nothing |
| Page status poll (3 s), export poll (5 s) | Changes are silent. During an export poll, focus on a download link is lost every 5 s |
| Upload queue | Every intermediate state is announced without the file's name. Progress bars are unnamed. The busy button is `disabled` while focused, which drops focus. Upload with no file gives no message |
| Network failure | "Connection lost" is announced again on every failed poll |
| Dialogs and overlays | There are none to fix. Confirmations are full pages (purge, account deletion, role change, moderation), and deferred processing uses the native `window.confirm`. The static audit already renders these pages, but not their error re-renders (a refused role change or block, purge without confirmation), the "sign in again" state, or the notebooks page with a create error |

## Decision

**The server says what things mean; `app.js` applies one small, fixed set of
rules.** No new dependencies, routes, data or API changes. The CSP is
unchanged.

1. **Errors interrupt; other messages don't.** `ui.alert` renders
   `role="alert"` for danger and warning, and `role="status"` for ok and
   info.
2. **Focus after a swap.** `app.js`, on `htmx:afterSettle`, uses the settled
   element and handles each swap once:
   - **Error in the new content:** the first `role="alert"` gets focus. That
     alone is how it is read; it isn't also copied into the announcer.
   - **Focus was inside the swapped element and is now lost:** focus moves
     to the new content's first status message. Failing that, its first
     focusable element. Failing that, the content itself.
   - **Focus was elsewhere:** focus doesn't move, except to a new error
     alert. Polling therefore moves focus only when a poll returns an
     error.

   htmx fires `afterSettle` once per new element. `app.js` gathers all of a
   swap's new elements and applies these rules once.

   Controls that should keep focus carry a stable `id`, and htmx then
   restores focus to the replacement:
   - the Create button and the name field;
   - both transcript buttons;
   - export download links.
3. **One live region.** All announcements go through the existing
   `#announcer`. Swapped containers are no longer live regions (`#results`
   and the upload queues lose `aria-live`). The announcements are:
   - **From the server** (`HX-Trigger: libarrie:announce`, fixed text or
     counts only, never user text):
     - "Notebook created.";
     - the search result count ("No matching pages found.", "1 matching
       page", "N matching pages");
     - "Transcript saved." and "Marked as a blank page.".
   - **From polled regions:** they carry a `data-announce` summary:
     - the page status: "Status: Reading handwriting";
     - the export list: "Preparing your export.", "Your export is ready to
       download." or "Your export could not be completed.".

     `app.js` announces it only when it changes, never on page load.
   - **From uploads:** `upload.js` announces each file's final outcome once,
     with its label, for example "p1.png (page 1): Uploaded; processing".
     This applies to uploads the user started on this page. Uploads
     recovered after a reload, and intermediate states, update visibly but
     are not announced.
   - **Network failure:** announced once per outage.
4. **Errors keep the user's work.** A failed create keeps:
   - the name, description, color and privacy;
   - the extra options opened if any of them were set.

   The name field points to the error (`aria-describedby`) and is marked
   `aria-invalid` when the submitted name breaks the 1–200 character rule.
   The web layer checks the user's own input, so the API's error payload is
   unchanged. The message becomes "Enter a name of 1–200 characters."
5. **Upload controls.**
   - Progress bars are named "Upload progress, <file>".
   - The busy Upload button is `aria-disabled` and stays focusable; extra
     clicks are ignored.
   - Upload with no file shows a visible error that the file input
     references, then focuses the input.
6. **No custom dialogs.** The full-page confirmations and `window.confirm`
   stay. Any future overlay must use the native `<dialog>` with
   `showModal()`, close on Escape, return focus to its opener, and have its
   open state audited.
7. **Tests guard all of this:**
   - **Live browser tests** (`clients/web/tests/interactive.spec.ts`):
     - drive:
       - notebook create (success, limit, invalid name);
       - notebook restore (success and error) and page restore;
       - the batch uploader (busy, error, recovery) and the replacement
         uploader (busy, outcome);
       - transcript save, blank and conflict;
       - search;
     - assert focus and announcements;
     - run axe (WCAG 2.2 A/AA) on the page after each swap, in light and
       dark.
   - **Contract tests** (`clients/web/tests/app-contract.spec.ts`): run the
     `app.js` rules deterministically against the vendored htmx, on fixture
     pages served with the production CSP. They cover polling, Load more,
     multi-node error pages, same-id restore and network errors.
   - **Server tests:** pin the markup: roles, ids, `data-announce`,
     preserved values and `HX-Trigger` text.
   - **Static audit additions:**
     - **Polling states:** a page still processing, and the export list
       while an export is being prepared. The poll returns the same
       server-rendered markup, so this audits what each poll swaps in.
     - **Error states:** a refused role change and block, purge without
       confirmation and with a stale sign-in, and the notebooks page with
       a create error.

## Alternatives

- **Live regions on each swapped container:** rejected. A replaced live
  region is a new node, which screen readers announce unreliably, and a live
  results list is read in full or not at all.
- **The server tells the client where to put focus** (an `HX-Trigger` naming
  a selector): rejected. htmx's id-based restore plus one "focus was lost"
  rule covers every case, without handlers knowing client focus.
- **`autofocus` in fragments:** rejected. Browsers honour it only on page
  load.
- **Modal dialogs for confirmations:** rejected. The full pages work without
  JavaScript, keep URLs, and fit the recent-sign-in rule. A modal would only
  add a focus trap to get wrong.
- **Testing polling only against the live worker:** rejected. The mock
  worker usually finishes before intermediate states can be observed, which
  makes such tests flaky or empty.

## Consequences

- **Covered states:** keyboard and screen-reader users hear outcomes and
  errors, and keep their place, across every htmx interaction the web UI has
  today. CI checks this in both themes.
- **New swaps get the right behaviour by markup.** Return `ui.alert` for
  errors, give a control that should keep focus an `id`, and put
  `data-announce` on anything that polls.
- **Less interruption:** info and success messages no longer interrupt
  screen readers. Errors and warnings still do.
- **htmx pin:** `app.js` depends on two htmx 2.0.11 behaviours (where
  `afterSettle` fires, and restoring focus by id). The contract tests fail
  first if an upgrade changes them.
- **Announcer limit:** two announcements within 50 ms keep only the second.
  Uploads are sequential, so this doesn't occur today.
- **Known gaps:**
  - The reload after processing finishes can cut off an announcement.
    The replacement upload's outcome is announced 1.2 s before its reload,
    which a slow screen reader may not finish.
  - Load more needs 49 pages, more than the test server allows, so it is
    covered by the contract test, not end to end.
  - Polling isn't driven live: the worker's timing is unpredictable. The
    polled markup is audited as snapshots, and `app.js`'s polling rules by
    the contract test.
  - No real screen reader runs in CI. A manual VoiceOver and NVDA pass is a
    recommended follow-up.
