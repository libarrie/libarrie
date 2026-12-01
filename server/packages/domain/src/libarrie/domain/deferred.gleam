//// Automatic admission of deferred pages (section 7). Off by default; an
//// account opts in through `PUT /v1/settings`. It uses exactly the
//// `process-deferred` contract: the same per-item checks and capacity
//// admission. Operation IDs are derived from the page and its source, so a
//// repeated or concurrent run never starts two operations for one source.

import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import libarrie/database
import libarrie/domain/context.{type Context}
import libarrie/domain/error.{type AppError, db}
import libarrie/domain/pages
import libarrie/domain/uploads
import youid/uuid

/// Namespace for deterministic deferred-admission operation IDs.
fn namespace() -> uuid.Uuid {
  let assert Ok(ns) = uuid.from_string("9e3c1f62-7a4b-5d8e-a1c2-3b4d5e6f7081")
  ns
}

fn operation_id(page_id: String, revision_id: String) -> String {
  let assert Ok(id) = uuid.v5(namespace(), <<"deferred:", page_id:utf8, ":", revision_id:utf8>>)
  uuid.to_string(id)
}

/// The maintenance step: for opted-in accounts with waiting pages, admit as
/// many as capacity allows. Returns the operations started.
pub fn run(ctx: Context) -> Result(Int, AppError) {
  use accounts <- db(database.query(
    ctx.db,
    "select a.id::text from accounts a
     where a.auto_process_deferred and a.status = 'active'
       and exists (select 1 from pages p where p.account_id = a.id and p.awaiting_processing
                   and p.visibility = 'active')
     order by a.id limit 20",
    [],
    decode.at([0], decode.string),
  ))
  list.try_fold(accounts, 0, fn(started, account_id) {
    use waiting <- result.try(pages.list_awaiting_processing(ctx.db, account_id, 100))
    let items =
      list.filter_map(waiting, fn(page) {
        case page.revision_id {
          Some(revision) -> Ok(uploads.DeferredItem(page.id, revision, operation_id(page.id, revision)))
          None -> Error(Nil)
        }
      })
    case items {
      [] -> Ok(started)
      _ -> {
        use body <- result.try(uploads.process_deferred(ctx, account_id, items))
        let admitted =
          json.parse(json.to_string(body), decode.at(["results"], decode.list(decode.at(["result"], decode.string))))
          |> result.unwrap([])
          |> list.count(fn(r) { r == "admitted" })
        Ok(started + admitted)
      }
    }
  })
}
