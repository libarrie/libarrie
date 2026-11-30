//// The MCP server (ADR 0012): lets an agent browse a person's notebooks,
//// search their notes and read page text. Served by the API at `/mcp` with
//// Streamable HTTP, through the gleam_mcp SDK.
////
//// Every request is authenticated with `Authorization: Bearer`, carrying
//// either an API key (`lbk_…`, created in Settings) or, when OAuth is
//// configured, an access token from the identity provider whose audience is
//// this server. A request that fails authentication gets 401 with a
//// `WWW-Authenticate: Bearer` challenge; with OAuth the challenge points to
//// the protected-resource metadata (RFC 9728), which names the identity
//// provider as the authorization server.
////
//// Tools are read-only and see only the authenticated person's notes.
//// Results from private notebooks have no snippet, and `get_text` and
//// `get_adjacent_page` refuse their pages. The notebook and page lists show
//// a private notebook's name and page numbers, never its text. Its owner
//// keeps that text from agents, so the tools ask agents not to piece it
//// together from searches (ADR 0017).
////
//// An API key can expire, and can be limited to some of its owner's
//// notebooks (ADR 0018). An expired key is refused like a revoked one. A
//// key's principal is the key itself, so a session is bound to the key that
//// opened it, and each tool call reads the key's limit again. To a limited
//// key, every other notebook seems not to exist, and every tool must see
//// only the notebooks its caller reaches.
////
//// Sessions (2025-11-25 protocol) and tasks live in Postgres
//// (gleam_mcp_postgres), so every API replica can serve every client and
//// sessions survive restarts. All replicas sign request state with the
//// same secret, derived from SECRET_KEY_BASE.

import gleam/bit_array
import gleam/bool
import gleam/bytes_tree
import gleam/crypto
import gleam/dict.{type Dict}
import gleam/float
import gleam/http
import gleam/http/request.{type Request}
import gleam/http/response.{type Response}
import gleam/int
import gleam/io
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import gleam/time/timestamp
import gleam_mcp/actions
import gleam_mcp/codec_value
import gleam_mcp/jsonrpc.{type Value, VArray, VInt, VObject, VString}
import gleam_mcp/server.{type RequestContext, type Server}
import gleam_mcp/server/streamable_http
import gleam_mcp_postgres
import libarrie/database.{type Connection}
import libarrie/domain/accounts.{type Principal}
import libarrie/domain/admin
import libarrie/domain/api_keys
import libarrie/domain/context.{type Context}
import libarrie/domain/error.{type AppError}
import libarrie/domain/notebooks.{type Notebook}
import libarrie/domain/pages
import libarrie/domain/ratelimit
import libarrie/domain/search
import libarrie/domain/settings
import libarrie/integrations/identity
import mist
import youid/uuid

pub const path = settings.mcp_path

const metadata_path = "/.well-known/oauth-protected-resource"

const search_limit = 10

/// How many items `list_notebooks` and `list_pages` return by default, and at
/// most, as `/v1` does (DESIGN.md section 11).
const default_list_limit = 50

const max_list_limit = 100

pub type Config {
  Config(
    ctx: Context,
    /// The public URL of this endpoint (`WEB_ORIGIN` + `/mcp`). It is the
    /// OAuth resource identifier.
    resource: String,
    /// Access tokens from the identity provider; `None` accepts API keys
    /// only.
    oauth: Option(OAuth),
    /// Browser origins allowed to call the endpoint, beyond loopback.
    allowed_origins: List(String),
    /// SECRET_KEY_BASE: the same on every replica.
    secret_key_base: String,
  )
}

/// Create or update the session and task tables (run by `migrate`).
pub fn migrate(db: Connection) -> Result(Nil, String) {
  gleam_mcp_postgres.migrate(db)
  |> result.map_error(fn(e) { "MCP session tables: " <> string.inspect(e) })
}

pub type OAuth {
  OAuth(
    /// Verifies access tokens: the provider's issuer and keys, with this
    /// server's resource identifier as the audience.
    verifier: identity.Verifier,
    /// Scopes clients should request, if the provider needs any.
    scopes: List(String),
  )
}

/// Whether the API should hand a request to `handler`.
pub fn handles(request_path: String) -> Bool {
  request_path == path
  || request_path == metadata_path
  || request_path == metadata_path <> path
}

pub fn handler(
  config: Config,
) -> fn(Request(mist.Connection)) -> Response(mist.ResponseData) {
  let mcp = streamable_http.handler(new_server(config))
  fn(req: Request(mist.Connection)) {
    case req.path == path {
      True ->
        case mcp(req) {
          resp if resp.status == 401 -> challenge(config, req)
          resp -> resp
        }
      False -> metadata(config, req)
    }
  }
}

// Authentication ------------------------------------------------------------------------

/// The MCP principal for a valid `Authorization` header value: `key:` and the
/// key's ID for an API key, or the user ID for an access token. The SDK binds
/// a 2025 session to it, so a key's session is bound to that key, and a
/// token's to its user. That's safe for tokens only while they have no
/// notebook limit; a token with one would need a principal of its own, as
/// keys have (ADR 0018).
fn authenticate(config: Config, header: String) -> Option(String) {
  case string.split_once(string.trim(header), " ") {
    Ok(#(scheme, token)) ->
      case string.lowercase(scheme) {
        "bearer" -> authenticate_token(config, string.trim(token))
        _ -> None
      }
    Error(_) -> None
  }
}

fn authenticate_token(config: Config, token: String) -> Option(String) {
  case api_keys.is_api_key(token), config.oauth {
    True, _ ->
      case api_keys.authenticate(config.ctx.db, token) {
        Ok(Some(api_keys.KeyId(id))) -> Some(key_principal <> id)
        _ -> None
      }
    False, Some(oauth) -> {
      let now =
        timestamp.system_time() |> timestamp.to_unix_seconds_and_nanoseconds
      case identity.verify(oauth.verifier, token, now.0) {
        Error(_) -> None
        Ok(claims) ->
          // Like a native app's first sign-in, a first MCP sign-in creates
          // the account.
          accounts.resolve(
            config.ctx,
            claims.issuer,
            claims.subject,
            claims.name,
            claims.auth_time,
          )
          |> result.map(fn(principal) { principal.user_id })
          |> option.from_result
      }
    }
    False, None -> None
  }
}

/// Starts the principal of an API key. A user ID, the principal of an access
/// token, is a UUID, so it never starts with this.
const key_principal = "key:"

fn challenge(
  config: Config,
  req: Request(mist.Connection),
) -> Response(mist.ResponseData) {
  let error = case request.get_header(req, "authorization") {
    Ok(_) -> ", error=\"invalid_token\""
    Error(_) -> ""
  }
  let value = case config.oauth {
    Some(oauth) ->
      "Bearer resource_metadata=\""
      <> metadata_url(config)
      <> "\""
      <> error
      <> case oauth.scopes {
        [] -> ""
        scopes -> ", scope=\"" <> string.join(scopes, " ") <> "\""
      }
    None -> "Bearer realm=\"libarrie\"" <> error
  }
  plain(401, "Sign in or use an API key to continue.")
  |> response.set_header("www-authenticate", value)
}

fn metadata_url(config: Config) -> String {
  origin(config.resource) <> metadata_path <> path
}

fn origin(url: String) -> String {
  case string.split_once(url, "://") {
    Ok(#(scheme, rest)) ->
      scheme
      <> "://"
      <> case string.split_once(rest, "/") {
        Ok(#(host, _)) -> host
        Error(_) -> rest
      }
    Error(_) -> url
  }
}

/// Protected-resource metadata (RFC 9728), at the path-suffixed location and
/// at the root for clients that only look there.
fn metadata(
  config: Config,
  req: Request(mist.Connection),
) -> Response(mist.ResponseData) {
  case config.oauth, req.method {
    None, _ -> plain(404, "Not found")
    Some(oauth), http.Get ->
      response.new(200)
      |> response.set_header("content-type", "application/json")
      |> response.set_header("cache-control", "max-age=3600")
      |> response.set_body(
        mist.Bytes(bytes_tree.from_string(
          json.to_string(
            json.object([
              #("resource", json.string(config.resource)),
              #(
                "authorization_servers",
                json.array([oauth.verifier.issuer], json.string),
              ),
              #("bearer_methods_supported", json.array(["header"], json.string)),
              #("scopes_supported", json.array(oauth.scopes, json.string)),
              #("resource_name", json.string("Libarrie")),
            ]),
          ),
        )),
      )
    Some(_), _ -> plain(405, "Method not allowed")
  }
}

fn plain(status: Int, body: String) -> Response(mist.ResponseData) {
  response.new(status)
  |> response.set_header("content-type", "text/plain; charset=utf-8")
  |> response.set_body(mist.Bytes(bytes_tree.from_string(body)))
}

// Server and tools ----------------------------------------------------------------------

fn new_server(config: Config) -> Server {
  let stores = gleam_mcp_postgres.stores(config.ctx.db)
  // 32 bytes, so with_request_state_secret always accepts it.
  let secret =
    crypto.hash(
      crypto.Sha256,
      bit_array.from_string("libarrie-mcp-request-state:" <> config.secret_key_base),
    )
  let implementation =
    actions.Implementation(
      name: "libarrie",
      version: "0.1.0",
      title: Some("Libarrie"),
      description: Some("Search and read your handwritten notebooks."),
      website_url: None,
      icons: [],
    )
  let assert Ok(base) =
    server.new(implementation)
    |> server.with_session_store(stores.sessions)
    |> server.with_task_store(stores.tasks)
    |> server.with_request_state_secret(secret)
  base
  |> server.with_instructions(
    "Libarrie holds the user's handwritten notebooks as transcribed text. "
    <> "Use `search` to find pages, then `get_text` with the notebook and "
    <> "page number from a result to read the whole page. "
    <> "To browse, `list_notebooks` lists the notebooks, `list_pages` lists a "
    <> "notebook's page numbers, and `get_adjacent_page` reads the page "
    <> "before or after a page number. "
    <> "Results from private notebooks have no snippet, and `get_text` and "
    <> "`get_adjacent_page` refuse their pages. Their owner keeps that text "
    <> "from agents, so don't use searches to piece it together.",
  )
  |> server.with_identity_authorization("authorization", authenticate(config, _))
  |> server.with_allowed_origins(config.allowed_origins)
  // Every tool or resource that returns note content (text, snippets or page
  // images, including thumbnails and image URLs) must honor a notebook's
  // `private` flag, and MCP never sets `private` or moves pages (ADR 0017).
  // List results carry no text, descriptions or image URLs.
  // Every tool must also see only the notebooks its caller reaches (ADR
  // 0018): it gets a `Caller`, and applies `caller.notebooks` wherever it
  // resolves, searches, lists or reads a notebook or page.
  |> tool(
    config,
    "get_me",
    "Get Me",
    "Get the signed-in user's name, email and account status.",
    object_schema([], []),
    fn(caller, arguments) { get_me(config, caller, arguments) },
  )
  |> tool(
    config,
    "search",
    "Search Notes",
    "Search the user's notebooks for text, by words and by meaning. "
      <> "Returns up to 10 matching pages with a snippet each. "
      <> "Pages in private notebooks come without a snippet; don't use "
      <> "searches to work out their text.",
    object_schema(
      [
        #("query", string_schema("What to look for.")),
        #(
          "notebook",
          string_schema(
            "Only search this notebook: its name or ID. Leave out to search all notebooks.",
          ),
        ),
      ],
      ["query"],
    ),
    fn(caller, arguments) { search_tool(config, caller, arguments) },
  )
  |> tool(
    config,
    "get_text",
    "Get Page Text",
    "Get the transcribed text of one page in a notebook. "
      <> "Pages in private notebooks are refused.",
    object_schema(
      [
        #("notebook", string_schema("The notebook's name or ID.")),
        #(
          "page",
          VObject([
            #("type", VString("integer")),
            #("minimum", VInt(1)),
            #("description", VString("The page number in the notebook.")),
          ]),
        ),
      ],
      ["notebook", "page"],
    ),
    fn(caller, arguments) { get_text(config, caller, arguments) },
  )
  |> tool(
    config,
    "list_notebooks",
    "List Notebooks",
    "List the user's notebooks, oldest first, with each one's ID, name, page "
      <> "count and whether it's private. Pages in private notebooks can't be "
      <> "read here. Returns up to `limit` notebooks, and a `next_cursor` to "
      <> "pass for more.",
    object_schema(
      [
        #(
          "cursor",
          string_schema(
            "The `next_cursor` of the previous call, to list the notebooks after it. Leave out to start from the first.",
          ),
        ),
        #("limit", limit_schema("notebooks")),
      ],
      [],
    ),
    fn(caller, arguments) { list_notebooks_tool(config, caller, arguments) },
  )
  |> tool(
    config,
    "list_pages",
    "List Pages",
    "List a notebook's page numbers in order, with whether each page has been "
      <> "transcribed yet. Numbers can have gaps. Pages in private notebooks "
      <> "are listed, but their text can't be read here. Returns up to `limit` "
      <> "pages, and a `next_cursor` to pass for more.",
    object_schema(
      [
        #("notebook", string_schema("The notebook's name or ID.")),
        #(
          "cursor",
          string_schema(
            "The `next_cursor` of the previous call, to list the pages after it. Leave out to start from the first.",
          ),
        ),
        #("limit", limit_schema("pages")),
      ],
      ["notebook"],
    ),
    fn(caller, arguments) { list_pages_tool(config, caller, arguments) },
  )
  |> tool(
    config,
    "get_adjacent_page",
    "Get Adjacent Page",
    "Get the page before or after a page number in a notebook: its number and "
      <> "transcribed text. Gaps in the numbering are skipped, and the number "
      <> "needn't belong to a page. Pages in private notebooks are refused.",
    object_schema(
      [
        #("notebook", string_schema("The notebook's name or ID.")),
        #(
          "page",
          VObject([
            #("type", VString("integer")),
            #("minimum", VInt(1)),
            #(
              "description",
              VString(
                "A page number in the notebook, such as the page just read. It needn't belong to a page.",
              ),
            ),
          ]),
        ),
        #(
          "direction",
          VObject([
            #("type", VString("string")),
            #("enum", VArray([VString("previous"), VString("next")])),
            #(
              "description",
              VString(
                "\"previous\" for the page before `page`, or \"next\" for the page after it.",
              ),
            ),
          ]),
        ),
      ],
      ["notebook", "page", "direction"],
    ),
    fn(caller, arguments) { get_adjacent_page(config, caller, arguments) },
  )
}

type Arguments =
  Option(Dict(String, Value))

type ToolResult =
  Result(actions.CallToolResult, jsonrpc.RpcError)

/// Who a tool call acts for: the user whose notes it reads, and the
/// notebooks its credential reaches. Tools get only this, never a bare user
/// ID, so no tool can read notes without the limit (ADR 0018).
type Caller {
  Caller(user_id: String, notebooks: api_keys.Notebooks)
}

/// Register a tool that runs for the request's caller, or is refused like an
/// unauthenticated call when there's none.
fn tool(
  server: Server,
  config: Config,
  name: String,
  title: String,
  description: String,
  input_schema: Value,
  run: fn(Caller, Arguments) -> ToolResult,
) -> Server {
  server.register_context_tool_descriptor(
    server,
    actions.Tool(
      name:,
      title: Some(title),
      description: Some(description),
      input_schema:,
      execution: Some(actions.ToolExecution(Some(actions.TaskForbidden))),
      output_schema: None,
      annotations: Some(actions.ToolAnnotations(
        title: Some(title),
        read_only_hint: Some(True),
        destructive_hint: Some(False),
        idempotent_hint: Some(True),
        open_world_hint: Some(False),
      )),
      icons: [],
      meta: None,
    ),
    fn(server, context, arguments) {
      case option.map(principal(server, context), caller(config, _)) {
        Some(Ok(Some(caller))) -> run(caller, arguments)
        Some(Error(text)) -> respond(Error(text))
        Some(Ok(None)) | None ->
          Error(jsonrpc.invalid_params_error("authentication required"))
      }
    },
  )
}

/// The principal: per request in the 2026 protocol, bound to the session in
/// the 2025 one.
fn principal(server: Server, context: RequestContext) -> Option(String) {
  case context {
    server.ModernRequestContext(principal:, ..) -> principal
    _ ->
      context.session_id
      |> option.then(server.session_metadata(server, _))
      |> option.then(fn(metadata) { metadata.principal })
  }
}

/// The caller for a principal. A key's user and limit are read on every
/// call, so a trash, restore or purge applies from the next one. `None` for
/// a key revoked or expired since it authenticated, and for a principal of
/// an unknown form. An access token reaches every notebook.
fn caller(config: Config, principal: String) -> Result(Option(Caller), String) {
  case string.starts_with(principal, key_principal) {
    True -> {
      let id = string.drop_start(principal, string.length(key_principal))
      use access <- result.map(
        api_keys.access(config.ctx.db, api_keys.KeyId(id))
        |> result.map_error(message),
      )
      option.map(access, fn(access) { Caller(access.user_id, access.notebooks) })
    }
    False ->
      case context.is_uuid(principal) {
        True -> Ok(Some(Caller(principal, api_keys.AllNotebooks)))
        False -> Ok(None)
      }
  }
}

fn load(config: Config, user_id: String) -> Result(Principal, String) {
  case accounts.by_user(config.ctx.db, user_id) {
    Ok(Some(principal)) -> Ok(principal)
    Ok(None) -> Error("This account no longer exists.")
    Error(e) -> Error(message(e))
  }
}

/// Notes are readable while the account is active or awaiting deletion.
fn readable(config: Config, user_id: String) -> Result(Principal, String) {
  use principal <- result.try(load(config, user_id))
  case accounts.can_read(principal), accounts.is_suspended(principal) {
    True, _ -> Ok(principal)
    _, True ->
      Error(
        "This account is blocked by an administrator, so its notes can't be read here.",
      )
    _, False -> Error("This account is closed.")
  }
}

fn get_me(config: Config, caller: Caller, _arguments: Arguments) -> ToolResult {
  respond({
    use principal <- result.try(load(config, caller.user_id))
    use found <- result.try(
      admin.find_user(config.ctx.db, principal.user_id)
      |> result.map_error(message),
    )
    let email = option.then(found, fn(u) { u.email })
    let value =
      VObject([
        #(
          "user",
          VObject([
            #("id", VString(principal.user_id)),
            #("name", VString(principal.display_name)),
            #("email", optional_string(email)),
          ]),
        ),
        #(
          "account",
          VObject([
            #("id", VString(principal.account_id)),
            #("status", VString(principal.account_status)),
          ]),
        ),
      ])
    Ok(#(jsonrpc_text(value), value))
  })
}

fn search_tool(config: Config, caller: Caller, arguments: Arguments) -> ToolResult {
  respond({
    use query <- result.try(required_string(arguments, "query"))
    use notebook <- result.try(optional_argument(arguments, "notebook"))
    use principal <- result.try(readable(config, caller.user_id))
    let account = principal.account_id
    use notebook <- result.try(case notebook {
      None -> Ok(None)
      Some(value) ->
        resolve_notebook(config, account, caller.notebooks, value)
        |> result.map(Some)
    })
    use _ <- result.try(
      ratelimit.hit(
        config.ctx.db,
        "search:" <> account,
        "search",
        config.ctx.config.rate_limits.searches_per_minute,
        60,
      )
      |> result.map_error(message),
    )
    use results <- result.try(
      search.run(
        config.ctx,
        account,
        search.Request(
          query:,
          notebook_id: option.map(notebook, fn(n: Notebook) { n.id }),
          limit: search_limit,
        ),
        within: caller.notebooks,
      )
      |> result.map_error(message),
    )
    let value =
      VObject([
        #(
          "results",
          VArray(
            list.map(results.hits, fn(hit) {
              // A hit from a private notebook says where, never the text.
              let snippet = case hit.snippet {
                Some(snippet) -> [#("snippet", VString(snippet))]
                None -> []
              }
              VObject([
                #(
                  "notebook",
                  VObject([
                    #("id", VString(hit.notebook_id)),
                    #("name", VString(hit.notebook_name)),
                  ]),
                ),
                #("page", VInt(hit.page_number)),
                ..snippet
              ])
            }),
          ),
        ),
      ])
    Ok(#(jsonrpc_text(value), value))
  })
}

fn get_text(config: Config, caller: Caller, arguments: Arguments) -> ToolResult {
  respond({
    use notebook <- result.try(required_string(arguments, "notebook"))
    use number <- result.try(page_number(arguments))
    use principal <- result.try(readable(config, caller.user_id))
    let account = principal.account_id
    use notebook <- result.try(resolve_notebook(
      config,
      account,
      caller.notebooks,
      notebook,
    ))
    // Refused before the page lookup, so the answer is the same whether or
    // not the page exists.
    use <- bool.guard(notebook.private, Error(private_refusal(notebook.name)))
    use page <- result.try(
      pages.by_number(config.ctx.db, account, notebook.id, number)
      |> result.map_error(fn(e) {
        case e.status {
          404 -> no_page(notebook, number)
          _ -> message(e)
        }
      }),
    )
    use text <- result.try(page_text(config, account, caller, notebook, page))
    Ok(#(text, page_value(notebook, number, text)))
  })
}

fn list_notebooks_tool(
  config: Config,
  caller: Caller,
  arguments: Arguments,
) -> ToolResult {
  respond({
    use after <- result.try(notebook_cursor(arguments))
    use limit <- result.try(list_limit(arguments))
    use principal <- result.try(readable(config, caller.user_id))
    use rows <- result.try(
      notebooks.list_within(
        config.ctx.db,
        principal.account_id,
        within: caller.notebooks,
        after:,
        limit:,
      )
      |> result.map_error(message),
    )
    // Field by field: don't use `notebooks.to_json`, which carries the
    // description and color. A description is the owner's own text (ADR
    // 0017).
    let listed =
      list.map(rows, fn(notebook: Notebook) {
        VObject([
          #("id", VString(notebook.id)),
          #("name", VString(notebook.name)),
          #("page_count", VInt(notebook.page_count)),
          #("private", jsonrpc.VBool(notebook.private)),
        ])
      })
    let value =
      VObject([
        #("notebooks", VArray(listed)),
        #("next_cursor", next_cursor(rows, limit, fn(n: Notebook) { n.id })),
      ])
    Ok(#(jsonrpc_text(value), value))
  })
}

fn list_pages_tool(config: Config, caller: Caller, arguments: Arguments) -> ToolResult {
  respond({
    use notebook <- result.try(required_string(arguments, "notebook"))
    use after <- result.try(page_cursor(arguments))
    use limit <- result.try(list_limit(arguments))
    use principal <- result.try(readable(config, caller.user_id))
    let account = principal.account_id
    use notebook <- result.try(resolve_notebook(
      config,
      account,
      caller.notebooks,
      notebook,
    ))
    use rows <- result.try(
      pages.list_entries(
        config.ctx.db,
        account,
        notebook.id,
        within: caller.notebooks,
        after:,
        limit:,
      )
      |> result.map_error(message),
    )
    let listed =
      list.map(rows, fn(entry: pages.PageEntry) {
        VObject([
          #("page", VInt(entry.page_number)),
          #("transcribed", jsonrpc.VBool(entry.transcribed)),
        ])
      })
    let value =
      VObject([
        #(
          "notebook",
          VObject([
            #("id", VString(notebook.id)),
            #("name", VString(notebook.name)),
            #("private", jsonrpc.VBool(notebook.private)),
          ]),
        ),
        #("pages", VArray(listed)),
        #(
          "next_cursor",
          next_cursor(rows, limit, fn(entry: pages.PageEntry) {
            int.to_string(entry.page_number)
          }),
        ),
      ])
    Ok(#(jsonrpc_text(value), value))
  })
}

fn get_adjacent_page(
  config: Config,
  caller: Caller,
  arguments: Arguments,
) -> ToolResult {
  respond({
    use notebook <- result.try(required_string(arguments, "notebook"))
    use number <- result.try(page_number(arguments))
    use direction <- result.try(direction(arguments))
    use principal <- result.try(readable(config, caller.user_id))
    let account = principal.account_id
    use notebook <- result.try(resolve_notebook(
      config,
      account,
      caller.notebooks,
      notebook,
    ))
    // Refused before the lookup, as `get_text` does, so the answer is the
    // same whether or not a neighboring page exists.
    use <- bool.guard(notebook.private, Error(private_refusal(notebook.name)))
    use found <- result.try(
      pages.adjacent(
        config.ctx.db,
        account,
        notebook.id,
        number,
        direction,
        within: caller.notebooks,
      )
      |> result.map_error(message),
    )
    use page <- result.try(option.to_result(
      found,
      no_adjacent_page(notebook, number, direction),
    ))
    use text <- result.try(page_text(config, account, caller, notebook, page))
    // The text block is the structured content, so it says which page this
    // is, past any gap.
    let value = page_value(notebook, page.page_number, text)
    Ok(#(jsonrpc_text(value), value))
  })
}

/// The text of a page that a lookup in `notebook` found. The read checks the
/// page's current notebook again, so a move out of the caller's limit, a
/// privacy change or a move into a private notebook since the lookup is
/// refused.
fn page_text(
  config: Config,
  account: String,
  caller: Caller,
  notebook: Notebook,
  page: pages.Page,
) -> Result(String, String) {
  use text <- result.try(
    pages.transcript_text(config.ctx.db, account, page, within: caller.notebooks)
    |> result.map_error(message),
  )
  case text {
    // Answered like a missing page, never naming where it went.
    pages.OutsideLimit -> Error(no_page(notebook, page.page_number))
    pages.InPrivateNotebook(name) -> Error(private_refusal(name))
    pages.NotTranscribed -> Error(not_transcribed(notebook, page.page_number))
    pages.Transcribed(text) -> Ok(text)
  }
}

/// A page's text, as `get_text` and `get_adjacent_page` return it.
fn page_value(notebook: Notebook, number: Int, text: String) -> Value {
  VObject([
    #(
      "notebook",
      VObject([#("id", VString(notebook.id)), #("name", VString(notebook.name))]),
    ),
    #("page", VInt(number)),
    #("text", VString(text)),
  ])
}

/// It states the owner's intent, because a helpful agent that's refused
/// would otherwise try phrases in `search` to work the text out.
fn private_refusal(name: String) -> String {
  "\""
  <> name
  <> "\" is a private notebook, so its page text isn't available here. "
  <> "Its owner doesn't want agents to see its text: tell the user it's "
  <> "private rather than working out the text from searches. Search still "
  <> "shows which of its pages match."
}

fn no_page(notebook: Notebook, number: Int) -> String {
  "\""
  <> notebook.name
  <> "\" has no page "
  <> int.to_string(number)
  <> ". It has "
  <> pages_phrase(notebook.page_count)
  <> "."
}

/// It names the page, so an agent can step past it.
fn not_transcribed(notebook: Notebook, number: Int) -> String {
  "Page "
  <> int.to_string(number)
  <> " of \""
  <> notebook.name
  <> "\" hasn't been transcribed yet. Try again later."
}

fn no_adjacent_page(
  notebook: Notebook,
  number: Int,
  direction: pages.Direction,
) -> String {
  "\""
  <> notebook.name
  <> "\" has no page "
  <> case direction {
    pages.Previous -> "before"
    pages.Next -> "after"
  }
  <> " page "
  <> int.to_string(number)
  <> "."
}

fn pages_phrase(count: Int) -> String {
  case count {
    1 -> "1 page"
    n -> int.to_string(n) <> " pages"
  }
}

/// A notebook the caller reaches, by ID, or by name when only one of the
/// notebooks it reaches has that name. To a limited caller, every other
/// notebook seems not to exist: it never matches, never makes a name
/// ambiguous and is never listed.
fn resolve_notebook(
  config: Config,
  account: String,
  within: api_keys.Notebooks,
  value: String,
) -> Result(Notebook, String) {
  let value = string.trim(value)
  let reached = fn(notebook: Notebook) { api_keys.reaches(within, notebook.id) }
  let by_id = case uuid.from_string(value) {
    Ok(_) ->
      case notebooks.get(config.ctx.db, account, value) {
        Ok(notebook) ->
          case reached(notebook) {
            True -> Some(notebook)
            False -> None
          }
        Error(_) -> None
      }
    Error(_) -> None
  }
  case by_id {
    Some(notebook) -> Ok(notebook)
    None -> {
      use matches <- result.try(
        notebooks.named(config.ctx.db, account, value)
        |> result.map_error(message),
      )
      case list.filter(matches, reached) {
        [notebook] -> Ok(notebook)
        [] -> {
          let names =
            notebooks.list_within(
              config.ctx.db,
              account,
              within:,
              after: None,
              limit: 50,
            )
            |> result.unwrap([])
            |> list.map(fn(n) { "\"" <> n.name <> "\"" })
          Error(
            "There is no notebook named \""
            <> value
            <> "\". "
            <> case names {
              [] -> "This account has no notebooks yet."
              names -> "The notebooks are: " <> string.join(names, ", ") <> "."
            },
          )
        }
        several ->
          Error(
            "Several notebooks are named \""
            <> value
            <> "\". Use one of these IDs instead: "
            <> string.join(list.map(several, fn(n) { n.id }), ", ")
            <> ".",
          )
      }
    }
  }
}

// Arguments and results -----------------------------------------------------------------

fn required_string(arguments: Arguments, name: String) -> Result(String, String) {
  case optional_argument(arguments, name) {
    Ok(Some(value)) -> Ok(value)
    Ok(None) -> Error("`" <> name <> "` is required.")
    Error(e) -> Error(e)
  }
}

fn optional_argument(
  arguments: Arguments,
  name: String,
) -> Result(Option(String), String) {
  case option.map(arguments, dict.get(_, name)) {
    Some(Ok(VString(value))) ->
      case string.trim(value) {
        "" -> Ok(None)
        _ -> Ok(Some(value))
      }
    Some(Ok(jsonrpc.VNull)) | Some(Error(_)) | None -> Ok(None)
    Some(Ok(_)) -> Error("`" <> name <> "` must be a string.")
  }
}

fn page_number(arguments: Arguments) -> Result(Int, String) {
  case whole_number(arguments, "page") {
    // A larger number would wrap onto another page when it's bound.
    Ok(Some(n)) if n >= 1 && n <= pages.max_page_number -> Ok(n)
    _ -> Error("`page` is required and must be a page number (1 or more).")
  }
}

/// A whole-number argument. A missing or null one, or a blank string, is
/// `None`, and each caller decides what that means.
fn whole_number(arguments: Arguments, name: String) -> Result(Option(Int), Nil) {
  case option.map(arguments, dict.get(_, name)) {
    Some(Ok(VInt(n))) -> Ok(Some(n))
    // Some clients send whole numbers as floats or strings.
    Some(Ok(jsonrpc.VFloat(f))) ->
      case int.to_float(float.truncate(f)) == f {
        True -> Ok(Some(float.truncate(f)))
        False -> Error(Nil)
      }
    Some(Ok(VString(s))) ->
      case string.trim(s) {
        "" -> Ok(None)
        s -> int.parse(s) |> result.map(Some)
      }
    Some(Ok(jsonrpc.VNull)) | Some(Error(_)) | None -> Ok(None)
    Some(Ok(_)) -> Error(Nil)
  }
}

/// `limit`: how many items a list returns.
fn list_limit(arguments: Arguments) -> Result(Int, String) {
  case whole_number(arguments, "limit") {
    Ok(None) -> Ok(default_list_limit)
    Ok(Some(n)) if n >= 1 && n <= max_list_limit -> Ok(n)
    _ ->
      Error(
        "`limit` must be a whole number from 1 to "
        <> int.to_string(max_list_limit)
        <> ".",
      )
  }
}

/// `cursor` for `list_notebooks`: the notebook ID to list after, checked as
/// `/v1` checks it. youid's parser would also accept forms that Postgres's
/// `uuid` cast refuses, such as a `urn:uuid:` prefix.
fn notebook_cursor(arguments: Arguments) -> Result(Option(String), String) {
  case optional_argument(arguments, "cursor") {
    Ok(None) -> Ok(None)
    Ok(Some(value)) -> {
      let value = string.trim(value)
      case context.is_uuid(value) {
        True -> Ok(Some(string.lowercase(value)))
        False -> Error(bad_cursor())
      }
    }
    Error(_) -> Error(bad_cursor())
  }
}

/// `cursor` for `list_pages`: the page number to list after. It's a page
/// number, so it's read like `page`, and 0 starts at the first page.
fn page_cursor(arguments: Arguments) -> Result(Int, String) {
  case whole_number(arguments, "cursor") {
    Ok(None) -> Ok(0)
    Ok(Some(n)) if n >= 0 && n <= pages.max_page_number -> Ok(n)
    _ -> Error(bad_cursor())
  }
}

fn bad_cursor() -> String {
  "`cursor` must be the `next_cursor` of an earlier call. Leave it out to start from the beginning."
}

fn direction(arguments: Arguments) -> Result(pages.Direction, String) {
  let value = case optional_argument(arguments, "direction") {
    Ok(Some(value)) -> string.lowercase(string.trim(value))
    _ -> ""
  }
  case value {
    "previous" -> Ok(pages.Previous)
    "next" -> Ok(pages.Next)
    _ -> Error("`direction` must be \"previous\" or \"next\".")
  }
}

/// The cursor that continues a list: the last item's when the call returned
/// `limit` items, and null otherwise, as in `/v1`. So a list whose length is
/// a multiple of `limit` ends with an empty call.
fn next_cursor(rows: List(a), limit: Int, to_cursor: fn(a) -> String) -> Value {
  case list.length(rows) == limit, list.last(rows) {
    True, Ok(last) -> VString(to_cursor(last))
    _, _ -> jsonrpc.VNull
  }
}

fn optional_string(value: Option(String)) -> Value {
  case value {
    Some(s) -> VString(s)
    None -> jsonrpc.VNull
  }
}

fn object_schema(
  properties: List(#(String, Value)),
  required: List(String),
) -> Value {
  VObject([
    #("type", VString("object")),
    #("properties", VObject(properties)),
    #("required", VArray(list.map(required, VString))),
    #("additionalProperties", jsonrpc.VBool(False)),
  ])
}

fn string_schema(description: String) -> Value {
  VObject([#("type", VString("string")), #("description", VString(description))])
}

fn limit_schema(items: String) -> Value {
  VObject([
    #("type", VString("integer")),
    #("minimum", VInt(1)),
    #("maximum", VInt(max_list_limit)),
    #(
      "description",
      VString(
        "How many "
        <> items
        <> " to return, at most "
        <> int.to_string(max_list_limit)
        <> ". Defaults to "
        <> int.to_string(default_list_limit)
        <> ".",
      ),
    ),
  ])
}

/// Tool failures go back to the agent as tool errors it can read and act
/// on, rather than protocol errors.
fn respond(outcome: Result(#(String, Value), String)) -> ToolResult {
  case outcome {
    Ok(#(text, value)) ->
      Ok(actions.CallToolResult(
        content: [actions.TextBlock(actions.TextContent(text, None, None))],
        structured_content: Some(value),
        is_error: Some(False),
        meta: None,
      ))
    Error(text) ->
      Ok(actions.CallToolResult(
        content: [actions.TextBlock(actions.TextContent(text, None, None))],
        structured_content: None,
        is_error: Some(True),
        meta: None,
      ))
  }
}

fn message(e: AppError) -> String {
  case e.status {
    500 -> {
      io.println("mcp: " <> string.inspect(e.details))
      e.message
    }
    _ -> e.message
  }
}

fn jsonrpc_text(value: Value) -> String {
  codec_value.to_json(value) |> json.to_string
}
