//// The MCP server (ADR 0012), end to end: the real HTTP handler on a local
//// port, driven by the gleam_mcp client and by plain HTTP.

import gleam/dict
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/http
import gleam/http/request
import gleam/http/response
import gleam/httpc
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import gleam_mcp/actions
import gleam_mcp/client
import gleam_mcp/client/capabilities
import gleam_mcp/client/transport
import gleam_mcp/codec_value
import gleam_mcp/jsonrpc.{type Value, VInt, VString}
import libarrie/api/auth
import libarrie/api/router
import libarrie/domain/accounts
import libarrie/domain/api_keys
import libarrie/domain/moderation
import libarrie/domain/notebooks
import libarrie/domain/pages
import libarrie/domain/search
import libarrie/domain/settings
import libarrie/integrations/identity
import libarrie/mcp
import libarrie_api
import mist
import support
import web_test
import wisp/simulate

const resource = "https://notes.example/mcp"

fn oauth_config(app: router.App) -> mcp.Config {
  let assert Ok(config) = settings.load()
  mcp.Config(
    ctx: app.ctx,
    resource:,
    oauth: Some(mcp.OAuth(
      verifier: identity.Verifier(
        issuer: config.oidc_issuer,
        audience: resource,
        keys: identity.Hs256Secret("test-dev-secret"),
        leeway_seconds: 0,
      ),
      scopes: [],
    )),
    allowed_origins: [],
    secret_key_base: "test-secret-key-base-0123456789abcdef-0123456789abcdef",
  )
}

/// Serve the API and MCP handler on a free port; returns the `/mcp` URL.
fn serve(app: router.App, config: mcp.Config) -> String {
  let started = process.new_subject()
  process.spawn_unlinked(fn() {
    let assert Ok(_) =
      libarrie_api.http_handler(
        app,
        config,
        "test-secret-key-base-0123456789abcdef-0123456789abcdef",
        internal_elsewhere: False,
      )
      |> mist.new
      |> mist.bind("127.0.0.1")
      |> mist.port(0)
      |> mist.after_start(fn(port, _, _) { process.send(started, port) })
      |> mist.start
    process.sleep_forever()
  })
  let assert Ok(port) = process.receive(started, 5000)
  "http://127.0.0.1:" <> int.to_string(port) <> "/mcp"
}

fn post(url: String, authorization: option.Option(String)) -> response.Response(String) {
  let assert Ok(req) = request.to(url)
  let req =
    req
    |> request.set_method(http.Post)
    |> request.set_header("content-type", "application/json")
    |> request.set_header("accept", "application/json, text/event-stream")
    |> request.set_body(
      "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/list\",\"params\":{}}",
    )
  let req = case authorization {
    Some(value) -> request.set_header(req, "authorization", value)
    None -> req
  }
  let assert Ok(resp) = httpc.send(req)
  resp
}

fn get(url: String) -> response.Response(String) {
  let assert Ok(req) = request.to(url)
  let assert Ok(resp) = httpc.send(req)
  resp
}

fn challenge(resp: response.Response(String)) -> String {
  let assert Ok(value) = response.get_header(resp, "www-authenticate")
  value
}

fn connect(url: String, token: String, version: option.Option(String)) -> client.Client {
  connect_with_info(url, token, version).0
}

/// Connect, keeping what the server said about itself.
fn connect_with_info(
  url: String,
  token: String,
  version: option.Option(String),
) -> #(client.Client, client.ConnectionInfo) {
  let created =
    client.new(
      transport.Http(transport.HttpConfig(
        url,
        [#("authorization", "Bearer " <> token)],
        Some(10_000),
      )),
      capabilities.none(),
    )
  let created = case version {
    Some(v) -> client.with_protocol_version(created, v)
    None -> created
  }
  let info =
    actions.Implementation(
      name: "libarrie-test",
      version: "0.1.0",
      title: None,
      description: None,
      website_url: None,
      icons: [],
    )
  let assert Ok(connection) = client.connect(created, info)
  connection
}

fn call(
  c: client.Client,
  name: String,
  arguments: List(#(String, Value)),
) -> #(String, Bool) {
  let #(text, _, is_error) = call_full(c, name, arguments)
  #(text, is_error)
}

/// A tool's text, its structured content and whether it's an error.
fn call_full(
  c: client.Client,
  name: String,
  arguments: List(#(String, Value)),
) -> #(String, Option(Value), Bool) {
  let #(_, outcome) =
    client.call_tool(
      c,
      actions.CallToolRequestParams(
        name:,
        arguments: Some(dict.from_list(arguments)),
        task: None,
        meta: None,
      ),
    )
  let assert Ok(actions.CallTool(result)) = outcome
  let text =
    list.map(result.content, fn(block) {
      case block {
        actions.TextBlock(actions.TextContent(text, _, _)) -> text
        _ -> ""
      }
    })
    |> string.concat
  #(text, result.structured_content, result.is_error == Some(True))
}

type Person {
  Person(subject: String, token: String, user_id: String, key: String, page_id: String)
}

/// Someone with a notebook "Field Notes" holding one transcribed page.
fn person_with_notes(app: router.App) -> Person {
  let subject = "mcp-" <> support.random_id()
  let token = support.token_for(subject, 0)
  let notebook = support.notebook(app, token, "Field Notes")
  let #(_, page_id) =
    support.upload_page(
      app,
      token,
      notebook,
      1,
      Some("Met Grace Hopper about the compiler budget"),
      "immediate",
    )
  support.drain(app)
  let user_id =
    support.sql_str(app, "select user_id::text from identities where subject = $1", [subject])
  let assert Ok(Some(principal)) = accounts.by_user(app.ctx.db, user_id)
  let assert Ok(#(_, key)) =
    api_keys.create(app.ctx, principal, "Test agent", api_keys.Never, api_keys.AllNotebooks)
  Person(subject:, token:, user_id:, key:, page_id:)
}

pub fn failed_authentication_gets_a_bearer_challenge_test() {
  let app = support.app()
  let url = serve(app, oauth_config(app))
  let metadata = "https://notes.example/.well-known/oauth-protected-resource/mcp"
  let missing = post(url, None)
  let assert 401 = missing.status
  let assert True = challenge(missing) == "Bearer resource_metadata=\"" <> metadata <> "\""
  let wrong = post(url, Some("Bearer lbk_not-a-real-key"))
  let assert 401 = wrong.status
  let assert True =
    challenge(wrong)
    == "Bearer resource_metadata=\"" <> metadata <> "\", error=\"invalid_token\""
  let assert 401 = post(url, Some("Bearer not.a.jwt")).status
  let assert 401 = post(url, Some("Basic dXNlcjpwYXNz")).status
  // Protected-resource metadata names the identity provider.
  let base = string.drop_end(url, string.length("/mcp"))
  let assert Ok(config) = settings.load()
  list.each(
    ["/.well-known/oauth-protected-resource/mcp", "/.well-known/oauth-protected-resource"],
    fn(path) {
      let doc = get(base <> path)
      let assert 200 = doc.status
      let assert True = string.contains(doc.body, "\"resource\":\"" <> resource <> "\"")
      let assert True =
        string.contains(doc.body, "\"authorization_servers\":[\"" <> config.oidc_issuer <> "\"]")
    },
  )
}

pub fn api_key_only_servers_challenge_without_metadata_test() {
  let app = support.app()
  let url = serve(app, mcp.Config(..oauth_config(app), oauth: None))
  let missing = post(url, None)
  let assert 401 = missing.status
  let assert "Bearer realm=\"libarrie\"" = challenge(missing)
  let assert True =
    string.contains(challenge(post(url, Some("Bearer lbk_nope"))), "error=\"invalid_token\"")
  let base = string.drop_end(url, string.length("/mcp"))
  let assert 404 = get(base <> "/.well-known/oauth-protected-resource/mcp").status
}

pub fn an_agent_searches_and_reads_pages_with_an_api_key_test() {
  let app = support.app()
  let url = serve(app, oauth_config(app))
  let ada = person_with_notes(app)
  let c = connect(url, ada.key, None)
  let #(_, listed) = client.list_tools(c, None)
  let assert Ok(tools) = listed
  // A new tool or resource that returns note content (text, snippets or page
  // images, including thumbnails and image URLs) must honor `private` and
  // needs a privacy test (ADR 0017). Every new tool must also see only the
  // notebooks a limited key reaches, and needs a test of that (ADR 0018).
  let assert [
    "get_adjacent_page",
    "get_me",
    "get_text",
    "list_notebooks",
    "list_pages",
    "search",
  ] = list.map(tools.tools, fn(t) { t.name }) |> list.sort(string.compare)
  // Every tool only reads, and none runs as a task.
  list.each(tools.tools, fn(t) {
    let assert Some(actions.ToolAnnotations(
      read_only_hint: Some(True),
      destructive_hint: Some(False),
      ..,
    )) = t.annotations
    let assert Some(actions.ToolExecution(Some(actions.TaskForbidden))) =
      t.execution
  })
  let assert #(me, False) = call(c, "get_me", [])
  let assert True = string.contains(me, ada.user_id)
  let assert True = string.contains(me, "\"status\":\"active\"")
  // Search everything, then one notebook by name.
  let assert #(found, False) = call(c, "search", [#("query", VString("Grace Hopper"))])
  let assert True = string.contains(found, "\"name\":\"Field Notes\"")
  let assert True = string.contains(found, "\"page\":1")
  let assert #(found, False) =
    call(c, "search", [#("query", VString("compiler")), #("notebook", VString("field notes"))])
  let assert True = string.contains(found, "Hopper")
  // Read the page by notebook name and number.
  let assert #(text, False) =
    call(c, "get_text", [#("notebook", VString("Field Notes")), #("page", VInt(1))])
  let assert True = string.contains(text, "Met Grace Hopper about the compiler budget")
  // Mistakes come back as tool errors the agent can act on.
  let assert #(missing, True) =
    call(c, "get_text", [#("notebook", VString("Diary")), #("page", VInt(1))])
  let assert True = string.contains(missing, "\"Field Notes\"")
  let assert #(no_page, True) =
    call(c, "get_text", [#("notebook", VString("Field Notes")), #("page", VInt(9))])
  let assert True = string.contains(no_page, "has no page 9")
  // The `integer` column's largest number is a page number. A larger one is
  // refused, never wrapped onto page 1 (2^32 + 1) or a negative number.
  let assert #(no_page, True) =
    call(c, "get_text", [#("notebook", VString("Field Notes")), #("page", VInt(2_147_483_647))])
  let assert True = string.contains(no_page, "has no page 2147483647")
  list.each([2_147_483_648, 4_294_967_297], fn(number) {
    let assert #(refused, True) =
      call(c, "get_text", [#("notebook", VString("Field Notes")), #("page", VInt(number))])
    let assert "`page` is required and must be a page number (1 or more)." = refused
  })
  let assert #(_, True) = call(c, "get_text", [#("notebook", VString("Field Notes"))])
  let assert #(_, True) = call(c, "search", [])
  // Another person's key never sees these notes.
  let bea = person_with_notes(app)
  support.sql(app, "update notebooks set name = 'Other' where account_id = (select id from accounts where owner_user_id = $1::uuid)", [bea.user_id])
  let b = connect(url, bea.key, None)
  let assert #(_, True) = call(b, "get_text", [#("notebook", VString("Field Notes")), #("page", VInt(1))])
}

pub fn the_2025_protocol_binds_sessions_to_the_user_test() {
  let app = support.app()
  let url = serve(app, oauth_config(app))
  let ada = person_with_notes(app)
  let c = connect(url, ada.key, Some(jsonrpc.legacy_protocol_version))
  let assert #(me, False) = call(c, "get_me", [])
  let assert True = string.contains(me, ada.user_id)
  let assert #(text, False) =
    call(c, "get_text", [#("notebook", VString("Field Notes")), #("page", VInt(1))])
  let assert True = string.contains(text, "Grace Hopper")
}

fn rpc(
  url: String,
  key: String,
  session: option.Option(String),
  body: String,
) -> response.Response(String) {
  let assert Ok(req) = request.to(url)
  let req =
    req
    |> request.set_method(http.Post)
    |> request.set_header("content-type", "application/json")
    |> request.set_header("accept", "application/json, text/event-stream")
    |> request.set_header("authorization", "Bearer " <> key)
    |> request.set_body(body)
  let req = case session {
    Some(id) ->
      req
      |> request.set_header("mcp-session-id", id)
      |> request.set_header("mcp-protocol-version", jsonrpc.legacy_protocol_version)
    None -> req
  }
  let assert Ok(resp) = httpc.send(req)
  resp
}

/// Two API replicas share the database: a 2025-11-25 session started on one
/// is served by the other, with no sticky routing.
pub fn sessions_work_across_replicas_test() {
  let app = support.app()
  let first = serve(app, oauth_config(app))
  let second = serve(app, oauth_config(app))
  let ada = person_with_notes(app)
  let initialized =
    rpc(
      first,
      ada.key,
      None,
      "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\""
        <> jsonrpc.legacy_protocol_version
        <> "\",\"capabilities\":{},\"clientInfo\":{\"name\":\"test\",\"version\":\"1\"}}}",
    )
  let assert 200 = initialized.status
  let assert Ok(session) = response.get_header(initialized, "mcp-session-id")
  let assert 202 =
    rpc(first, ada.key, Some(session), "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}").status
  let call =
    rpc(
      second,
      ada.key,
      Some(session),
      "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{\"name\":\"get_me\",\"arguments\":{}}}",
    )
  let assert 200 = call.status
  let assert True = string.contains(call.body, ada.user_id)
  // The session stays bound to its user on every replica.
  let bea = person_with_notes(app)
  let assert 404 =
    rpc(
      second,
      bea.key,
      Some(session),
      "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{\"name\":\"get_me\",\"arguments\":{}}}",
    ).status
}

pub fn oauth_access_tokens_need_the_mcp_audience_test() {
  let app = support.app()
  let url = serve(app, oauth_config(app))
  let ada = person_with_notes(app)
  // A token for the API (audience `libarrie`) is refused.
  let assert 401 = post(url, Some("Bearer " <> ada.token)).status
  let assert Ok(config) = settings.load()
  let token =
    identity.mint_development_token(
      "test-dev-secret",
      config.oidc_issuer,
      resource,
      ada.subject,
      "Ada",
      support.now_seconds(),
      3600,
    )
  let c = connect(url, token, None)
  let assert #(me, False) = call(c, "get_me", [])
  let assert True = string.contains(me, ada.user_id)
  // The browsing tools take it too, and a token for the API can't call them.
  list.each(browse_calls(), fn(tool_call) {
    let assert #(_, False) = call(c, tool_call.0, tool_call.1)
    let assert 401 =
      modern_rpc(url, ada.token, tool_call_body(tool_call.0, tool_call.1)).status
  })
  let assert #(_, structured, False) =
    call_full(c, "get_adjacent_page", adjacent_to_page_2())
  let assert #(_, 1, "Met Grace Hopper about the compiler budget", _) =
    page_read(structured)
}

pub fn revoked_keys_and_blocked_accounts_lose_access_test() {
  let app = support.app()
  let url = serve(app, oauth_config(app))
  let ada = person_with_notes(app)
  let c = connect(url, ada.key, None)
  let owner = person_with_notes(app)
  support.sql(app, "update users set role = 'owner' where id = $1::uuid", [owner.user_id])
  let assert Ok(_) = moderation.block(app.ctx, owner.user_id, ada.user_id, "")
  let assert #(blocked, True) = call(c, "search", [#("query", VString("Hopper"))])
  let assert True = string.contains(blocked, "blocked")
  list.each(browse_calls(), fn(tool_call) {
    let assert #(blocked, True) = call(c, tool_call.0, tool_call.1)
    let assert True = string.contains(blocked, "blocked")
  })
  let assert #(_, False) = call(c, "get_me", [])
  let assert Ok(_) = moderation.unblock(app.ctx, owner.user_id, ada.user_id)
  let assert #(_, False) = call(c, "search", [#("query", VString("Hopper"))])
  list.each(browse_calls(), fn(tool_call) {
    let assert #(_, False) = call(c, tool_call.0, tool_call.1)
  })
  let assert Ok([key]) = api_keys.list(app.ctx.db, ada.user_id)
  let assert Ok(_) = api_keys.revoke(app.ctx, ada.user_id, key.id)
  let assert 401 = post(url, Some("Bearer " <> ada.key)).status
}

/// A closed account's notes can't be read here, so every tool but `get_me`
/// refuses (ADR 0012).
pub fn closed_accounts_cannot_browse_test() {
  let app = support.app()
  let url = serve(app, oauth_config(app))
  let ada = person_with_notes(app)
  let c = connect(url, ada.key, None)
  support.sql(
    app,
    "update accounts set status = 'closed' where owner_user_id = $1::uuid",
    [ada.user_id],
  )
  list.each(
    [
      #("search", [#("query", VString("Hopper"))]),
      #("get_text", [#("notebook", VString("Field Notes")), #("page", VInt(1))]),
      ..browse_calls()
    ],
    fn(tool_call) {
      let assert #(text, True) = call(c, tool_call.0, tool_call.1)
      let assert "This account is closed." = text
    },
  )
  let assert #(me, False) = call(c, "get_me", [])
  let assert True = string.contains(me, "\"status\":\"closed\"")
}

pub fn api_keys_do_not_work_on_the_api_test() {
  let app = support.app()
  let ada = person_with_notes(app)
  let field_notes = notebook_named(app, ada, "Field Notes")
  let assert 401 = support.call(app, http.Get, "/v1/me", ada.key, None, []).status
  let assert 401 = support.call(app, http.Get, "/v1/notebooks", ada.key, None, []).status
  let assert 401 =
    support.call(app, http.Get, "/v1/notebooks/" <> field_notes <> "/pages", ada.key, None, []).status
}

/// `/v1` returns the text of private pages, so a token for the MCP audience
/// must not work there (ADR 0017).
pub fn mcp_tokens_do_not_work_on_the_api_test() {
  let app = support.app()
  let ada = person_with_notes(app)
  let assert Ok(config) = settings.load()
  let mint = fn(audience) {
    identity.mint_development_token(
      support.dev_secret,
      config.oidc_issuer,
      audience,
      ada.subject,
      "Test User",
      support.now_seconds(),
      3600,
    )
  }
  let field_notes = notebook_named(app, ada, "Field Notes")
  let reads = fn(token) {
    [
      support.call(app, http.Get, "/v1/notebooks", token, None, []).status,
      support.call(app, http.Get, "/v1/notebooks/" <> field_notes <> "/pages", token, None, []).status,
      support.call(app, http.Get, "/v1/pages/" <> ada.page_id, token, None, []).status,
    ]
  }
  let assert [200, 200, 200] = reads(mint(config.oidc_audience))
  let assert [401, 401, 401] = reads(mint(settings.mcp_audience(config)))
}

/// A development-issuer token whose `aud` is a list.
fn mint_token(
  secret: String,
  issuer: String,
  audiences: List(String),
  subject: String,
  expires_at: Int,
) -> String {
  identity.sign_hs256(secret, [
    #("iss", json.string(issuer)),
    #("sub", json.string(subject)),
    #("aud", json.array(audiences, json.string)),
    #("exp", json.int(expires_at)),
  ])
}

/// A token whose audience lists both would work on `/mcp` too, so every
/// `/v1` bearer path refuses it, naming both audiences (ADR 0017).
pub fn tokens_with_both_audiences_do_not_work_on_the_api_test() {
  let app = support.app()
  let ada = person_with_notes(app)
  let assert Ok(config) = settings.load()
  let oidc = config.oidc_audience
  let mcp = settings.mcp_audience(config)
  let token_for = fn(subject, audiences) {
    mint_token(
      support.dev_secret,
      config.oidc_issuer,
      audiences,
      subject,
      support.now_seconds() + 3600,
    )
  }
  let fetch = fn(path, token) {
    support.call(app, http.Get, path, token, None, [])
  }
  let paths = [
    "/v1/notebooks",
    "/v1/pages/" <> ada.page_id,
    "/v1/me",
    "/img/" <> support.uuid() <> "/thumb",
  ]
  let names_both = fn(message) {
    string.contains(message, "\"" <> oidc <> "\"")
    && string.contains(message, "\"" <> mcp <> "\"")
  }
  // Either order, and with a third audience, as providers often add one.
  list.each(
    [[oidc, mcp], [mcp, oidc], [oidc, mcp, "https://other.example"]],
    fn(audiences) {
      let token = token_for(ada.subject, audiences)
      list.each(paths, fn(path) {
        let reply = fetch(path, token)
        let assert 401 = reply.status
        let assert "authentication_required" =
          support.str(reply, ["error", "code"])
        let message = support.str(reply, ["error", "message"])
        let assert True = names_both(message)
        // Only configured values, never strings from the token.
        let assert False = string.contains(message, "other.example")
      })
    },
  )
  // Ada's API token still works, so the image's 401 came from
  // authentication and not from the lookup.
  let api = token_for(ada.subject, [oidc])
  let assert [200, 200, 200, 404] =
    list.map(paths, fn(path) { fetch(path, api).status })
  // Account creation after a purge refuses it too. The router can't get
  // there with such a token, because `principal` refuses it first.
  let claims = fn(token) {
    simulate.request(http.Post, "/v1/accounts")
    |> simulate.header("authorization", "Bearer " <> token)
    |> auth.bearer_claims(app.auth, _)
  }
  let assert Error(refused) = claims(token_for(ada.subject, [oidc, mcp]))
  let assert 401 = refused.status
  let assert "authentication_required" = refused.code
  let assert True = names_both(refused.message)
  let assert Ok(accepted) = claims(api)
  let assert True = accepted.subject == ada.subject
  // A refused token provisions nothing.
  let subject = "mcp-" <> support.random_id()
  let assert 401 = fetch("/v1/me", token_for(subject, [oidc, mcp])).status
  let assert 0 =
    support.sql_int(
      app,
      "select count(*)::int from identities where subject = $1",
      [subject],
    )
}

/// `/mcp` still accepts such a token. It is served with the `/v1` verifier
/// that `serve` hands to `mcp_config`, so a refusal carried by that verifier
/// would fail here.
pub fn tokens_with_both_audiences_still_work_on_mcp_test() {
  let app = support.app()
  let ada = person_with_notes(app)
  let assert Ok(config) = settings.load()
  // With the development issuer's secret set, this is the HS256 verifier.
  let assert Ok(verifier) = libarrie_api.verifier(config)
  // MCP OAuth is on only without the development issuer.
  let cfg = settings.Settings(..config, development_issuer_secret: None)
  let url =
    serve(
      app,
      libarrie_api.mcp_config(
        cfg,
        app.ctx,
        verifier,
        "test-secret-key-base-0123456789abcdef-0123456789abcdef",
      ),
    )
  let token =
    mint_token(
      support.dev_secret,
      config.oidc_issuer,
      [config.oidc_audience, settings.mcp_audience(cfg)],
      ada.subject,
      support.now_seconds() + 3600,
    )
  let c = connect(url, token, None)
  let assert #(me, False) = call(c, "get_me", [])
  let assert True = string.contains(me, ada.user_id)
  // One token, two outcomes.
  let assert 401 =
    support.call(app, http.Get, "/v1/notebooks", token, None, []).status
}

/// Only the MCP audience itself, compared exactly, makes `/v1` refuse a
/// token.
pub fn api_tokens_with_other_audiences_still_work_test() {
  let app = support.app()
  let ada = person_with_notes(app)
  let assert Ok(config) = settings.load()
  let oidc = config.oidc_audience
  let mcp = settings.mcp_audience(config)
  list.each(
    [
      [oidc],
      [oidc, "https://other.example"],
      // No normalization: a trailing slash or a change of case is another
      // audience.
      [oidc, mcp <> "/"],
      [oidc, string.uppercase(mcp)],
    ],
    fn(audiences) {
      let token =
        mint_token(
          support.dev_secret,
          config.oidc_issuer,
          audiences,
          ada.subject,
          support.now_seconds() + 3600,
        )
      let read = fn(path) {
        support.call(app, http.Get, path, token, None, []).status
      }
      let assert [200, 200] =
        list.map(["/v1/notebooks", "/v1/pages/" <> ada.page_id], read)
    },
  )
}

/// A token that fails verification gets the generic error, which names no
/// audience, whatever its `aud` lists.
pub fn failed_tokens_with_both_audiences_get_the_generic_error_test() {
  let app = support.app()
  let ada = person_with_notes(app)
  let assert Ok(config) = settings.load()
  let oidc = config.oidc_audience
  let mcp = settings.mcp_audience(config)
  let secret = support.dev_secret
  let issuer = config.oidc_issuer
  let now = support.now_seconds()
  let sign = fn(secret, issuer, audiences, expires_at) {
    mint_token(secret, issuer, audiences, ada.subject, expires_at)
  }
  list.each(
    [
      sign("wrong-secret", issuer, [oidc, mcp], now + 3600),
      // Expired: the test verifier allows no leeway.
      sign(secret, issuer, [oidc, mcp], now - 60),
      sign(secret, "https://other-issuer.example", [oidc, mcp], now + 3600),
      sign(secret, issuer, [mcp], now + 3600),
      sign(secret, issuer, [mcp, "https://other.example"], now + 3600),
    ],
    fn(token) {
      let reply = support.call(app, http.Get, "/v1/notebooks", token, None, [])
      let assert 401 = reply.status
      let assert "authentication_required" =
        support.str(reply, ["error", "code"])
      let assert "Sign in to continue." =
        support.str(reply, ["error", "message"])
      let assert False = string.contains(reply.body, mcp)
    },
  )
}

/// The startup check compares the audience the MCP verifier really uses.
pub fn mcp_config_takes_its_audience_from_settings_test() {
  let app = support.app()
  let assert Ok(config) = settings.load()
  let verifier =
    identity.Verifier(
      issuer: config.oidc_issuer,
      audience: config.oidc_audience,
      keys: identity.Hs256Secret(support.dev_secret),
      leeway_seconds: 0,
    )
  list.each([None, Some("https://mcp.example")], fn(audience) {
    let cfg =
      settings.Settings(
        ..config,
        development_issuer_secret: None,
        mcp_oauth_audience: audience,
      )
    let built =
      libarrie_api.mcp_config(
        cfg,
        app.ctx,
        verifier,
        "test-secret-key-base-0123456789abcdef-0123456789abcdef",
      )
    let assert True = built.resource == settings.mcp_resource(cfg)
    let assert Some(oauth) = built.oauth
    let assert True = oauth.verifier.audience == settings.mcp_audience(cfg)
  })
}

/// And the audience the `/v1` verifier really uses. The client ID and the
/// MCP audience differ from it, so taking either would fail.
pub fn api_verifier_checks_the_oidc_audience_test() {
  let assert Ok(config) = settings.load()
  let cfg =
    settings.Settings(
      ..config,
      oidc_client_id: config.oidc_audience <> "-web",
      mcp_oauth_audience: Some(config.oidc_audience <> "-mcp"),
    )
  let assert Ok(verifier) = libarrie_api.verifier(cfg)
  let assert True = verifier.audience == cfg.oidc_audience
}

/// And `/v1` refuses the audience the MCP verifier uses, with either
/// identity provider. Taking the MCP resource URL, or setting the audience
/// only for a real provider, would fail.
pub fn api_auth_takes_the_mcp_audience_from_settings_test() {
  let assert Ok(config) = settings.load()
  let verifier =
    identity.Verifier(
      issuer: config.oidc_issuer,
      audience: config.oidc_audience,
      keys: identity.Hs256Secret(support.dev_secret),
      leeway_seconds: 0,
    )
  list.each([None, Some("https://mcp.example")], fn(audience) {
    list.each([None, Some(support.dev_secret)], fn(secret) {
      let cfg =
        settings.Settings(
          ..config,
          development_issuer_secret: secret,
          mcp_oauth_audience: audience,
          web_origin: "https://notes.example",
          internal_api_token: Some(support.internal_token),
        )
      let built = libarrie_api.api_auth(cfg, verifier)
      let assert True = built.mcp_audience == settings.mcp_audience(cfg)
      let assert True = built.verifier.audience == cfg.oidc_audience
      let assert True = built.web_origin == cfg.web_origin
      let assert True = built.internal_token == cfg.internal_api_token
    })
  })
}

/// Each search result's notebook ID, notebook name, page, snippet and keys.
fn search_results(
  structured: Option(Value),
) -> List(#(String, String, Int, Option(String), List(String))) {
  let assert Some(value) = structured
  let assert Ok(results) =
    json.parse(
      codec_value.to_json(value) |> json.to_string,
      decode.at(
        ["results"],
        decode.list({
          use id <- decode.subfield(["notebook", "id"], decode.string)
          use name <- decode.subfield(["notebook", "name"], decode.string)
          use page <- decode.field("page", decode.int)
          // Absent, never null: null fails this decoder.
          use snippet <- decode.optional_field("snippet", None, decode.map(decode.string, Some))
          use all <- decode.then(decode.dict(decode.string, decode.dynamic))
          decode.success(#(id, name, page, snippet, dict.keys(all) |> list.sort(string.compare)))
        }),
      ),
    )
  results
}

fn instructions(info: client.ConnectionInfo) -> String {
  case info {
    client.Modern(result) -> result.instructions
    client.Legacy(result) -> result.instructions
  }
  |> option.unwrap("")
}

pub fn private_notebooks_hide_text_from_agents_test() {
  let app = support.app()
  let url = serve(app, oauth_config(app))
  let ada = person_with_notes(app)
  support.raise_limits(app, ada.token)
  let journal = support.notebook(app, ada.token, "Journal")
  let #(_, _) =
    support.upload_page(app, ada.token, journal, 2, Some("Grace Hopper secret recipe"), "immediate")
  support.drain(app)
  support.set_private(app, ada.token, journal, True)
  let #(c, info) = connect_with_info(url, ada.key, None)
  let private_entry = fn(results) {
    list.find(results, fn(r: #(String, String, Int, Option(String), List(String))) {
      r.0 == journal
    })
  }

  // Search says where a private page matched, in the structured content and
  // the text block alike, whether or not the notebook argument names it.
  list.each(
    [
      [#("query", VString("Hopper"))],
      [#("query", VString("Hopper")), #("notebook", VString("Journal"))],
      [#("query", VString("Hopper")), #("notebook", VString(journal))],
    ],
    fn(arguments) {
      let assert #(text, structured, False) = call_full(c, "search", arguments)
      let results = search_results(structured)
      let assert Ok(#(_, "Journal", 2, None, ["notebook", "page"])) = private_entry(results)
      let assert False = string.contains(text, "recipe")
      let assert True = string.contains(text, journal)
      let assert True = string.contains(text, "\"name\":\"Journal\"")
      let assert True = string.contains(text, "\"page\":2")
    },
  )
  // The other notebook keeps its snippets.
  let assert #(_, structured, False) = call_full(c, "search", [#("query", VString("Hopper"))])
  let assert Ok(#(_, "Field Notes", 1, Some(snippet), _)) =
    list.find(search_results(structured), fn(r) { r.1 == "Field Notes" })
  let assert True = string.contains(snippet, "Hopper")

  // get_text refuses, by name or ID, whether or not the page exists.
  list.each(
    [
      [#("notebook", VString("Journal")), #("page", VInt(2))],
      [#("notebook", VString(journal)), #("page", VInt(2))],
      [#("notebook", VString("Journal")), #("page", VInt(9))],
    ],
    fn(arguments) {
      let assert #(text, True) = call(c, "get_text", arguments)
      let assert True = string.contains(text, "private")
      let assert False = string.contains(text, "recipe")
      let assert False = string.contains(text, "has no page")
    },
  )

  // Toggling applies to the next call, both ways.
  support.set_private(app, ada.token, journal, False)
  let assert #(_, structured, False) = call_full(c, "search", [#("query", VString("Hopper"))])
  let assert Ok(#(_, _, 2, Some(snippet), _)) = private_entry(search_results(structured))
  let assert True = string.contains(snippet, "recipe")
  let assert #(text, False) =
    call(c, "get_text", [#("notebook", VString("Journal")), #("page", VInt(2))])
  let assert "Grace Hopper secret recipe" = text
  support.set_private(app, ada.token, journal, True)
  let assert #(text, structured, False) = call_full(c, "search", [#("query", VString("Hopper"))])
  let assert Ok(#(_, _, 2, None, _)) = private_entry(search_results(structured))
  let assert False = string.contains(text, "recipe")
  let assert #(text, True) =
    call(c, "get_text", [#("notebook", VString("Journal")), #("page", VInt(2))])
  let assert False = string.contains(text, "recipe")

  // The tools and the server instructions tell agents.
  let #(_, listed) = client.list_tools(c, None)
  let assert Ok(tools) = listed
  list.each(["search", "get_text"], fn(name) {
    let assert Ok(tool) = list.find(tools.tools, fn(t) { t.name == name })
    let assert Some(description) = tool.description
    let assert True = string.contains(description, "private notebooks")
  })
  let assert True = string.contains(instructions(info), "private notebooks")
}

/// `get_text` reads the text and the page's current notebook in one
/// statement, so a change between its page lookup and its read is refused.
/// The page here is looked up before each change.
pub fn transcript_text_rechecks_privacy_test() {
  let app = support.app()
  let ada = person_with_notes(app)
  let db = app.ctx.db
  let account = support.account_id(app, ada.token)
  let assert Ok([field_notes]) = notebooks.named(db, account, "Field Notes")
  let assert Ok(page) = pages.by_number(db, account, field_notes.id, 1)
  let assert Ok(pages.Transcribed("Met Grace Hopper about the compiler budget")) =
    pages.transcript_text(db, account, page, within: api_keys.AllNotebooks)
  support.raise_limits(app, ada.token)
  let journal = support.notebook(app, ada.token, "Journal")
  support.set_private(app, ada.token, journal, True)
  // Made private after the lookup.
  support.set_private(app, ada.token, field_notes.id, True)
  let assert Ok(pages.InPrivateNotebook("Field Notes")) =
    pages.transcript_text(db, account, page, within: api_keys.AllNotebooks)
  support.set_private(app, ada.token, field_notes.id, False)
  // Moved into a private notebook after the lookup.
  let detail = support.call(app, http.Get, "/v1/pages/" <> ada.page_id, ada.token, None, [])
  let version = support.get(detail, ["page", "version"], decode.int)
  let assert 200 =
    support.call(
      app,
      http.Patch,
      "/v1/pages/" <> ada.page_id,
      ada.token,
      Some(json.object([#("notebook_id", json.string(journal))])),
      [#("if-match", "\"v" <> int.to_string(version) <> "\"")],
    ).status
  let assert Ok(pages.InPrivateNotebook("Journal")) =
    pages.transcript_text(db, account, page, within: api_keys.AllNotebooks)
  // A page without a transcript yet, in a public notebook.
  let #(_, _) = support.upload_page(app, ada.token, field_notes.id, 2, Some("Not read yet"), "immediate")
  let assert Ok(fresh) = pages.by_number(db, account, field_notes.id, 2)
  let assert Ok(pages.NotTranscribed) =
    pages.transcript_text(db, account, fresh, within: api_keys.AllNotebooks)
}

pub fn people_manage_api_keys_in_settings_test() {
  let app = support.app()
  let subject = "keys-" <> support.random_id()
  let #(session, csrf) = web_test.sign_in(app, subject)
  let user_id =
    support.sql_str(app, "select user_id::text from identities where subject = $1", [subject])
  let page = web_get(app, "/settings/api-keys", session)
  let assert 200 = page.status
  let assert True = string.contains(simulate.read_body(page), "/mcp")
  let created =
    web_post(app, "/settings/api-keys/create", session, csrf, [
      #("name", "Laptop"),
      #("expires_in", "90"),
      #("notebooks", "all"),
    ])
  let assert 200 = created.status
  let body = simulate.read_body(created)
  let assert Ok(#(_, rest)) = string.split_once(body, "value=\"lbk_")
  let assert Ok(#(secret, _)) = string.split_once(rest, "\"")
  let key = "lbk_" <> secret
  let assert Ok(Some(api_keys.KeyId(found))) = api_keys.authenticate(app.ctx.db, key)
  // The key is never shown again.
  let assert False =
    string.contains(simulate.read_body(web_get(app, "/settings/api-keys", session)), secret)
  let assert Ok([listed]) = api_keys.list(app.ctx.db, user_id)
  let assert True = found == listed.id
  let assert "Laptop" = listed.name
  let revoked =
    web_post(app, "/settings/api-keys/" <> listed.id <> "/revoke", session, csrf, [])
  let assert 303 = revoked.status
  let assert Ok(None) = api_keys.authenticate(app.ctx.db, key)
  // Creating a key needs a recent sign-in.
  support.sql(
    app,
    "update web_sessions set auth_time = now() - interval '10 minutes' where user_id = $1::uuid",
    [user_id],
  )
  let assert 403 =
    web_post(app, "/settings/api-keys/create", session, csrf, [
      #("name", "Late"),
      #("expires_in", "90"),
      #("notebooks", "all"),
    ]).status
  let assert Ok([]) = api_keys.list(app.ctx.db, user_id)
}

// API key expiry and notebook limits (ADR 0018) -----------------------------------------

/// Create a key the way the settings form does, through `api_keys.create`.
fn create_key(
  app: router.App,
  user_id: String,
  name: String,
  expiry: api_keys.Expiry,
  notebooks: api_keys.Notebooks,
) -> #(api_keys.ApiKey, String) {
  let assert Ok(Some(principal)) = accounts.by_user(app.ctx.db, user_id)
  let assert Ok(created) = api_keys.create(app.ctx, principal, name, expiry, notebooks)
  created
}

fn expire(app: router.App, key_id: String) -> Nil {
  support.sql(
    app,
    "update api_keys set expires_at = now() - interval '1 second' where id = $1::uuid",
    [key_id],
  )
}

/// The ID of the person's one active notebook with this name.
fn notebook_named(app: router.App, person: Person, name: String) -> String {
  let account = support.account_id(app, person.token)
  let assert Ok([notebook]) = notebooks.named(app.ctx.db, account, name)
  notebook.id
}

/// A new notebook whose page 1 says `text`, once the worker has run.
fn notebook_with_page(app: router.App, token: String, name: String, text: String) -> String {
  let notebook = support.notebook(app, token, name)
  let #(_, _) = support.upload_page(app, token, notebook, 1, Some(text), "immediate")
  notebook
}

fn move_page(app: router.App, token: String, page_id: String, notebook_id: String) -> Nil {
  let detail = support.call(app, http.Get, "/v1/pages/" <> page_id, token, None, [])
  let version = support.get(detail, ["page", "version"], decode.int)
  let assert 200 =
    support.call(
      app,
      http.Patch,
      "/v1/pages/" <> page_id,
      token,
      Some(json.object([#("notebook_id", json.string(notebook_id))])),
      [#("if-match", "\"v" <> int.to_string(version) <> "\"")],
    ).status
  Nil
}

/// The notebook IDs of a search's results, sorted.
fn result_notebooks(structured: Option(Value)) -> List(String) {
  search_results(structured)
  |> list.map(fn(result) { result.0 })
  |> list.sort(string.compare)
}

/// The names an unknown-notebook error lists, sorted.
fn listed_names(text: String) -> List(String) {
  let assert Ok(#(_, names)) = string.split_once(text, "The notebooks are: ")
  names
  |> string.drop_end(1)
  |> string.split(", ")
  |> list.map(fn(name) { name |> string.drop_start(1) |> string.drop_end(1) })
  |> list.sort(string.compare)
}

/// The IDs an ambiguous-name error lists, sorted.
fn listed_ids(text: String) -> List(String) {
  let assert Ok(#(_, ids)) = string.split_once(text, "Use one of these IDs instead: ")
  ids |> string.drop_end(1) |> string.split(", ") |> list.sort(string.compare)
}

const get_me_call = "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{\"name\":\"get_me\",\"arguments\":{}}}"

/// Open a 2025-11-25 session over plain HTTP; returns its ID.
fn open_session(url: String, credential: String) -> String {
  let initialized =
    rpc(
      url,
      credential,
      None,
      "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\""
        <> jsonrpc.legacy_protocol_version
        <> "\",\"capabilities\":{},\"clientInfo\":{\"name\":\"test\",\"version\":\"1\"}}}",
    )
  let assert 200 = initialized.status
  let assert Ok(session) = response.get_header(initialized, "mcp-session-id")
  let assert 202 =
    rpc(url, credential, Some(session), "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}").status
  session
}

/// A 2026-07-28 request over plain HTTP. That protocol has no sessions.
fn modern_rpc(url: String, credential: String, body: String) -> response.Response(String) {
  let assert Ok(req) = request.to(url)
  let assert Ok(resp) =
    req
    |> request.set_method(http.Post)
    |> request.set_header("content-type", "application/json")
    |> request.set_header("accept", "application/json, text/event-stream")
    |> request.set_header("authorization", "Bearer " <> credential)
    |> request.set_header("mcp-protocol-version", jsonrpc.latest_protocol_version)
    |> request.set_body(body)
    |> httpc.send
  resp
}

/// One key's row in the key list, found by its revoke form.
fn key_row(body: String, key_id: String) -> String {
  let assert Ok(row) =
    string.split(body, "<tr>")
    |> list.find(fn(row) {
      string.contains(row, "action=\"/settings/api-keys/" <> key_id <> "/revoke\"")
    })
  let assert Ok(#(row, _)) = string.split_once(row, "</tr>")
  row
}

/// The cells of one key's row: Name, Key, Notebooks, Created, Expires, Last
/// used and the revoke form. A check of the whole page can't stand in for
/// them: an unused key's Last used also says "Never", a key's Created date
/// can match its Expires one, and the create form repeats every notebook's
/// name.
fn key_cells(body: String, key_id: String) -> List(String) {
  let assert [_, ..cells] = string.split(key_row(body, key_id), "<td")
  list.map(cells, fn(cell) {
    let assert Ok(#(_, content)) = string.split_once(cell, ">")
    let assert Ok(#(content, _)) = string.split_once(content, "</td>")
    content
  })
}

/// The new-key card on its own. The key's row repeats its expiry date, so
/// only the card can show what the card says.
fn new_key_card(body: String) -> String {
  let assert Ok(#(_, card)) = string.split_once(body, "id=\"new-key\"")
  let assert Ok(#(card, _)) = string.split_once(card, "</section>")
  card
}

/// The create form on its own.
fn create_form(body: String) -> String {
  let assert Ok(#(_, form)) =
    string.split_once(body, "action=\"/settings/api-keys/create\"")
  let assert Ok(#(form, _)) = string.split_once(form, "</form>")
  form
}

/// A notebook's checkbox and label in the create form.
fn notebook_choice(form: String, notebook_id: String) -> String {
  let assert Ok(#(_, choice)) =
    string.split_once(form, "value=\"" <> notebook_id <> "\"")
  let assert Ok(#(choice, _)) = string.split_once(choice, "</label>")
  choice
}

fn created_on(app: router.App, token: String, notebook_id: String) -> String {
  support.call(app, http.Get, "/v1/notebooks/" <> notebook_id, token, None, [])
  |> support.str(["created_at"])
  |> string.slice(0, 10)
}

pub fn the_create_form_offers_expiry_and_notebooks_test() {
  let app = support.app()
  let ada = person_with_notes(app)
  let field_notes = notebook_named(app, ada, "Field Notes")
  support.raise_limits(app, ada.token)
  // The same name, ignoring case, with no pages.
  let twin = support.notebook(app, ada.token, "field notes")
  let diary = support.notebook(app, ada.token, "Diary")
  support.set_private(app, ada.token, diary, True)
  let trashed = support.notebook(app, ada.token, "Old")
  let assert 202 =
    support.call(app, http.Delete, "/v1/notebooks/" <> trashed, ada.token, None, []).status
  let #(session, _) = web_test.sign_in(app, ada.subject)
  let form = create_form(simulate.read_body(web_get(app, "/settings/api-keys", session)))
  // Every expiry, counted in days, with 90 chosen.
  let assert True =
    string.contains(
      form,
      "<select id=\"key-expires\" name=\"expires_in\"><option value=\"7\">7 days</option><option value=\"30\">30 days</option><option selected value=\"90\">90 days</option><option value=\"365\">1 year</option><option value=\"never\">Never</option></select>",
    )
  // All notebooks by default, or a choice among those outside the trash.
  let assert True =
    string.contains(form, "<input checked name=\"notebooks\" type=\"radio\" value=\"all\">")
  let assert True =
    string.contains(form, "<input name=\"notebooks\" type=\"radio\" value=\"chosen\">")
  let assert False = string.contains(form, trashed)
  let assert True = string.contains(form, "type=\"checkbox\" value=\"" <> field_notes <> "\"")
  let assert True = string.contains(form, "type=\"checkbox\" value=\"" <> twin <> "\"")
  let assert True = string.contains(form, "type=\"checkbox\" value=\"" <> diary <> "\"")
  // Same-named notebooks can be told apart; the private one is labeled.
  let assert True =
    string.contains(
      notebook_choice(form, field_notes),
      "Field Notes (1 page, created " <> created_on(app, ada.token, field_notes) <> ")",
    )
  let assert True =
    string.contains(
      notebook_choice(form, twin),
      "field notes (0 pages, created " <> created_on(app, ada.token, twin) <> ")",
    )
  let private = notebook_choice(form, diary)
  let assert True = string.contains(private, "<span class=\"badge muted\">Private</span>")
  let assert False = string.contains(private, "page")
  let assert False = string.contains(private, "created")
}

pub fn keys_expire_after_the_chosen_period_test() {
  let app = support.app()
  let subject = "keys-" <> support.random_id()
  let #(session, csrf) = web_test.sign_in(app, subject)
  let user_id =
    support.sql_str(app, "select user_id::text from identities where subject = $1", [subject])
  list.each([#("7", Some(7)), #("30", Some(30)), #("90", Some(90)), #("365", Some(365)), #("never", None)], fn(choice) {
    let #(value, days) = choice
    let name = "Expires " <> value
    let created =
      web_post(app, "/settings/api-keys/create", session, csrf, [
        #("name", name),
        #("expires_in", value),
        #("notebooks", "all"),
      ])
    let assert 200 = created.status
    let card = new_key_card(simulate.read_body(created))
    let key_id =
      support.sql_str(app, "select id::text from api_keys where user_id = $1::uuid and name = $2", [user_id, name])
    case days {
      Some(days) -> {
        let seconds =
          support.sql_int(
            app,
            "select extract(epoch from expires_at - created_at)::int from api_keys where id = $1::uuid",
            [key_id],
          )
        let assert True = seconds == days * 86_400
        let expires_at =
          support.sql_str(app, "select rfc3339(expires_at) from api_keys where id = $1::uuid", [key_id])
        let assert True =
          string.contains(card, "Expires on " <> string.slice(expires_at, 0, 10) <> ".")
      }
      None -> {
        let assert 1 =
          support.sql_int(app, "select (expires_at is null)::int from api_keys where id = $1::uuid", [key_id])
        let assert True = string.contains(card, "Never expires.")
      }
    }
  })
}

pub fn the_create_form_validates_its_choices_test() {
  let app = support.app()
  let ada = person_with_notes(app)
  let bea = person_with_notes(app)
  let own = notebook_named(app, ada, "Field Notes")
  let theirs = notebook_named(app, bea, "Field Notes")
  support.raise_limits(app, ada.token)
  let trashed = support.notebook(app, ada.token, "Old")
  let assert 202 =
    support.call(app, http.Delete, "/v1/notebooks/" <> trashed, ada.token, None, []).status
  // Only the keys this test creates.
  let assert Ok([existing]) = api_keys.list(app.ctx.db, ada.user_id)
  let assert Ok(_) = api_keys.revoke(app.ctx, ada.user_id, existing.id)
  let #(session, csrf) = web_test.sign_in(app, ada.subject)
  let create = fn(fields) {
    web_post(app, "/settings/api-keys/create", session, csrf, [#("name", "Agent"), ..fields])
  }
  let refused = fn(fields) {
    let reply = create(fields)
    let assert 422 = reply.status
    let assert Ok([]) = api_keys.list(app.ctx.db, ada.user_id)
    let body = simulate.read_body(reply)
    let assert True = string.contains(body, "class=\"alert danger\"")
    body
  }
  // Only the offered expiries.
  list.each([[#("expires_in", "14")], [#("expires_in", "0")], [#("expires_in", "forever")], [#("expires_in", "")], []], fn(expiry) {
    let body = refused([#("notebooks", "all"), ..expiry])
    let assert True = string.contains(body, "Choose when the key expires")
  })
  let assert Ok(Some(principal)) = accounts.by_user(app.ctx.db, ada.user_id)
  let assert Error(refusal) =
    api_keys.create(app.ctx, principal, "Agent", api_keys.ExpiresInDays(14), api_keys.AllNotebooks)
  let assert 422 = refusal.status
  // Only notebooks of the account outside the trash, and a clear choice.
  let chosen = fn(ids) {
    [#("expires_in", "30"), #("notebooks", "chosen"), ..list.map(ids, fn(id) { #("notebook_id", id) })]
  }
  list.each(
    [
      chosen([]),
      chosen([support.uuid()]),
      chosen([theirs]),
      chosen([own, theirs]),
      chosen([trashed]),
      chosen(["not-a-uuid"]),
      [#("expires_in", "30"), #("notebooks", "all"), #("notebook_id", own)],
      [#("expires_in", "30"), #("notebook_id", own)],
      [#("expires_in", "30"), #("notebooks", "some"), #("notebook_id", own)],
    ],
    fn(fields) { refused(fields) },
  )
  // A refused form keeps the owner's choices.
  let form =
    create_form(refused([#("expires_in", "365"), #("notebooks", "all"), #("notebook_id", own)]))
  let assert True = string.contains(form, "name=\"name\" placeholder=\"For example: Claude on my laptop\" required value=\"Agent\"")
  let assert True = string.contains(form, "<option selected value=\"365\">1 year</option>")
  let assert True =
    string.contains(form, "<input checked name=\"notebooks\" type=\"radio\" value=\"all\">")
  let assert True =
    string.contains(form, "<input checked name=\"notebook_id\" type=\"checkbox\" value=\"" <> own <> "\">")
  // An expiry it doesn't offer falls back to the default.
  let form = create_form(refused([#("expires_in", "14"), #("notebooks", "all")]))
  let assert True = string.contains(form, "<option selected value=\"90\">90 days</option>")
  // A notebook ticked twice is chosen once.
  let assert 200 = create(chosen([own, own])).status
  let assert 1 =
    support.sql_int(
      app,
      "select count(*)::int from api_key_notebooks n join api_keys k on k.id = n.api_key_id where k.user_id = $1::uuid",
      [ada.user_id],
    )
}

pub fn the_key_list_shows_expiry_and_notebooks_test() {
  let app = support.app()
  let ada = person_with_notes(app)
  let field_notes = notebook_named(app, ada, "Field Notes")
  let assert Ok([all]) = api_keys.list(app.ctx.db, ada.user_id)
  support.raise_limits(app, ada.token)
  let journal = support.notebook(app, ada.token, "Journal")
  // The same name as the page's notebook, with no pages.
  let twin = support.notebook(app, ada.token, "Field Notes")
  let #(session, csrf) = web_test.sign_in(app, ada.subject)
  let created =
    web_post(app, "/settings/api-keys/create", session, csrf, [
      #("name", "Two notebooks"),
      #("expires_in", "30"),
      #("notebooks", "chosen"),
      #("notebook_id", field_notes),
      #("notebook_id", journal),
    ])
  let assert 200 = created.status
  let assert Ok([_, two]) = api_keys.list(app.ctx.db, ada.user_id)
  let assert 2 =
    support.sql_int(app, "select count(*)::int from api_key_notebooks where api_key_id = $1::uuid", [two.id])
  let #(old, _) =
    create_key(app, ada.user_id, "Old", api_keys.ExpiresInDays(7), api_keys.OnlyNotebooks([twin]))
  expire(app, old.id)
  support.sql(app, "update api_keys set created_at = created_at - interval '3 days' where id = $1::uuid", [old.id])
  // Expired by database time.
  let assert Ok(keys) = api_keys.list(app.ctx.db, ada.user_id)
  let expired = fn(id) {
    let assert Ok(key) = list.find(keys, fn(key: api_keys.ApiKey) { key.id == id })
    key.expired
  }
  let assert [False, False, True] = list.map([all.id, two.id, old.id], expired)
  let assert Ok(old) = list.find(keys, fn(key: api_keys.ApiKey) { key.id == old.id })
  let assert Some(old_expiry) = old.expires_at
  let assert Some(two_expiry) = two.expires_at
  let body = simulate.read_body(web_get(app, "/settings/api-keys", session))
  let notebooks_date = created_on(app, ada.token, field_notes)
  let twin_date = created_on(app, ada.token, twin)
  // All notebooks, never expiring.
  let assert [_, _, notebooks, _, expires, _, _] = key_cells(body, all.id)
  let assert "All notebooks" = notebooks
  let assert "Never" = expires
  // Its two notebooks by name, one shared with another notebook, and a date.
  let assert [_, _, notebooks, _, expires, _, _] = key_cells(body, two.id)
  let assert True =
    notebooks == "Field Notes (1 page, created " <> notebooks_date <> "), Journal"
  let assert True = expires == string.slice(two_expiry, 0, 10)
  // Expired, with its own date, not the creation date; the chosen twin's
  // page count, not the other's.
  let assert [_, _, notebooks, created_cell, expires, _, _] = key_cells(body, old.id)
  let assert True = notebooks == "Field Notes (0 pages, created " <> twin_date <> ")"
  let assert True =
    expires == "<span class=\"badge danger\">Expired</span> " <> string.slice(old_expiry, 0, 10)
  let assert True = created_cell != string.slice(old_expiry, 0, 10)
  // Nothing changes a key after creation: its only form revokes it.
  list.each([all.id, two.id, old.id], fn(id) {
    let row = key_row(body, id)
    let assert [_, _] = string.split(row, "<form")
    let assert True = string.contains(row, "action=\"/settings/api-keys/" <> id <> "/revoke\"")
    let assert 404 = web_get(app, "/settings/api-keys/" <> id, session).status
    let assert 404 = web_post(app, "/settings/api-keys/" <> id, session, csrf, [#("expires_in", "never")]).status
  })
}

pub fn expired_keys_are_refused_like_revoked_ones_test() {
  let app = support.app()
  let url = serve(app, oauth_config(app))
  let ada = person_with_notes(app)
  let assert Ok([key]) = api_keys.list(app.ctx.db, ada.user_id)
  let last_used = fn() {
    support.sql_str(app, "select rfc3339(last_used_at) from api_keys where id = $1::uuid", [key.id])
  }
  let an_hour_ago = fn() {
    support.sql(app, "update api_keys set last_used_at = now() - interval '1 hour' where id = $1::uuid", [key.id])
  }
  let c = connect(url, ada.key, None)
  let session = open_session(url, ada.key)
  let assert 200 = rpc(url, ada.key, Some(session), get_me_call).status
  // Control: a request with the valid key records its use.
  an_hour_ago()
  let assert #(_, False) = call(c, "get_me", [])
  let assert 1 =
    support.sql_int(app, "select (last_used_at > now() - interval '1 minute')::int from api_keys where id = $1::uuid", [key.id])
  an_hour_ago()
  let before = last_used()
  expire(app, key.id)
  // Refused exactly like a revoked key.
  let #(revoked, revoked_key) =
    create_key(app, ada.user_id, "Revoked", api_keys.Never, api_keys.AllNotebooks)
  let assert Ok(_) = api_keys.revoke(app.ctx, ada.user_id, revoked.id)
  let expired_reply = post(url, Some("Bearer " <> ada.key))
  let revoked_reply = post(url, Some("Bearer " <> revoked_key))
  let assert 401 = expired_reply.status
  let assert 401 = revoked_reply.status
  let assert True = challenge(expired_reply) == challenge(revoked_reply)
  let assert True = string.contains(challenge(expired_reply), "error=\"invalid_token\"")
  // From its first request after expiry, even in a session it opened.
  let assert 401 = rpc(url, ada.key, Some(session), get_me_call).status
  let assert 401 = modern_rpc(url, ada.key, get_me_call).status
  // No refused request records a use.
  let assert True = last_used() == before
}

pub fn expired_keys_stay_listed_and_count_test() {
  let app = support.app()
  let ada = person_with_notes(app)
  let field_notes = notebook_named(app, ada, "Field Notes")
  let #(expired, _) =
    create_key(app, ada.user_id, "Expired", api_keys.ExpiresInDays(7), api_keys.OnlyNotebooks([field_notes]))
  expire(app, expired.id)
  // With person_with_notes's key and this one, 25 keys in all.
  int.range(from: 1, to: 24, with: Nil, run: fn(_, i) {
    let _ =
      create_key(app, ada.user_id, "Key " <> int.to_string(i), api_keys.Never, api_keys.AllNotebooks)
    Nil
  })
  let assert Ok(Some(principal)) = accounts.by_user(app.ctx.db, ada.user_id)
  let one_more = fn() {
    api_keys.create(app.ctx, principal, "One more", api_keys.Never, api_keys.AllNotebooks)
  }
  let assert Error(full) = one_more()
  let assert 409 = full.status
  let assert "too_many_api_keys" = full.code
  let assert Ok(keys) = api_keys.list(app.ctx.db, ada.user_id)
  let assert 25 = list.length(keys)
  let assert Ok(listed) = list.find(keys, fn(key: api_keys.ApiKey) { key.id == expired.id })
  let assert True = listed.expired
  // Revoked like any other key.
  let #(session, csrf) = web_test.sign_in(app, ada.subject)
  let assert 303 =
    web_post(app, "/settings/api-keys/" <> expired.id <> "/revoke", session, csrf, []).status
  let assert Ok(keys) = api_keys.list(app.ctx.db, ada.user_id)
  let assert False = list.any(keys, fn(key: api_keys.ApiKey) { key.id == expired.id })
  let assert 0 =
    support.sql_int(app, "select count(*)::int from api_keys where id = $1::uuid", [expired.id])
  let assert 0 =
    support.sql_int(app, "select count(*)::int from api_key_notebooks where api_key_id = $1::uuid", [expired.id])
  let assert Ok(_) = one_more()
}

pub fn keys_from_before_the_upgrade_keep_working_test() {
  let app = support.app()
  let url = serve(app, oauth_config(app))
  let ada = person_with_notes(app)
  support.raise_limits(app, ada.token)
  let _ = notebook_with_page(app, ada.token, "Journal", "Grace Hopper in the journal")
  support.drain(app)
  // As an older build stored it: only the columns it knew, and the plain
  // SHA-256 of the key.
  let key = "lbk_" <> support.random_id() <> support.random_id() <> support.random_id()
  let id = support.uuid()
  support.sql(
    app,
    "insert into api_keys (id, user_id, account_id, name, prefix, key_hash)
     values ($1::uuid, $2::uuid, $3::uuid, 'Before the upgrade', $4, sha256(convert_to($5, 'UTF8')))",
    [id, ada.user_id, support.account_id(app, ada.token), string.slice(key, 0, 10), key],
  )
  let assert Ok(Some(api_keys.KeyId(found))) = api_keys.authenticate(app.ctx.db, key)
  let assert True = found == id
  let assert Ok(keys) = api_keys.list(app.ctx.db, ada.user_id)
  let assert Ok(api_keys.ApiKey(expires_at: None, expired: False, limited_to: None, ..)) =
    list.find(keys, fn(key: api_keys.ApiKey) { key.id == id })
  // It reaches every notebook.
  let c = connect(url, key, None)
  let assert #(_, structured, False) = call_full(c, "search", [#("query", VString("Hopper"))])
  let assert ["Field Notes", "Journal"] =
    search_results(structured) |> list.map(fn(result) { result.1 }) |> list.sort(string.compare)
  let assert #(_, False) =
    call(c, "get_text", [#("notebook", VString("Journal")), #("page", VInt(1))])
  let assert #(_, False) =
    call(c, "get_text", [#("notebook", VString("Field Notes")), #("page", VInt(1))])
  let #(session, _) = web_test.sign_in(app, ada.subject)
  let assert [_, _, "All notebooks", _, "Never", _, _] =
    key_cells(simulate.read_body(web_get(app, "/settings/api-keys", session)), id)
}

pub fn a_limited_key_sees_only_its_notebooks_test() {
  let app = support.app()
  let url = serve(app, oauth_config(app))
  let ada = person_with_notes(app)
  let fn1 = notebook_named(app, ada, "Field Notes")
  support.raise_limits(app, ada.token)
  let diary = notebook_with_page(app, ada.token, "Diary", "Grace Hopper birthday surprise")
  support.set_private(app, ada.token, diary, True)
  let journal = notebook_with_page(app, ada.token, "Journal", "Grace Hopper in the journal")
  let fn2 = notebook_with_page(app, ada.token, "Field Notes", "Grace Hopper second field notes")
  support.drain(app)
  let #(_, k) =
    create_key(app, ada.user_id, "K", api_keys.Never, api_keys.OnlyNotebooks([fn1, diary]))
  let #(_, k2) =
    create_key(app, ada.user_id, "K2", api_keys.Never, api_keys.OnlyNotebooks([fn1, fn2]))
  let #(_, ka) = create_key(app, ada.user_id, "KA", api_keys.Never, api_keys.AllNotebooks)
  // Created after the keys: five notebooks, the raised limit.
  let fn3 = notebook_with_page(app, ada.token, "Field Notes", "Grace Hopper third field notes")
  support.drain(app)
  let kc = connect(url, k, None)
  let k2c = connect(url, k2, None)
  let kac = connect(url, ka, None)
  let hopper = #("query", VString("Hopper"))

  // Only its notebooks' hits, and privacy still applies to them.
  let assert #(_, structured, False) = call_full(kc, "search", [hopper])
  let assert True =
    result_notebooks(structured) == list.sort([fn1, diary], string.compare)
  let assert Ok(#(_, "Diary", 1, None, _)) =
    list.find(search_results(structured), fn(result) { result.0 == diary })
  // Its "Field Notes" is FN1: the other two aren't there to share the name.
  let assert #(_, structured, False) =
    call_full(kc, "search", [hopper, #("notebook", VString("Field Notes"))])
  let assert [#(only, _, _, _, _)] = search_results(structured)
  let assert True = only == fn1
  // Every other notebook seems not to exist, by name or ID, and the error
  // lists only its own notebooks.
  list.each([VString("Journal"), VString(journal), VString(fn3)], fn(notebook) {
    let assert #(text, True) = call(kc, "search", [hopper, #("notebook", notebook)])
    let assert ["Diary", "Field Notes"] = listed_names(text)
    let assert #(text, True) =
      call(kc, "get_text", [#("notebook", notebook), #("page", VInt(1))])
    let assert ["Diary", "Field Notes"] = listed_names(text)
  })
  let assert #(text, False) =
    call(kc, "get_text", [#("notebook", VString("Field Notes")), #("page", VInt(1))])
  let assert "Met Grace Hopper about the compiler budget" = text
  let assert #(text, True) =
    call(kc, "get_text", [#("notebook", VString("Diary")), #("page", VInt(1))])
  let assert True = string.contains(text, "is a private notebook")

  // Two of its notebooks share a name; the third, outside its limit, doesn't
  // count.
  let assert #(text, True) =
    call(k2c, "search", [hopper, #("notebook", VString("Field Notes"))])
  let assert True = listed_ids(text) == list.sort([fn1, fn2], string.compare)

  // Notebooks created later stay outside a limit.
  list.each([kc, k2c], fn(c) {
    let assert #(_, structured, False) = call_full(c, "search", [hopper])
    let assert False = list.contains(result_notebooks(structured), fn3)
    let assert #(text, True) = call(c, "search", [hopper, #("notebook", VString(fn3))])
    let assert True = string.contains(text, "There is no notebook named")
  })
  // But not outside All notebooks.
  let assert #(_, structured, False) = call_full(kac, "search", [hopper, #("notebook", VString(fn3))])
  let assert True = result_notebooks(structured) == [fn3]
  let assert #(text, True) =
    call(kac, "search", [hopper, #("notebook", VString("Field Notes"))])
  let assert True = listed_ids(text) == list.sort([fn1, fn2, fn3], string.compare)
}

/// Like `transcript_text_rechecks_privacy_test`: the page is looked up, and
/// then it moves out of the limit before the text is read.
pub fn limits_are_read_when_the_text_is_read_test() {
  let app = support.app()
  let url = serve(app, oauth_config(app))
  let ada = person_with_notes(app)
  let db = app.ctx.db
  let account = support.account_id(app, ada.token)
  let field_notes = notebook_named(app, ada, "Field Notes")
  support.raise_limits(app, ada.token)
  let journal = support.notebook(app, ada.token, "Journal")
  let secret = support.notebook(app, ada.token, "Secret")
  support.set_private(app, ada.token, secret, True)
  let within = api_keys.OnlyNotebooks([field_notes])
  let #(_, key) = create_key(app, ada.user_id, "Field Notes only", api_keys.Never, within)
  let release =
    support.sql_str(app, "select active_search_release_id::text from accounts where id = $1::uuid", [account])
  let entry =
    search.Fused(
      page_id: ada.page_id,
      score: 1.0,
      best: search.Candidate(
        passage_id: support.uuid(),
        page_id: ada.page_id,
        text: "Met Grace Hopper about the compiler budget",
        kind: "lexical",
      ),
      kinds: ["lexical"],
    )
  let assert Ok(page) = pages.by_number(db, account, field_notes, 1)
  let assert Ok(Some(_)) = search.hit(db, account, release, entry, "Hopper", within)
  // Moved out of the limit after the lookup.
  move_page(app, ada.token, ada.page_id, journal)
  let assert Ok(pages.OutsideLimit) = pages.transcript_text(db, account, page, within: within)
  let assert Ok(None) = search.hit(db, account, release, entry, "Hopper", within)
  let assert Ok(Some(_)) = search.hit(db, account, release, entry, "Hopper", api_keys.AllNotebooks)
  // Into a private notebook outside the limit: outside, so the answer doesn't
  // name it.
  move_page(app, ada.token, ada.page_id, secret)
  let assert Ok(pages.OutsideLimit) = pages.transcript_text(db, account, page, within: within)
  // Through MCP, the page is gone for the key.
  let c = connect(url, key, None)
  let assert #(_, structured, False) = call_full(c, "search", [#("query", VString("Hopper"))])
  let assert [] = search_results(structured)
  let assert #(text, True) =
    call(c, "get_text", [#("notebook", VString("Field Notes")), #("page", VInt(1))])
  let assert True = string.contains(text, "has no page 1")
  let assert False = string.contains(text, "Secret")
}

pub fn sessions_are_bound_to_the_key_test() {
  let app = support.app()
  let url = serve(app, oauth_config(app))
  let ada = person_with_notes(app)
  let field_notes = notebook_named(app, ada, "Field Notes")
  support.raise_limits(app, ada.token)
  let journal = notebook_with_page(app, ada.token, "Journal", "Grace Hopper in the journal")
  support.drain(app)
  let #(_, k1) =
    create_key(app, ada.user_id, "K1", api_keys.Never, api_keys.OnlyNotebooks([field_notes]))
  let #(_, k2) = create_key(app, ada.user_id, "K2", api_keys.Never, api_keys.AllNotebooks)
  let assert Ok(config) = settings.load()
  let token =
    identity.mint_development_token(
      "test-dev-secret",
      config.oidc_issuer,
      resource,
      ada.subject,
      "Ada",
      support.now_seconds(),
      3600,
    )
  let legacy = Some(jsonrpc.legacy_protocol_version)
  let hopper = #("query", VString("Hopper"))
  // On its own session, each credential gets its own reach.
  let c1 = connect(url, k1, legacy)
  let assert #(_, structured, False) = call_full(c1, "search", [hopper])
  let assert True = result_notebooks(structured) == [field_notes]
  let assert #(text, True) =
    call(c1, "get_text", [#("notebook", VString("Journal")), #("page", VInt(1))])
  let assert True = string.contains(text, "There is no notebook named")
  list.each([k2, token], fn(credential) {
    let c = connect(url, credential, legacy)
    let assert #(_, structured, False) = call_full(c, "search", [hopper])
    let assert True =
      result_notebooks(structured) == list.sort([field_notes, journal], string.compare)
    let assert #(_, False) =
      call(c, "get_text", [#("notebook", VString("Journal")), #("page", VInt(1))])
  })
  // No credential of the same user can use another's session.
  let s1 = open_session(url, k1)
  let s2 = open_session(url, k2)
  let st = open_session(url, token)
  list.each([#(k1, s2), #(k2, s1), #(k1, st), #(token, s1)], fn(pair) {
    let refused = rpc(url, pair.0, Some(pair.1), get_me_call)
    let assert 404 = refused.status
    let assert True = string.contains(refused.body, "Unknown MCP session")
  })
  list.each([#(k1, s1), #(k2, s2), #(token, st)], fn(pair) {
    let assert 200 = rpc(url, pair.0, Some(pair.1), get_me_call).status
  })
}

pub fn limits_follow_trash_restore_and_purge_test() {
  let app = support.app()
  let url = serve(app, oauth_config(app))
  let ada = person_with_notes(app)
  let account = support.account_id(app, ada.token)
  // L is in K's limit. O stays outside it and matches throughout, so a
  // widened K would find it.
  let l = notebook_named(app, ada, "Field Notes")
  support.raise_limits(app, ada.token)
  let o = support.notebook(app, ada.token, "Journal")
  let #(_, o_page) =
    support.upload_page(app, ada.token, o, 1, Some("Grace Hopper in the journal"), "immediate")
  support.drain(app)
  let #(k_key, k) = create_key(app, ada.user_id, "K", api_keys.Never, api_keys.OnlyNotebooks([l]))
  let #(_, ka) = create_key(app, ada.user_id, "KA", api_keys.Never, api_keys.AllNotebooks)
  let #(session, _) = web_test.sign_in(app, ada.subject)
  let run = fn(notebook, limit, within) {
    let assert Ok(results) =
      search.run(app.ctx, account, search.Request("Hopper", notebook, limit), within: within)
    list.map(results.hits, fn(hit: search.Hit) { hit.page_id })
  }
  // The limit applies before truncation: with one result, each limit gets
  // its own page, whichever page ranks first.
  let assert True = run(None, 1, api_keys.OnlyNotebooks([l])) == [ada.page_id]
  let assert True = run(None, 1, api_keys.OnlyNotebooks([o])) == [o_page]
  // A requested notebook is narrowed to the limit, compared in lowercase.
  let assert [] = run(Some(o), 10, api_keys.OnlyNotebooks([l]))
  let assert True = run(Some(o), 10, api_keys.AllNotebooks) == [o_page]
  let assert True =
    run(Some(string.uppercase(l)), 10, api_keys.OnlyNotebooks([l])) == [ada.page_id]
  // `hit` would drop O's hits from the first call anyway, so the set the
  // candidate queries search is checked on its own too.
  let assert True =
    search.searched_notebooks(api_keys.OnlyNotebooks([l]), Some(o)) == api_keys.OnlyNotebooks([])
  let assert True =
    search.searched_notebooks(api_keys.OnlyNotebooks([l]), Some(l)) == api_keys.OnlyNotebooks([l])
  let assert True =
    search.searched_notebooks(api_keys.AllNotebooks, Some(o)) == api_keys.OnlyNotebooks([o])
  let assert True =
    search.searched_notebooks(api_keys.OnlyNotebooks([l]), None) == api_keys.OnlyNotebooks([l])
  let kc = connect(url, k, None)
  let kac = connect(url, ka, None)
  let hopper = #("query", VString("Hopper"))
  let k_finds = fn() {
    let assert #(_, structured, False) = call_full(kc, "search", [hopper])
    result_notebooks(structured)
  }
  let read_field_notes = fn() {
    call(kc, "get_text", [#("notebook", VString("Field Notes")), #("page", VInt(1))])
  }
  let k_lists = fn() {
    let assert #(_, structured, False) = call_full(kc, "list_notebooks", [])
    notebook_ids(listed_notebooks(structured).0)
  }
  let list_field_notes = fn() {
    call(kc, "list_pages", [#("notebook", VString("Field Notes"))])
  }
  let nothing_widened = fn() {
    let assert #(_, structured, False) = call_full(kac, "search", [hopper])
    let assert True = list.contains(result_notebooks(structured), o)
    let assert True = list.contains(run(None, 10, api_keys.AllNotebooks), o_page)
    let assert #(_, structured, False) = call_full(kac, "list_notebooks", [])
    let assert True =
      list.contains(notebook_ids(listed_notebooks(structured).0), o)
  }
  let k_notebooks = fn() {
    let assert [_, _, notebooks, ..] =
      key_cells(simulate.read_body(web_get(app, "/settings/api-keys", session)), k_key.id)
    notebooks
  }
  let no_notebooks = fn(text) {
    let assert True = string.contains(text, "This account has no notebooks yet.")
    let assert False = string.contains(text, "Journal")
  }
  let assert [found] = k_finds()
  let assert True = found == l
  let assert [listed] = k_lists()
  let assert True = listed == l

  // 1. In the trash, L is out of reach, but the list still shows it.
  let assert 202 =
    support.call(app, http.Delete, "/v1/notebooks/" <> l, ada.token, None, []).status
  support.maintain(app, "journal")
  let assert [] = k_finds()
  let assert #(text, True) = read_field_notes()
  no_notebooks(text)
  let assert [] = k_lists()
  let assert #(text, True) = list_field_notes()
  no_notebooks(text)
  nothing_widened()
  let assert "Field Notes (in trash)" = k_notebooks()

  // 2. Restored, L is back.
  let assert 202 =
    support.call(app, http.Post, "/v1/notebooks/" <> l <> "/restore", ada.token, Some(json.object([])), []).status
  support.maintain(app, "journal")
  let assert [found] = k_finds()
  let assert True = found == l
  let assert #("Met Grace Hopper about the compiler budget", False) = read_field_notes()
  let assert [listed] = k_lists()
  let assert True = listed == l
  let assert #(_, False) = list_field_notes()
  let assert "Field Notes" = k_notebooks()

  // 3. Purged, L leaves the limit.
  let assert 202 =
    support.call(app, http.Delete, "/v1/notebooks/" <> l, ada.token, None, []).status
  support.maintain(app, "journal")
  let assert 202 =
    support.call(
      app,
      http.Post,
      "/v1/trash/purge",
      ada.token,
      Some(json.object([#("notebook_ids", json.array([l], json.string))])),
      [],
    ).status
  support.maintain(app, "journal")
  let assert 0 =
    support.sql_int(app, "select count(*)::int from notebooks where id = $1::uuid", [l])
  let assert 0 =
    support.sql_int(app, "select count(*)::int from api_key_notebooks where notebook_id = $1::uuid", [l])
  let assert "None" = k_notebooks()

  // 4. K still authenticates, and reaches nothing.
  let assert #(_, False) = call(kc, "get_me", [])
  let assert [] = k_finds()
  let assert #(text, True) = read_field_notes()
  no_notebooks(text)
  let assert [] = k_lists()
  let assert #(text, True) = list_field_notes()
  no_notebooks(text)
  nothing_widened()

  // 5. An empty limit is never every notebook.
  let assert [] = run(None, 10, api_keys.OnlyNotebooks([]))
  let assert True = run(None, 10, api_keys.AllNotebooks) == [o_page]
}

/// An older build looks keys up by the plain SHA-256 of the key, so it never
/// finds one created now, and refuses it rather than ignore its limits.
pub fn new_keys_are_hidden_from_older_builds_test() {
  let app = support.app()
  let ada = person_with_notes(app)
  let assert 0 =
    support.sql_int(
      app,
      "select count(*)::int from api_keys where key_hash = sha256(convert_to($1, 'UTF8'))",
      [ada.key],
    )
  let assert Ok(Some(_)) = api_keys.authenticate(app.ctx.db, ada.key)
}

/// A form from an older build posts only a name to the old path.
pub fn old_forms_create_no_keys_test() {
  let app = support.app()
  let subject = "keys-" <> support.random_id()
  let #(session, csrf) = web_test.sign_in(app, subject)
  let user_id =
    support.sql_str(app, "select user_id::text from identities where subject = $1", [subject])
  let notebook = support.notebook(app, support.token_for(subject, 0), "Field Notes")
  let message =
    "This form was out of date, so no key was created. Create the key again below."
  list.each(
    [
      [#("name", "Laptop")],
      [
        #("name", "Laptop"),
        #("expires_in", "30"),
        #("notebooks", "chosen"),
        #("notebook_id", notebook),
      ],
    ],
    fn(fields) {
      let reply = web_post(app, "/settings/api-keys", session, csrf, fields)
      let assert 422 = reply.status
      let assert Ok([]) = api_keys.list(app.ctx.db, user_id)
      // This build's form follows the message, keeping the name.
      let assert Ok(#(_, below)) = string.split_once(simulate.read_body(reply), message)
      let assert True = string.contains(create_form(below), "required value=\"Laptop\"")
    },
  )
}

pub fn the_create_route_checks_csrf_and_keeps_names_inert_test() {
  let app = support.app()
  let subject = "keys-" <> support.random_id()
  let #(session, csrf) = web_test.sign_in(app, subject)
  let user_id =
    support.sql_str(app, "select user_id::text from identities where subject = $1", [subject])
  let name = "<script>alert(1)</script> hx-get=\"/evil\""
  let notebook = support.notebook(app, support.token_for(subject, 0), name)
  let fields = [
    #("name", "Agent"),
    #("expires_in", "30"),
    #("notebooks", "chosen"),
    #("notebook_id", notebook),
  ]
  let post_from = fn(origin, fields) {
    simulate.request(http.Post, "/settings/api-keys/create")
    |> simulate.header("cookie", session)
    |> simulate.header("origin", origin)
    |> simulate.form_body(fields)
    |> router.handle(app, _)
  }
  let assert 403 = post_from("http://localhost:8080", fields).status
  let assert 403 = post_from("https://evil.example", [#("csrf_token", csrf), ..fields]).status
  let assert Ok([]) = api_keys.list(app.ctx.db, user_id)
  let created = web_post(app, "/settings/api-keys/create", session, csrf, fields)
  let assert 200 = created.status
  let body = simulate.read_body(created)
  let assert False = string.contains(body, "<script>alert")
  let escaped = "&lt;script&gt;alert(1)&lt;/script&gt; hx-get=&quot;/evil&quot;"
  let assert Ok([key]) = api_keys.list(app.ctx.db, user_id)
  // Inside hx-disable, in the notebook choices, the key's row and the card.
  let inside = fn(opening, closing) {
    let assert Ok(#(_, container)) = string.split_once(body, opening)
    let assert Ok(#(container, _)) = string.split_once(container, closing)
    container
  }
  let assert True =
    string.contains(inside("<div hx-disable>", "</div>"), escaped)
  let table = inside("<div class=\"table-scroll\" hx-disable>", "</table>")
  let assert True = string.contains(table, key_row(body, key.id))
  let assert True = string.contains(key_row(body, key.id), escaped)
  let assert True =
    string.contains(inside("<section class=\"card stack\" hx-disable id=\"new-key\">", "</section>"), escaped)
}

/// `access` reads the key again on every tool call, so a key revoked or
/// expired since it authenticated reaches nothing.
pub fn keys_that_vanish_lose_access_test() {
  let app = support.app()
  let url = serve(app, oauth_config(app))
  let ada = person_with_notes(app)
  let db = app.ctx.db
  let field_notes = notebook_named(app, ada, "Field Notes")
  let #(limited, _) =
    create_key(app, ada.user_id, "Limited", api_keys.Never, api_keys.OnlyNotebooks([field_notes]))
  let #(expiring, _) =
    create_key(app, ada.user_id, "Expiring", api_keys.ExpiresInDays(7), api_keys.AllNotebooks)
  let assert Ok(Some(api_keys.Access(user_id:, notebooks: api_keys.OnlyNotebooks([id])))) =
    api_keys.access(db, api_keys.KeyId(limited.id))
  let assert True = user_id == ada.user_id && id == field_notes
  let assert Ok(Some(api_keys.Access(notebooks: api_keys.AllNotebooks, ..))) =
    api_keys.access(db, api_keys.KeyId(expiring.id))
  // A revoked key, limited, leaves no notebook rows behind.
  let assert Ok(_) = api_keys.revoke(app.ctx, ada.user_id, limited.id)
  let assert 0 =
    support.sql_int(app, "select count(*)::int from api_key_notebooks where api_key_id = $1::uuid", [limited.id])
  let assert Ok(None) = api_keys.access(db, api_keys.KeyId(limited.id))
  expire(app, expiring.id)
  let assert Ok(None) = api_keys.access(db, api_keys.KeyId(expiring.id))
  // Revoked between two calls: the second never runs.
  let c = connect(url, ada.key, None)
  let assert #(_, False) = call(c, "get_me", [])
  let assert Ok(keys) = api_keys.list(db, ada.user_id)
  let assert Ok(own) = list.find(keys, fn(key: api_keys.ApiKey) { key.name == "Test agent" })
  let assert Ok(_) = api_keys.revoke(app.ctx, ada.user_id, own.id)
  let #(_, outcome) =
    client.call_tool(
      c,
      actions.CallToolRequestParams(
        name: "get_me",
        arguments: Some(dict.new()),
        task: None,
        meta: None,
      ),
    )
  let assert Error(_) = outcome
}

// Browsing notebooks and pages (libarrie#7) ---------------------------------------------

/// `get_adjacent_page`'s arguments for the page before page 2 of "Field
/// Notes", which is `person_with_notes`'s page 1.
fn adjacent_to_page_2() -> List(#(String, Value)) {
  [
    #("notebook", VString("Field Notes")),
    #("page", VInt(2)),
    #("direction", VString("previous")),
  ]
}

/// A call of each browsing tool that succeeds on `person_with_notes`'s notes.
fn browse_calls() -> List(#(String, List(#(String, Value)))) {
  [
    #("list_notebooks", []),
    #("list_pages", [#("notebook", VString("Field Notes"))]),
    #("get_adjacent_page", adjacent_to_page_2()),
  ]
}

/// A `tools/call` request body, for plain HTTP.
fn tool_call_body(name: String, arguments: List(#(String, Value))) -> String {
  json.object([
    #("jsonrpc", json.string("2.0")),
    #("id", json.int(2)),
    #("method", json.string("tools/call")),
    #(
      "params",
      json.object([
        #("name", json.string(name)),
        #("arguments", codec_value.to_json(jsonrpc.VObject(arguments))),
      ]),
    ),
  ])
  |> json.to_string
}

/// A notebook as `list_notebooks` lists it.
type ListedNotebook {
  ListedNotebook(
    id: String,
    name: String,
    page_count: Int,
    private: Bool,
    /// All its keys, sorted.
    keys: List(String),
  )
}

/// A page as `list_pages` lists it.
type ListedPage {
  ListedPage(page: Int, transcribed: Bool, keys: List(String))
}

/// What `list_pages` returned.
type PageList {
  PageList(
    notebook_id: String,
    notebook_name: String,
    private: Bool,
    /// All the notebook object's keys, sorted.
    notebook_keys: List(String),
    pages: List(ListedPage),
    next_cursor: Option(String),
  )
}

/// An object's keys, sorted.
fn sorted_keys() -> decode.Decoder(List(String)) {
  decode.dict(decode.string, decode.dynamic)
  |> decode.map(fn(all) { dict.keys(all) |> list.sort(string.compare) })
}

fn decode_structured(structured: Option(Value), decoder: decode.Decoder(a)) -> a {
  let assert Some(value) = structured
  let assert Ok(decoded) =
    json.parse(codec_value.to_json(value) |> json.to_string, decoder)
  decoded
}

/// The notebooks `list_notebooks` returned, and its `next_cursor`.
fn listed_notebooks(
  structured: Option(Value),
) -> #(List(ListedNotebook), Option(String)) {
  decode_structured(structured, {
    use notebooks <- decode.field(
      "notebooks",
      decode.list({
        use id <- decode.field("id", decode.string)
        use name <- decode.field("name", decode.string)
        use page_count <- decode.field("page_count", decode.int)
        use private <- decode.field("private", decode.bool)
        use keys <- decode.then(sorted_keys())
        decode.success(ListedNotebook(id:, name:, page_count:, private:, keys:))
      }),
    )
    // Null, never absent: absence fails this decoder.
    use next_cursor <- decode.field("next_cursor", decode.optional(decode.string))
    decode.success(#(notebooks, next_cursor))
  })
}

fn notebook_ids(notebooks: List(ListedNotebook)) -> List(String) {
  list.map(notebooks, fn(notebook) { notebook.id })
}

fn listed_pages(structured: Option(Value)) -> PageList {
  decode_structured(structured, {
    use notebook_id <- decode.subfield(["notebook", "id"], decode.string)
    use notebook_name <- decode.subfield(["notebook", "name"], decode.string)
    use private <- decode.subfield(["notebook", "private"], decode.bool)
    use notebook_keys <- decode.field("notebook", sorted_keys())
    use pages <- decode.field(
      "pages",
      decode.list({
        use page <- decode.field("page", decode.int)
        use transcribed <- decode.field("transcribed", decode.bool)
        use keys <- decode.then(sorted_keys())
        decode.success(ListedPage(page:, transcribed:, keys:))
      }),
    )
    use next_cursor <- decode.field("next_cursor", decode.optional(decode.string))
    decode.success(PageList(
      notebook_id:,
      notebook_name:,
      private:,
      notebook_keys:,
      pages:,
      next_cursor:,
    ))
  })
}

/// The notebook ID, page number and text a page read returned, and its
/// keys, sorted.
fn page_read(structured: Option(Value)) -> #(String, Int, String, List(String)) {
  decode_structured(structured, {
    use notebook_id <- decode.subfield(["notebook", "id"], decode.string)
    use page <- decode.field("page", decode.int)
    use text <- decode.field("text", decode.string)
    use keys <- decode.then(sorted_keys())
    decode.success(#(notebook_id, page, text, keys))
  })
}

fn trash_page(app: router.App, token: String, page_id: String) -> Nil {
  let assert 202 =
    support.call(app, http.Delete, "/v1/pages/" <> page_id, token, None, []).status
  Nil
}

/// Move a page under a new number, in one PATCH. Only so can it move into a
/// notebook that holds its number: `pages.update` refuses a held number with
/// 409 `page_number_conflict`.
fn move_page_as(
  app: router.App,
  token: String,
  page_id: String,
  notebook_id: String,
  number: Int,
) -> Nil {
  let detail = support.call(app, http.Get, "/v1/pages/" <> page_id, token, None, [])
  let version = support.get(detail, ["page", "version"], decode.int)
  let assert 200 =
    support.call(
      app,
      http.Patch,
      "/v1/pages/" <> page_id,
      token,
      Some(json.object([
        #("notebook_id", json.string(notebook_id)),
        #("page_number", json.int(number)),
      ])),
      [#("if-match", "\"v" <> int.to_string(version) <> "\"")],
    ).status
  Nil
}

pub fn an_agent_browses_notebooks_and_pages_test() {
  let app = support.app()
  let url = serve(app, oauth_config(app))
  // Another account's notebook, made first, so its ID sorts before Ada's.
  let bea = person_with_notes(app)
  let beas = notebook_named(app, bea, "Field Notes")
  let ada = person_with_notes(app)
  let field_notes = notebook_named(app, ada, "Field Notes")
  support.raise_limits(app, ada.token)
  let journal_text = fn(number) { "Journal page " <> int.to_string(number) }
  // Journal holds pages 1, 2, 4, 5 and 6, and page 5 goes to the trash.
  // Page 3 is never used, and Field Notes has a page 3 of its own.
  let journal = support.notebook(app, ada.token, "Journal")
  let uploaded =
    list.map([1, 2, 4, 5, 6], fn(number) {
      let #(_, page_id) =
        support.upload_page(app, ada.token, journal, number, Some(journal_text(number)), "immediate")
      #(number, page_id)
    })
  let #(_, _) =
    support.upload_page(app, ada.token, field_notes, 3, Some("Field Notes page 3"), "immediate")
  // Page 7 waits for deferred processing, so no drain transcribes it.
  let #(_, _) =
    support.upload_page(app, ada.token, journal, 7, Some(journal_text(7)), "deferred")
  // Page 8 is an upload that never completes: a placeholder that holds its
  // number but isn't a page yet.
  let assert 201 =
    support.create_upload(
      app,
      ada.token,
      support.uuid(),
      [#("notebook_id", json.string(journal)), #("page_number", json.int(8))],
      support.png(Some(journal_text(8))),
      "immediate",
      [],
    ).status
  support.drain(app)
  let assert Ok(page_5) = list.key_find(uploaded, 5)
  trash_page(app, ada.token, page_5)
  let old = support.notebook(app, ada.token, "Old")
  let assert 202 =
    support.call(app, http.Delete, "/v1/notebooks/" <> old, ada.token, None, []).status
  // Browsing changes nothing: neither notebook's row, nor any of their pages,
  // the trashed, deferred and placeholder ones included. `rfc3339` keeps
  // microseconds, so a write in the same second still shows.
  let snapshot = fn() {
    #(
      support.sql_str(
        app,
        "select string_agg(id::text || ' ' || version || ' ' || rfc3339(updated_at), ',' order by id)
         from notebooks where id in ($1::uuid, $2::uuid)",
        [journal, field_notes],
      ),
      support.sql_str(
        app,
        "select string_agg(id::text || ' ' || version || ' ' || content_version
           || ' ' || rfc3339(updated_at), ',' order by id)
         from pages where notebook_id in ($1::uuid, $2::uuid)",
        [journal, field_notes],
      ),
    )
  }
  let before = snapshot()
  let c = connect(url, ada.key, None)
  let list_notebooks = fn(arguments) {
    let assert #(_, structured, False) = call_full(c, "list_notebooks", arguments)
    listed_notebooks(structured)
  }

  // Every notebook outside the trash, in the order of GET /v1/notebooks,
  // with its ID, name, page count and privacy only. Journal's count leaves
  // out the trashed page 5 and the placeholder page 8.
  let v1_ids =
    support.call(app, http.Get, "/v1/notebooks", ada.token, None, [])
    |> support.get(["notebooks"], decode.list(decode.at(["id"], decode.string)))
  let assert True = v1_ids == [field_notes, journal]
  let assert #(listed, None) = list_notebooks([])
  let assert True = notebook_ids(listed) == v1_ids
  let assert [
    ListedNotebook(name: "Field Notes", page_count: 2, private: False, ..),
    ListedNotebook(name: "Journal", page_count: 5, private: False, ..),
  ] = listed
  let assert True =
    list.all(listed, fn(notebook) {
      notebook.keys == ["id", "name", "page_count", "private"]
    })

  // Journal's pages outside the trash, by name or ID, in number order. The
  // deferred page 7 isn't transcribed, and the placeholder page 8 isn't
  // there.
  list.each([VString("Journal"), VString(journal)], fn(notebook) {
    let assert #(_, structured, False) =
      call_full(c, "list_pages", [#("notebook", notebook)])
    let listed = listed_pages(structured)
    let assert True = listed.notebook_id == journal
    let assert PageList(
      notebook_name: "Journal",
      private: False,
      notebook_keys: ["id", "name", "private"],
      next_cursor: None,
      ..,
    ) = listed
    let assert [1, 2, 4, 6, 7] = list.map(listed.pages, fn(page) { page.page })
    let assert [True, True, True, True, False] =
      list.map(listed.pages, fn(page) { page.transcribed })
    let assert True =
      list.all(listed.pages, fn(page) { page.keys == ["page", "transcribed"] })
  })

  // One notebook at a time: each cursor is the last ID, and an empty call
  // ends the list.
  let one = #("limit", VInt(1))
  let assert #([first], Some(cursor)) = list_notebooks([one])
  let assert True = first.id == field_notes && cursor == field_notes
  let assert #([second], Some(cursor)) =
    list_notebooks([one, #("cursor", VString(cursor))])
  let assert True = second.id == journal && cursor == journal
  let assert #([], None) = list_notebooks([one, #("cursor", VString(cursor))])
  // Pages a few at a time, after a number that needn't belong to a page. The
  // placeholder page 8 would make the last call [7, 8].
  let page_list = fn(arguments) {
    let assert #(_, structured, False) =
      call_full(c, "list_pages", [#("notebook", VString("Journal")), ..arguments])
    let listed = listed_pages(structured)
    #(list.map(listed.pages, fn(page) { page.page }), listed.next_cursor)
  }
  let two = #("limit", VInt(2))
  let assert #([1, 2], Some("2")) = page_list([two])
  let assert #([4, 6], Some("6")) = page_list([two, #("cursor", VString("2"))])
  let assert #([7], None) = page_list([two, #("cursor", VString("6"))])
  let assert #([4, 6, 7], None) = page_list([#("cursor", VString("3"))])
  let assert #([1, 2, 4, 6, 7], None) = page_list([#("cursor", VString("0"))])
  let assert #([], None) = page_list([#("cursor", VString("2147483647"))])
  let assert #([1], Some("1")) = page_list([one])
  let assert #([1, 2, 4, 6, 7], None) = page_list([#("limit", VInt(100))])
  // Like `page`, `limit` and the page cursor take a number in any form.
  let assert #([1, 2], Some("2")) = page_list([#("limit", VString("2"))])
  let assert #([1, 2], Some("2")) = page_list([#("limit", jsonrpc.VFloat(2.0))])
  let assert #([4, 6], Some("6")) = page_list([two, #("cursor", VInt(2))])
  list.each([VInt(0), VInt(101), VString("many")], fn(limit) {
    let assert #(text, True) = call(c, "list_notebooks", [#("limit", limit)])
    let assert "`limit` must be a whole number from 1 to 100." = text
    let assert #(text, True) =
      call(c, "list_pages", [#("notebook", VString("Journal")), #("limit", limit)])
    let assert "`limit` must be a whole number from 1 to 100." = text
  })

  // The page before or after a number skips gaps, the trash and other
  // notebooks' pages, and the number needn't belong to a page.
  let adjacent = fn(notebook, number, direction) {
    call_full(c, "get_adjacent_page", [
      #("notebook", notebook),
      #("page", VInt(number)),
      #("direction", VString(direction)),
    ])
  }
  list.each([VString("Journal"), VString(journal)], fn(notebook) {
    let lands_on = fn(number, direction) {
      let assert #(text, structured, False) = adjacent(notebook, number, direction)
      let #(id, landed, page_text, keys) = page_read(structured)
      let assert True = id == journal
      let assert True = page_text == journal_text(landed)
      let assert ["notebook", "page", "text"] = keys
      // The text block is the structured content, so it says which page
      // this is.
      let assert True = string.contains(text, "\"page\":" <> int.to_string(landed))
      let assert True = string.contains(text, "\"text\":\"" <> page_text <> "\"")
      landed
    }
    let assert 2 = lands_on(1, "next")
    let assert 2 = lands_on(1, " Next ")
    let assert 4 = lands_on(2, "next")
    let assert 4 = lands_on(3, "next")
    let assert 6 = lands_on(4, "next")
    let assert 4 = lands_on(5, "previous")
    let assert 4 = lands_on(6, "previous")
  })
  // Page 7 isn't transcribed: the error names it, word for word as
  // `get_text`'s does, so the agent can step past it. The placeholder page 8
  // is skipped, and the largest page number is accepted.
  let not_yet = "Page 7 of \"Journal\" hasn't been transcribed yet. Try again later."
  let assert #(text, _, True) = adjacent(VString("Journal"), 6, "next")
  let assert True = text == not_yet
  let assert #(text, _, True) = adjacent(VString("Journal"), 2_147_483_647, "previous")
  let assert True = text == not_yet
  let assert #(text, True) =
    call(c, "get_text", [#("notebook", VString("Journal")), #("page", VInt(7))])
  let assert True = text == not_yet
  // Nothing before the first page or after the last.
  let assert #("\"Journal\" has no page before page 1.", _, True) =
    adjacent(VString("Journal"), 1, "previous")
  let assert #("\"Journal\" has no page after page 7.", _, True) =
    adjacent(VString("Journal"), 7, "next")
  let assert #("\"Journal\" has no page after page 100.", _, True) =
    adjacent(VString("Journal"), 100, "next")

  // Bad arguments and unknown names get `get_text`'s errors. The trashed
  // notebook isn't listed.
  let page_error = "`page` is required and must be a page number (1 or more)."
  let next = #("direction", VString("next"))
  let assert #("`notebook` is required.", True) =
    call(c, "get_adjacent_page", [#("page", VInt(1)), next])
  let assert #("`notebook` is required.", True) = call(c, "list_pages", [])
  list.each(
    [
      [],
      [#("page", VInt(0))],
      [#("page", VInt(2_147_483_648))],
      [#("page", VInt(4_294_967_297))],
    ],
    fn(page) {
      let assert #(text, True) =
        call(c, "get_adjacent_page", [#("notebook", VString("Journal")), next, ..page])
      let assert True = text == page_error
    },
  )
  let assert #(text, True) =
    call(c, "get_adjacent_page", [#("notebook", VString("Diary")), #("page", VInt(1)), next])
  let assert ["Field Notes", "Journal"] = listed_names(text)
  let assert #(text, True) = call(c, "list_pages", [#("notebook", VString("Diary"))])
  let assert ["Field Notes", "Journal"] = listed_names(text)
  // `get_text` still takes a page number in any form.
  list.each([VString("1"), jsonrpc.VFloat(1.0)], fn(page) {
    let assert #("Journal page 1", False) =
      call(c, "get_text", [#("notebook", VString("Journal")), #("page", page)])
  })
  // The new arguments have errors of their own. A notebook cursor that
  // Postgres's `uuid` cast would refuse never reaches the query.
  list.each([[], [#("direction", VString("up"))], [#("direction", VInt(1))]], fn(direction) {
    let assert #(text, True) =
      call(c, "get_adjacent_page", [#("notebook", VString("Journal")), #("page", VInt(1)), ..direction])
    let assert "`direction` must be \"previous\" or \"next\"." = text
  })
  let cursor_error =
    "`cursor` must be the `next_cursor` of an earlier call. Leave it out to start from the beginning."
  list.each([VString("not-a-uuid"), VString("urn:uuid:" <> journal), VInt(1)], fn(cursor) {
    let assert #(text, True) = call(c, "list_notebooks", [#("cursor", cursor)])
    let assert True = text == cursor_error
  })
  list.each(
    [
      VString("x"),
      VString("-1"),
      VString("2147483648"),
      VString("4294967296"),
      jsonrpc.VFloat(2.5),
    ],
    fn(cursor) {
      let assert #(text, True) =
        call(c, "list_pages", [#("notebook", VString("Journal")), #("cursor", cursor)])
      let assert True = text == cursor_error
    },
  )

  // A second "journal", empty, makes the name ambiguous.
  let journal_2 = support.notebook(app, ada.token, "journal")
  let journals = list.sort([journal, journal_2], string.compare)
  let assert #(text, True) = call(c, "list_pages", [#("notebook", VString("Journal"))])
  let assert True = listed_ids(text) == journals
  let assert #(text, _, True) = adjacent(VString("Journal"), 1, "next")
  let assert True = listed_ids(text) == journals
  // An empty notebook has no pages, and none before or after any number.
  let assert #(_, structured, False) =
    call_full(c, "list_pages", [#("notebook", VString(journal_2))])
  let assert PageList(pages: [], next_cursor: None, ..) = listed_pages(structured)
  let assert #("\"journal\" has no page after page 1.", _, True) =
    adjacent(VString(journal_2), 1, "next")
  let assert #("\"journal\" has no page before page 1.", _, True) =
    adjacent(VString(journal_2), 1, "previous")
  // A notebook in the trash doesn't exist here.
  let assert #(text, True) = call(c, "list_pages", [#("notebook", VString(old))])
  let assert ["Field Notes", "Journal", "journal"] = listed_names(text)
  // A cursor only bounds the list: one naming a notebook in the trash, or
  // another account's, hides none of Ada's and shows nothing else.
  let assert #([after_old], None) = list_notebooks([#("cursor", VString(old))])
  let assert True = after_old.id == journal_2
  let assert #(all, None) = list_notebooks([])
  let assert True = notebook_ids(all) == [field_notes, journal, journal_2]
  let assert #(after_beas, None) = list_notebooks([#("cursor", VString(beas))])
  let assert True = notebook_ids(after_beas) == notebook_ids(all)

  let assert True = snapshot() == before
}

pub fn browsing_private_notebooks_shows_no_text_test() {
  let app = support.app()
  let url = serve(app, oauth_config(app))
  let ada = person_with_notes(app)
  let db = app.ctx.db
  let account = support.account_id(app, ada.token)
  let field_notes = notebook_named(app, ada, "Field Notes")
  support.raise_limits(app, ada.token)
  // Its pages' text and its description are the owner's own.
  let journal =
    support.call(
      app,
      http.Post,
      "/v1/notebooks",
      ada.token,
      Some(json.object([
        #("name", json.string("Journal")),
        #("description", json.string("quince harvest")),
      ])),
      [],
    )
    |> support.str(["id"])
  list.each([1, 2], fn(number) {
    support.upload_page(app, ada.token, journal, number, Some("quince jam, batch " <> int.to_string(number)), "immediate")
  })
  support.drain(app)
  support.set_private(app, ada.token, journal, True)
  let #(c, info) = connect_with_info(url, ada.key, None)
  // No note content: no text, description or page image.
  let shows_no_content = fn(text) {
    list.each(["quince", "/img/", "thumbnail", "preview"], fn(content) {
      let assert False = string.contains(text, content)
    })
  }
  let notebooks_listed = fn() {
    let assert #(text, structured, False) = call_full(c, "list_notebooks", [])
    shows_no_content(text)
    listed_notebooks(structured).0
  }
  let pages_listed = fn(notebook) {
    let assert #(text, structured, False) =
      call_full(c, "list_pages", [#("notebook", notebook)])
    shows_no_content(text)
    listed_pages(structured)
  }

  // Listed and marked private, with its page count and page numbers.
  let assert [
    ListedNotebook(name: "Field Notes", private: False, ..),
    ListedNotebook(
      name: "Journal",
      page_count: 2,
      private: True,
      keys: ["id", "name", "page_count", "private"],
      ..,
    ),
  ] = notebooks_listed()
  list.each([VString("Journal"), VString(journal)], fn(notebook) {
    let assert PageList(
      private: True,
      pages: [ListedPage(1, True, _), ListedPage(2, True, _)],
      ..,
    ) = pages_listed(notebook)
  })
  let assert PageList(private: False, ..) = pages_listed(VString("Field Notes"))

  // Refused before any page lookup: `get_text`'s refusal, word for word,
  // whether or not a neighboring page exists.
  let assert #(refusal, True) =
    call(c, "get_text", [#("notebook", VString("Journal")), #("page", VInt(1))])
  let assert True = string.contains(refusal, "is a private notebook")
  shows_no_content(refusal)
  list.each([VString("Journal"), VString(journal)], fn(notebook) {
    list.each([#(1, "next"), #(2, "next"), #(1, "previous"), #(9, "previous")], fn(asked) {
      let assert #(text, True) =
        call(c, "get_adjacent_page", [
          #("notebook", notebook),
          #("page", VInt(asked.0)),
          #("direction", VString(asked.1)),
        ])
      let assert True = text == refusal
    })
  })
  // Made public, it's listed so and its pages are read. Made private again,
  // they're refused.
  let next_after_1 = [
    #("notebook", VString("Journal")),
    #("page", VInt(1)),
    #("direction", VString("next")),
  ]
  support.set_private(app, ada.token, journal, False)
  let assert [_, ListedNotebook(private: False, ..)] = notebooks_listed()
  let assert PageList(private: False, ..) = pages_listed(VString("Journal"))
  let assert #(_, structured, False) = call_full(c, "get_adjacent_page", next_after_1)
  let assert #(_, 2, "quince jam, batch 2", _) = page_read(structured)
  support.set_private(app, ada.token, journal, True)
  let assert [_, ListedNotebook(private: True, ..)] = notebooks_listed()
  let assert PageList(private: True, ..) = pages_listed(VString("Journal"))
  let assert #(text, True) = call(c, "get_adjacent_page", next_after_1)
  let assert True = text == refusal

  // The text read checks the flag again: a page found while Journal was
  // public, and read once it's private.
  support.set_private(app, ada.token, journal, False)
  let assert Ok(Some(page)) =
    pages.adjacent(db, account, journal, 0, pages.Next, within: api_keys.AllNotebooks)
  let assert True = page.notebook_id == journal && page.page_number == 1
  support.set_private(app, ada.token, journal, True)
  let assert Ok(pages.InPrivateNotebook("Journal")) =
    pages.transcript_text(db, account, page, within: api_keys.AllNotebooks)

  // The tools and the server instructions tell agents.
  let #(_, listed) = client.list_tools(c, None)
  let assert Ok(tools) = listed
  list.each(["list_notebooks", "list_pages", "get_adjacent_page"], fn(name) {
    let assert Ok(tool) = list.find(tools.tools, fn(t) { t.name == name })
    let assert Some(description) = tool.description
    let assert True = string.contains(description, "private notebooks")
  })
  list.each(
    ["`list_notebooks`", "`list_pages`", "`get_adjacent_page`", "private notebooks"],
    fn(phrase) {
      let assert True = string.contains(instructions(info), phrase)
    },
  )

  // A page found in Field Notes, then moved into Journal: as page 3, because
  // Journal holds pages 1 and 2.
  let assert Ok(Some(page)) =
    pages.adjacent(db, account, field_notes, 0, pages.Next, within: api_keys.AllNotebooks)
  let assert True = page.id == ada.page_id
  move_page_as(app, ada.token, ada.page_id, journal, 3)
  let assert Ok(pages.InPrivateNotebook("Journal")) =
    pages.transcript_text(db, account, page, within: api_keys.AllNotebooks)
}

/// The setup of `a_limited_key_sees_only_its_notebooks_test`, with Journal
/// private too.
pub fn a_limited_key_browses_only_its_notebooks_test() {
  let app = support.app()
  let url = serve(app, oauth_config(app))
  let ada = person_with_notes(app)
  let db = app.ctx.db
  let account = support.account_id(app, ada.token)
  let fn1 = notebook_named(app, ada, "Field Notes")
  support.raise_limits(app, ada.token)
  let diary = notebook_with_page(app, ada.token, "Diary", "Grace Hopper birthday surprise")
  support.set_private(app, ada.token, diary, True)
  let journal = notebook_with_page(app, ada.token, "Journal", "Grace Hopper in the journal")
  support.set_private(app, ada.token, journal, True)
  let fn2 = notebook_with_page(app, ada.token, "Field Notes", "Grace Hopper second field notes")
  support.drain(app)
  let within = api_keys.OnlyNotebooks([fn1, diary])
  let #(_, k) = create_key(app, ada.user_id, "K", api_keys.Never, within)
  let #(_, k2) =
    create_key(app, ada.user_id, "K2", api_keys.Never, api_keys.OnlyNotebooks([fn1, fn2]))
  let #(_, ka) = create_key(app, ada.user_id, "KA", api_keys.Never, api_keys.AllNotebooks)
  // Created after the keys: five notebooks, the raised limit.
  let fn3 = notebook_with_page(app, ada.token, "Field Notes", "Grace Hopper third field notes")
  support.drain(app)
  let kc = connect(url, k, None)
  let k2c = connect(url, k2, None)
  let kac = connect(url, ka, None)
  let list_notebooks = fn(c, arguments) {
    let assert #(_, structured, False) = call_full(c, "list_notebooks", arguments)
    let #(notebooks, next_cursor) = listed_notebooks(structured)
    #(notebook_ids(notebooks), next_cursor)
  }

  // Only its notebooks, in ID order, with Diary marked private. Never the
  // private Journal outside them.
  let assert #(_, structured, False) = call_full(kc, "list_notebooks", [])
  let assert #(
    [ListedNotebook(private: False, ..), ListedNotebook(private: True, ..)] as listed,
    None,
  ) = listed_notebooks(structured)
  let assert True = notebook_ids(listed) == [fn1, diary]
  // One at a time, and never another ID.
  let one = #("limit", VInt(1))
  let assert #([first], Some(cursor)) = list_notebooks(kc, [one])
  let assert True = first == fn1
  let assert #([second], Some(cursor)) =
    list_notebooks(kc, [one, #("cursor", VString(cursor))])
  let assert True = second == diary
  let assert #([], None) = list_notebooks(kc, [one, #("cursor", VString(cursor))])
  // A cursor outside the limit is only a bound. After Journal or FN3, none of
  // K's notebooks is left, where a list without the limit would give FN2 and
  // FN3. The first and last of all UUIDs hide none of them, or all; a random
  // v4 cursor could sort on either side of today's v7 IDs.
  let assert #([], None) = list_notebooks(kc, [#("cursor", VString(journal))])
  let assert #([], None) = list_notebooks(kc, [#("cursor", VString(fn3))])
  let assert #(all, None) =
    list_notebooks(kc, [#("cursor", VString("00000000-0000-4000-8000-000000000000"))])
  let assert True = all == [fn1, diary]
  let assert #([], None) =
    list_notebooks(kc, [#("cursor", VString("ffffffff-ffff-4fff-bfff-ffffffffffff"))])
  // In a 2025-11-25 session too.
  let assert #(all, None) =
    list_notebooks(connect(url, k, Some(jsonrpc.legacy_protocol_version)), [])
  let assert True = all == [fn1, diary]

  // Every other notebook seems not to exist, by name or ID, and the errors
  // list only K's notebooks. Resolution comes before the private guard, so
  // none of them says "private".
  list.each([VString("Journal"), VString(journal), VString(fn3)], fn(notebook) {
    let assert #(text, True) = call(kc, "list_pages", [#("notebook", notebook)])
    let assert ["Diary", "Field Notes"] = listed_names(text)
    let assert False = string.contains(text, "private")
    let assert #(text, True) =
      call(kc, "get_adjacent_page", [
        #("notebook", notebook),
        #("page", VInt(1)),
        #("direction", VString("previous")),
      ])
    let assert ["Diary", "Field Notes"] = listed_names(text)
    let assert False = string.contains(text, "private")
  })
  let assert #(text, True) = call(kc, "list_pages", [#("notebook", VString(journal))])
  let assert False = string.contains(text, "Journal")
  // Its "Field Notes" is FN1, not ambiguous: the others aren't there.
  let assert #(_, structured, False) =
    call_full(kc, "list_pages", [#("notebook", VString("Field Notes"))])
  let assert True = listed_pages(structured).notebook_id == fn1
  let assert #(_, structured, False) =
    call_full(kc, "get_adjacent_page", adjacent_to_page_2())
  let assert #(id, 1, "Met Grace Hopper about the compiler budget", _) =
    page_read(structured)
  let assert True = id == fn1
  // Two of K2's notebooks share the name; FN3, outside its limit, doesn't
  // count.
  let assert #(text, True) =
    call(k2c, "list_pages", [#("notebook", VString("Field Notes"))])
  let assert True = listed_ids(text) == list.sort([fn1, fn2], string.compare)
  // A notebook created later is outside a limit, not outside All notebooks.
  let assert #(all, None) = list_notebooks(kac, [])
  let assert True = all == [fn1, diary, journal, fn2, fn3]

  // Each read binds the limit itself, so a caller that skips resolution can't
  // widen it, and an empty limit reaches nothing.
  let assert Ok([]) =
    notebooks.list_within(db, account, within: api_keys.OnlyNotebooks([]), after: None, limit: 100)
  let only_fn1 = api_keys.OnlyNotebooks([fn1])
  let assert Ok([]) =
    pages.list_entries(db, account, journal, within: only_fn1, after: 0, limit: 100)
  let assert Ok(None) =
    pages.adjacent(db, account, journal, 0, pages.Next, within: only_fn1)
  let assert Ok([pages.PageEntry(1, True)]) =
    pages.list_entries(db, account, journal, within: api_keys.AllNotebooks, after: 0, limit: 100)
  let assert Ok(Some(pages.Page(page_number: 1, ..))) =
    pages.adjacent(db, account, journal, 0, pages.Next, within: api_keys.AllNotebooks)

  // A page found, then moved out of the limit before its text is read: into
  // the private Journal, as page 2, because Journal holds page 1. It's
  // answered like a missing page, which names neither Journal nor privacy.
  let assert Ok(Some(page)) =
    pages.adjacent(db, account, fn1, 2, pages.Previous, within: within)
  let assert True = page.id == ada.page_id
  move_page_as(app, ada.token, ada.page_id, journal, 2)
  let assert Ok(pages.OutsideLimit) =
    pages.transcript_text(db, account, page, within: within)
  let assert #("\"Field Notes\" has no page before page 2.", True) =
    call(kc, "get_adjacent_page", adjacent_to_page_2())
}

fn web_get(app: router.App, path: String, session: String) {
  simulate.request(http.Get, path)
  |> simulate.header("cookie", session)
  |> router.handle(app, _)
}

fn web_post(
  app: router.App,
  path: String,
  session: String,
  csrf: String,
  fields: List(#(String, String)),
) {
  simulate.request(http.Post, path)
  |> simulate.header("cookie", session)
  |> simulate.header("origin", "http://localhost:8080")
  |> simulate.form_body([#("csrf_token", csrf), ..fields])
  |> router.handle(app, _)
}
