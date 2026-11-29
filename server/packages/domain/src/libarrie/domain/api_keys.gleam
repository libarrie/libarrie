//// API keys for the MCP server (ADR 0012). A key stands in for its owner's
//// sign-in on `/mcp` only; it can't reach `/v1` or the web app. Only a
//// SHA-256 hash is stored, so a key is shown once, at creation. Revoking
//// deletes it, and account purge deletes every key of the account.
////
//// The owner fixes two limits when creating a key, and can't change them
//// later (ADR 0018):
//// - **Expiry:** after 7, 30 or 90 days, after 365 days ("1 year"), or never.
////   `/mcp` refuses an expired key exactly as it refuses a revoked one. It
////   stays listed, and counts toward the 25-key limit, until it is revoked.
//// - **Notebooks:** every notebook in the account, now and later, or only the
////   notebooks chosen for it. Privacy (ADR 0017) still applies inside that
////   limit. A chosen notebook in the trash can't be reached until it is
////   restored, and a purged one leaves the limit. A limit never widens to
////   every notebook, even once all its notebooks are gone.
////
//// Keys from before these limits never expire and reach every notebook.
//// Keys created since are stored under a tagged hash. Older builds look keys
//// up by the plain hash and ignore both limits, so they refuse these keys
//// rather than serve them unlimited.

import gleam/bit_array
import gleam/crypto
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import libarrie/database.{type Connection}
import libarrie/domain/accounts.{type Principal}
import libarrie/domain/context.{type Context}
import libarrie/domain/error.{type AppError, db}
import youid/uuid

/// Every key starts with this, so people (and secret scanners) can
/// recognize one.
pub const key_prefix = "lbk_"

const max_keys_per_user = 25

const max_name_length = 100

/// The expiries a key can have, in days from its creation. 365 is "1 year".
pub const expiry_days = [7, 30, 90, 365]

/// The expiry the create form starts with.
pub const default_expiry_days = 90

/// When a new key expires. There is no default: a key that never expires is
/// always chosen on purpose.
pub type Expiry {
  Never
  ExpiresInDays(Int)
}

/// The notebooks a key reaches. Every read point that applies a key's limit
/// takes this type, so "every notebook" is always written out on purpose.
pub type Notebooks {
  /// Every notebook in the account, including ones created later.
  AllNotebooks
  /// Only these notebook IDs. An empty list reaches no notebook; it never
  /// means every notebook.
  OnlyNotebooks(List(String))
}

/// The ID of an authenticated key. A type of its own, so it can't be
/// mistaken for a user ID.
pub type KeyId {
  KeyId(String)
}

/// Whose notes a key reads, and which of their notebooks it reaches.
pub type Access {
  Access(user_id: String, notebooks: Notebooks)
}

pub type ApiKey {
  ApiKey(
    id: String,
    name: String,
    /// The first characters of the key, to tell keys apart.
    prefix: String,
    created_at: String,
    last_used_at: Option(String),
    /// None for a key that never expires.
    expires_at: Option(String),
    /// Past its expiry, by database time.
    expired: Bool,
    /// The notebooks the key is limited to, ordered by name; None for a key
    /// that reaches every notebook.
    limited_to: Option(List(ChosenNotebook)),
  )
}

/// A notebook a limited key reaches, as the key list shows it.
pub type ChosenNotebook {
  ChosenNotebook(
    name: String,
    in_trash: Bool,
    page_count: Int,
    created_at: String,
    /// Whether another of the account's notebooks, in the trash or not, has
    /// the same name, compared as `notebooks.named` does.
    name_repeats: Bool,
  )
}

/// The `uuid[]` parameter for a limit: null only for `AllNotebooks`, and an
/// array, empty or not, for `OnlyNotebooks`. Every read point binds its limit
/// through this, as `$n::uuid[] is null or notebook_id = any($n::uuid[])`, so
/// an empty limit can never read as every notebook.
pub fn notebooks_parameter(notebooks: Notebooks) -> database.Value {
  case notebooks {
    AllNotebooks -> database.null()
    OnlyNotebooks(ids) -> database.text_array(ids)
  }
}

/// Whether a limit reaches a notebook. IDs are compared in lowercase.
pub fn reaches(notebooks: Notebooks, notebook_id: String) -> Bool {
  case notebooks {
    AllNotebooks -> True
    OnlyNotebooks(ids) -> {
      let notebook_id = string.lowercase(notebook_id)
      list.any(ids, fn(id) { string.lowercase(id) == notebook_id })
    }
  }
}

// The chosen notebooks of a limited key include trashed ones, marked, so the
// list shows a notebook that a restore would give back to the key. Only a
// purge removes one, through the cascade.
const select_key = "select k.id::text, k.name, k.prefix, rfc3339(k.created_at),
    rfc3339(k.last_used_at), rfc3339(k.expires_at),
    k.expires_at is not null and k.expires_at <= now(),
    case when k.all_notebooks then null else (
      select coalesce(json_agg(json_build_object(
          'name', n.name,
          'in_trash', n.deleted_at is not null,
          'page_count', (select count(*)::int from pages p
                         where p.notebook_id = n.id and p.visibility = 'active'),
          'created_at', rfc3339(n.created_at),
          'name_repeats', exists (select 1 from notebooks o
                                  where o.account_id = n.account_id and o.id <> n.id
                                    and lower(btrim(o.name)) = lower(btrim(n.name))))
        order by n.name, n.id), '[]')::text
      from api_key_notebooks kn
      join notebooks n on n.account_id = kn.account_id and n.id = kn.notebook_id
      where kn.api_key_id = k.id)
    end
  from api_keys k"

fn key_decoder() -> decode.Decoder(ApiKey) {
  use id <- decode.field(0, decode.string)
  use name <- decode.field(1, decode.string)
  use prefix <- decode.field(2, decode.string)
  use created_at <- decode.field(3, decode.string)
  use last_used_at <- decode.field(4, decode.optional(decode.string))
  use expires_at <- decode.field(5, decode.optional(decode.string))
  use expired <- decode.field(6, decode.bool)
  use limited_to <- decode.field(7, decode.optional(chosen_notebooks()))
  decode.success(ApiKey(
    id:,
    name:,
    prefix:,
    created_at:,
    last_used_at:,
    expires_at:,
    expired:,
    limited_to:,
  ))
}

fn chosen_notebooks() -> decode.Decoder(List(ChosenNotebook)) {
  use text <- decode.then(decode.string)
  case json.parse(text, decode.list({
    use name <- decode.field("name", decode.string)
    use in_trash <- decode.field("in_trash", decode.bool)
    use page_count <- decode.field("page_count", decode.int)
    use created_at <- decode.field("created_at", decode.string)
    use name_repeats <- decode.field("name_repeats", decode.bool)
    decode.success(ChosenNotebook(name:, in_trash:, page_count:, created_at:, name_repeats:))
  })) {
    Ok(chosen) -> decode.success(chosen)
    Error(_) -> decode.failure([], "chosen notebooks")
  }
}

pub fn list(conn: Connection, user_id: String) -> Result(List(ApiKey), AppError) {
  use rows <- db(database.query(
    conn,
    select_key <> " where k.user_id = $1::uuid order by k.created_at, k.id",
    [database.text(user_id)],
    key_decoder(),
  ))
  Ok(rows)
}

/// The error for an expiry other than the ones offered.
pub fn invalid_expiry() -> AppError {
  error.unprocessable(
    "Choose when the key expires: in 7, 30 or 90 days, in 1 year, or never.",
  )
}

fn unavailable_notebook() -> AppError {
  error.unprocessable(
    "A notebook you chose doesn't exist or is in the trash. Choose from your notebooks outside the trash.",
  )
}

/// Create a key for the signed-in person. Returns the key itself, which is
/// never retrievable again. Neither `expiry` nor `notebooks` has a value
/// that leaves its limit out, so the caller always chooses both.
pub fn create(
  ctx: Context,
  principal: Principal,
  name: String,
  expiry: Expiry,
  notebooks: Notebooks,
) -> Result(#(ApiKey, String), AppError) {
  let name = string.trim(name)
  use <- error.guard(
    name != "" && string.length(name) <= max_name_length,
    error.unprocessable("Give the key a name of 1 to 100 characters."),
  )
  use days <- result.try(case expiry {
    Never -> Ok(None)
    ExpiresInDays(days) ->
      case list.contains(expiry_days, days) {
        True -> Ok(Some(days))
        False -> Error(invalid_expiry())
      }
  })
  use chosen <- result.try(case notebooks {
    AllNotebooks -> Ok(None)
    OnlyNotebooks([]) ->
      Error(error.unprocessable(
        "Choose at least one notebook for the key, or choose All notebooks.",
      ))
    OnlyNotebooks(ids) ->
      case list.all(ids, context.is_uuid) {
        True -> Ok(Some(ids |> list.map(string.lowercase) |> list.unique))
        False -> Error(unavailable_notebook())
      }
  })
  use <- error.guard(
    accounts.can_read(principal),
    error.new(403, "account_inactive", "This account can't create API keys."),
  )
  context.transaction(ctx, fn(tx) {
    // Serialize per user so the limit holds under concurrent requests.
    use _ <- db(database.execute(
      tx,
      "select 1 from users where id = $1::uuid for update",
      [database.text(principal.user_id)],
    ))
    // Expired keys count too, until they're revoked.
    use count <- db(database.query_one(
      tx,
      "select count(*)::int from api_keys where user_id = $1::uuid",
      [database.text(principal.user_id)],
      decode.at([0], decode.int),
    ))
    use <- error.guard(
      option.unwrap(count, 0) < max_keys_per_user,
      error.new(
        409,
        "too_many_api_keys",
        "You have the maximum of 25 API keys. Revoke one you no longer use.",
      ),
    )
    let key = new_key()
    let id = uuid.v7_string()
    let prefix = string.slice(key, 0, string.length(key_prefix) + 6)
    // Both limits are written out: the columns' defaults (never, and every
    // notebook) are for keys from before them and for older builds. The
    // expiry counts from created_at's own transaction time, and a null day
    // count stores a null expiry, for a key that never expires.
    use _ <- db(database.execute(
      tx,
      "insert into api_keys (id, user_id, account_id, name, prefix, key_hash,
         expires_at, all_notebooks)
       values ($1::uuid, $2::uuid, $3::uuid, $4, $5, $6,
         now() + $7::int * interval '24 hours', $8)",
      [
        database.text(id),
        database.text(principal.user_id),
        database.text(principal.account_id),
        database.text(name),
        database.text(prefix),
        database.bytea(hash(key)),
        database.nullable_int(days),
        database.bool(chosen == None),
      ],
    ))
    use _ <- result.try(case chosen {
      None -> Ok(Nil)
      Some(ids) -> {
        // Only the account's own notebooks outside the trash go in. Fewer
        // rows than IDs means a notebook is missing, another account's or in
        // the trash, and the transaction rolls back, key and all.
        use added <- db(database.execute(
          tx,
          "insert into api_key_notebooks (api_key_id, account_id, notebook_id)
           select $1::uuid, n.account_id, n.id from notebooks n
           where n.account_id = $2::uuid and n.id = any($3::uuid[])
             and n.deleted_at is null and n.purge_requested_at is null",
          [
            database.text(id),
            database.text(principal.account_id),
            database.text_array(ids),
          ],
        ))
        case added == list.length(ids) {
          True -> Ok(Nil)
          False -> Error(unavailable_notebook())
        }
      }
    })
    use created <- error.found(database.query_one(
      tx,
      select_key <> " where k.user_id = $1::uuid and k.id = $2::uuid",
      [database.text(principal.user_id), database.text(id)],
      key_decoder(),
    ))
    Ok(#(created, key))
  })
}

pub fn revoke(ctx: Context, user_id: String, key_id: String) -> Result(Nil, AppError) {
  use key_id <- context.require_uuid(key_id)
  use deleted <- db(database.query_one(
    ctx.db,
    "delete from api_keys where user_id = $1::uuid and id = $2::uuid returning 1",
    [database.text(user_id), database.text(key_id)],
    decode.at([0], decode.int),
  ))
  case deleted {
    Some(_) -> Ok(Nil)
    None -> Error(error.not_found())
  }
}

/// The key's own ID, not its user's, so that `/mcp` can apply the key's
/// limit and bind sessions to the key. `None` for an unknown, revoked or
/// expired key. Records when the key was last used (at most once a minute),
/// never on a refused request.
pub fn authenticate(conn: Connection, key: String) -> Result(Option(KeyId), AppError) {
  case string.starts_with(key, key_prefix) {
    False -> Ok(None)
    True -> {
      // Keys from before ADR 0018 are stored under the plain hash.
      use id <- db(database.query_one(
        conn,
        "select id::text from api_keys
         where key_hash in ($1, $2) and (expires_at is null or expires_at > now())",
        [database.bytea(hash(key)), database.bytea(legacy_hash(key))],
        decode.at([0], decode.string),
      ))
      case id {
        None -> Ok(None)
        Some(id) -> {
          use _ <- db(database.execute(
            conn,
            "update api_keys set last_used_at = now()
             where id = $1::uuid and (expires_at is null or expires_at > now())
               and (last_used_at is null or last_used_at < now() - interval '1 minute')",
            [database.text(id)],
          ))
          Ok(Some(KeyId(id)))
        }
      }
    }
  }
}

/// Whose notes a key reads and which notebooks it reaches, or `None` once
/// the key is revoked or expired. Read on every tool call, so a trash,
/// restore or purge applies from the next call.
pub fn access(conn: Connection, key_id: KeyId) -> Result(Option(Access), AppError) {
  let KeyId(id) = key_id
  use row <- db(database.query_one(
    conn,
    "select k.user_id::text, k.all_notebooks,
       array(select kn.notebook_id::text from api_key_notebooks kn
             where kn.api_key_id = k.id order by kn.notebook_id)
     from api_keys k
     where k.id = $1::uuid and (k.expires_at is null or k.expires_at > now())",
    [database.text(id)],
    {
      use user_id <- decode.field(0, decode.string)
      use all_notebooks <- decode.field(1, decode.bool)
      use notebook_ids <- decode.field(2, decode.list(decode.string))
      decode.success(Access(user_id:, notebooks: case all_notebooks {
        True -> AllNotebooks
        False -> OnlyNotebooks(notebook_ids)
      }))
    },
  ))
  Ok(row)
}

fn new_key() -> String {
  key_prefix
  <> {
    crypto.strong_random_bytes(32)
    |> bit_array.base64_url_encode(False)
  }
}

/// How keys are stored since ADR 0018. Older builds compute only
/// `legacy_hash`, so they never find these keys and refuse them.
fn hash(key: String) -> BitArray {
  crypto.hash(crypto.Sha256, bit_array.from_string("libarrie-api-key-v2:" <> key))
}

/// How keys from before ADR 0018 are stored. They never expire and reach
/// every notebook, so older builds serve them correctly.
fn legacy_hash(key: String) -> BitArray {
  crypto.hash(crypto.Sha256, bit_array.from_string(key))
}

/// Whether a bearer token looks like an API key rather than an access token.
pub fn is_api_key(token: String) -> Bool {
  string.starts_with(token, key_prefix)
}
