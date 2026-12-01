//// Account settings, read by `GET /v1/settings` and the web Settings page.
//// Each setting is a column on `accounts`. `auto_process_deferred` admits
//// pages uploaded for later automatically (ADR 0008).
//// `new_notebooks_private` is the privacy a new notebook takes when its
//// create request doesn't choose (ADR 0019).

import gleam/dynamic/decode
import gleam/json
import gleam/option.{type Option, None}
import libarrie/database
import libarrie/domain/context.{type Context}
import libarrie/domain/error.{type AppError, db}

pub type Settings {
  Settings(auto_process_deferred: Bool, new_notebooks_private: Bool)
}

pub fn to_json(settings: Settings) -> json.Json {
  json.object([
    #("auto_process_deferred", json.bool(settings.auto_process_deferred)),
    #("new_notebooks_private", json.bool(settings.new_notebooks_private)),
  ])
}

pub fn get(ctx: Context, account_id: String) -> Result(Settings, AppError) {
  use found <- error.found(database.query_one(
    ctx.db,
    "select auto_process_deferred, new_notebooks_private from accounts where id = $1::uuid",
    [database.text(account_id)],
    {
      use auto_process_deferred <- decode.field(0, decode.bool)
      use new_notebooks_private <- decode.field(1, decode.bool)
      decode.success(Settings(auto_process_deferred:, new_notebooks_private:))
    },
  ))
  Ok(found)
}

/// A `PUT /v1/settings` body. `None`, from an omitted or null key, leaves
/// that setting unchanged, so a request that sends one setting never
/// changes the other.
pub type Change {
  Change(auto_process_deferred: Option(Bool), new_notebooks_private: Option(Bool))
}

/// A value that isn't a boolean fails to decode, which the routes answer
/// with 400.
pub fn change_decoder() -> decode.Decoder(Change) {
  use auto_process_deferred <- decode.optional_field(
    "auto_process_deferred",
    None,
    decode.optional(decode.bool),
  )
  use new_notebooks_private <- decode.optional_field(
    "new_notebooks_private",
    None,
    decode.optional(decode.bool),
  )
  decode.success(Change(auto_process_deferred:, new_notebooks_private:))
}

/// `PUT /v1/settings`. Turning `auto_process_deferred` on admits waiting
/// pages on the next maintenance run (within a minute). Changing
/// `new_notebooks_private` changes no existing notebook. An account that
/// isn't active is left unchanged and gets its current settings back.
pub fn update(ctx: Context, account_id: String, change: Change) -> Result(Settings, AppError) {
  case change {
    Change(auto_process_deferred: None, new_notebooks_private: None) -> get(ctx, account_id)
    _ -> {
      use _ <- db(database.execute(
        ctx.db,
        "update accounts
            set auto_process_deferred = coalesce($2, auto_process_deferred),
                new_notebooks_private = coalesce($3, new_notebooks_private)
          where id = $1::uuid and status = 'active'",
        [
          database.text(account_id),
          database.nullable_bool(change.auto_process_deferred),
          database.nullable_bool(change.new_notebooks_private),
        ],
      ))
      get(ctx, account_id)
    }
  }
}
