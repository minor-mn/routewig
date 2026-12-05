require "./spec_helper"

private def dispatch_http(handler : HTTP::Handler, method : String, path : String, body : String? = nil, headers : HTTP::Headers? = nil) : Tuple(Int32, HTTP::Headers, String)
  io = IO::Memory.new
  request = HTTP::Request.new(method, path, headers: headers || HTTP::Headers.new, body: body)
  response = HTTP::Server::Response.new(io)
  context = HTTP::Server::Context.new(request, response)
  handler.call(context)
  response.close
  io.rewind
  parsed = HTTP::Client::Response.from_io(io)
  {parsed.status_code, parsed.headers, parsed.body}
end

class SingleClassApi
  include Routewig::Router

  def initialize
    load_openapi_yaml(<<-YAML)
      openapi: 3.0.3
      paths:
        /healthz:
          get:
            operationId: healthz
        /items/{id}:
          parameters:
            - name: id
              in: path
              required: true
              schema:
                type: string
          get:
            operationId: get-item
        /users/{id}:
          parameters:
            - name: id
              in: path
              required: true
              schema:
                type: string
          get:
            operationId: getUser
        /unimplemented:
          get:
            operationId: notImplementedYet
    YAML
  end

  # Public helper methods do not cause compile errors
  def format_name(name)
    "user:#{name}"
  end

  @[Routewig::Operation]
  def healthz
    {200, {"Cache-Control" => "no-store"}.to_json, %({"status":"ok"})}
  end

  def get_item(req : Routewig::Request)
    id = req.params["id"]
    {200, {"X-Item-Id" => id}.to_json, {id: id}.to_json}
  end

  def get_user(req : Routewig::Request)
    id = req.params["id"]
    {200, {"X-User" => id}, {id: id}}
  end
end

class ParentController < Routewig::BaseController
  def parent_op(req : Routewig::Request)
    {200, "{}", %({"from":"parent"})}
  end
end

class ChildController < ParentController
  def child_op(req : Routewig::Request)
    {200, "{}", %({"from":"child"})}
  end
end

class UsersController
  include Routewig::Controller

  # Untyped public helper methods are automatically excluded
  def helper_without_annotation(name)
    "ok:#{name}"
  end

  def list_users(req : Routewig::Request)
    {200, {"X-Ctrl" => "users", "Set-Cookie" => ["a=1", "b=2"]}.to_json, %(["alice","bob"])}
  end
end

class UserInfoController < Routewig::BaseController
  @[Routewig::Operation("fetchUserInfo")]
  def info(req)
    id = req.params["id"]
    {200, {"X-Ctrl" => "info"}.to_json, {id: id, info: true}.to_json}
  end
end

class SplitAppRouter
  include Routewig::Router

  property require_auth : Bool = false

  def initialize
    default_headers["X-Powered-By"] = "Routewig"
    self.max_body_size = 16_i64
    load_openapi_yaml(<<-YAML, base_path: "/api")
      paths:
        /users:
          get:
            operationId: listUsers
        /users/{id}/info:
          parameters:
            - name: id
              in: path
              required: true
              schema:
                type: string
          get:
            operationId: fetchUserInfo
        /broken-header:
          get:
            operationId: brokenHeader
        /boom:
          get:
            operationId: boom
        /upload:
          post:
            operationId: upload
            requestBody:
              required: true
              content:
                text/plain: {}
        /upload-raw:
          post:
            operationId: uploadRaw
            requestBody:
              required: true
              content:
                text/plain: {}
        /upload-large:
          post:
            operationId: uploadLarge
            x-max-body-size: 64
            requestBody:
              required: true
              content:
                text/plain: {}
        /upload-unlimited:
          post:
            operationId: uploadUnlimited
            x-max-body-size: unlimited
            requestBody:
              required: true
              content:
                text/plain: {}
        /upload-swallow:
          post:
            operationId: uploadSwallow
            requestBody:
              required: true
              content:
                text/plain: {}
        /re/{code}:
          parameters:
            - name: code
              in: path
              required: true
              schema:
                type: string
                pattern: "[a-z0-9]{4}"
          get:
            operationId: regexRoute
        /int/{id}:
          parameters:
            - name: id
              in: path
              required: true
              schema:
                type: string
          get:
            operationId: intRoute
        /bad-response-header:
          get:
            operationId: badResponseHeader
        /parent:
          get:
            operationId: parent_op
        /child:
          get:
            operationId: child_op
    YAML
    mount UsersController.new
    mount UserInfoController.new
    mount ChildController.new
  end

  def before_dispatch(req : Routewig::Request)
    if @require_auth && !req.headers["Authorization"]?
      return {401, {"Content-Type" => "application/json"}, %({"error":"unauthorized"})}
    end
    nil
  end

  def after_dispatch(req : Routewig::Request, res : Routewig::Response) : Routewig::Response
    res.set_header("Access-Control-Allow-Origin", "*")
    res
  end

  def broken_header(req : Routewig::Request)
    {201, "not-valid-json", %({"ok":true})}
  end

  def boom(req : Routewig::Request)
    raise "unexpected failure"
  end

  def upload(req : Routewig::Request)
    {200, "{}", String.new(req.file.body)}
  end

  def upload_raw(req : Routewig::Request)
    {200, "{}", String.new(req.file.body)}
  end

  def upload_large(req : Routewig::Request)
    {200, "{}", String.new(req.file.body)}
  end

  def upload_unlimited(req : Routewig::Request)
    {200, "{}", String.new(req.file.body)}
  end

  def upload_swallow(req : Routewig::Request)
    begin
      req.body
    rescue
    end
    {200, "{}", "swallowed"}
  end

  def regex_route(req : Routewig::Request)
    {200, "{}", req.params["code"]}
  end

  def int_route(req : Routewig::Request)
    id = req.param_i32!("id")
    {200, "{}", id.to_s}
  end

  def bad_response_header(req : Routewig::Request)
    {200, {"X-Bad" => "val\r\ninjected"}.to_json, "ok"}
  end
end

describe Routewig do
  it "works as a single-class router and controller with hyphenated operationId" do
    app = SingleClassApi.new
    app.unresolved_operations.should eq(["notImplementedYet"])

    status, headers, body = dispatch_http(app, "GET", "/healthz")
    status.should eq(200)
    headers["Cache-Control"].should eq("no-store")
    body.should eq(%({"status":"ok"}))

    status, headers, body = dispatch_http(app, "GET", "/items/42%20ok")
    status.should eq(200)
    headers["X-Item-Id"].should eq("42 ok")
    body.should eq(%({"id":"42 ok"}))

    status, headers, body = dispatch_http(app, "GET", "/users/alice")
    status.should eq(200)
    headers["X-User"].should eq("alice")
    headers["Content-Type"].should eq("application/json; charset=utf-8")
    body.should eq(%({"id":"alice"}))

    # HEAD falls back to GET with empty body
    status, headers, body = dispatch_http(app, "HEAD", "/healthz")
    status.should eq(200)
    headers["Cache-Control"].should eq("no-store")
    body.should eq("")
  end

  it "returns 404 for unknown or unimplemented routes" do
    app = SingleClassApi.new

    status, _, body = dispatch_http(app, "GET", "/unknown")
    status.should eq(404)
    body.should eq(%({"error":"not_found"}))

    status, _, _ = dispatch_http(app, "GET", "/unimplemented")
    status.should eq(404)
  end

  it "routes to multiple mounted controllers, inherited controllers, and multi-value headers" do
    app = SplitAppRouter.new

    status, headers, body = dispatch_http(app, "GET", "/api/users")
    status.should eq(200)
    headers["X-Ctrl"].should eq("users")
    headers["X-Powered-By"].should eq("Routewig")
    headers["Access-Control-Allow-Origin"].should eq("*")
    headers.get("Set-Cookie").should eq(["a=1", "b=2"])
    body.should eq(%(["alice","bob"]))

    status, headers, body = dispatch_http(app, "GET", "/api/users/100/info")
    status.should eq(200)
    headers["X-Ctrl"].should eq("info")
    body.should eq(%({"id":"100","info":true}))

    # Both parent and child controller handlers can be invoked
    status, _, body = dispatch_http(app, "GET", "/api/parent")
    status.should eq(200)
    body.should eq(%({"from":"parent"}))

    status, _, body = dispatch_http(app, "GET", "/api/child")
    status.should eq(200)
    body.should eq(%({"from":"child"}))

    # Extra trailing path segments return 404
    status, _, _ = dispatch_http(app, "GET", "/api/users/100/info/email")
    status.should eq(404)
  end

  it "supports before_dispatch, exception catching with after_dispatch, and body size limit" do
    app = SplitAppRouter.new
    app.require_auth = true

    status, _, body = dispatch_http(app, "GET", "/api/users")
    status.should eq(401)
    body.should eq(%({"error":"unauthorized"}))

    auth_headers = HTTP::Headers{"Authorization" => "Bearer token"}
    upload_headers = HTTP::Headers{"Authorization" => "Bearer token", "Content-Type" => "text/plain"}

    # Exceptions still apply on_error, after_dispatch, and default_headers
    status, headers, body = dispatch_http(app, "GET", "/api/boom", headers: auth_headers)
    status.should eq(500)
    headers["X-Powered-By"].should eq("Routewig")
    headers["Access-Control-Allow-Origin"].should eq("*")
    body.should eq(%({"error":"internal_server_error"}))

    # Exceeding body limit returns 413 (via req.body, direct context.request.body read, and Content-Length pre-check)
    status, _, body = dispatch_http(app, "POST", "/api/upload", body: "0123456789abcdef_too_long", headers: upload_headers)
    status.should eq(413)
    body.should eq(%({"error":"payload_too_large"}))

    status, _, body = dispatch_http(app, "POST", "/api/upload-raw", body: "0123456789abcdef_too_long", headers: upload_headers)
    status.should eq(413)
    body.should eq(%({"error":"payload_too_large"}))

    cl_headers = HTTP::Headers{"Authorization" => "Bearer token", "Content-Type" => "text/plain", "Content-Length" => "9999"}
    status, _, _ = dispatch_http(app, "POST", "/api/upload", body: "small", headers: cl_headers)
    status.should eq(413)

    # x-max-body-size can relax or remove the limit per route
    large_body = "a" * 32
    status, _, body = dispatch_http(app, "POST", "/api/upload-large", body: large_body, headers: upload_headers)
    status.should eq(200)
    body.should eq(large_body)

    huge_body = "b" * 128
    status, _, body = dispatch_http(app, "POST", "/api/upload-unlimited", body: huge_body, headers: upload_headers)
    status.should eq(200)
    body.should eq(huge_body)

    # Setting max_body_size to nil removes the limit router-wide
    app.max_body_size = nil
    status, _, body = dispatch_http(app, "POST", "/api/upload", body: huge_body, headers: upload_headers)
    status.should eq(200)
    body.should eq(huge_body)

    # Malformed header JSON falls back safely
    status, _, body = dispatch_http(app, "GET", "/api/broken-header", headers: auth_headers)
    status.should eq(201)
    body.should eq(%({"ok":true}))
  end

  it "blocks invalid UTF-8, control characters, swallowed 413, integer overflow, and bad response headers safely" do
    app = SplitAppRouter.new

    # 1. Invalid UTF-8 (%FF) on a regex-constrained route -> 400 instead of 500
    status, _, body = dispatch_http(app, "GET", "/api/re/%FF")
    status.should eq(400)
    body.should eq(%({"error":"bad_request"}))

    # 2. Path containing control character (NUL %00) -> 400
    status, _, body = dispatch_http(app, "GET", "/api/users/a%00b/info")
    status.should eq(400)
    body.should eq(%({"error":"bad_request"}))

    # 3. Swallowing PayloadTooLargeError inside a handler still results in 413
    status, _, body = dispatch_http(app, "POST", "/api/upload-swallow", body: "0123456789abcdef_too_long", headers: HTTP::Headers{"Content-Type" => "text/plain"})
    status.should eq(413)
    body.should eq(%({"error":"payload_too_large"}))

    # 4. Invalid characters or integer overflow in param_i32! -> 400 instead of 500
    status, _, body = dispatch_http(app, "GET", "/api/int/99999999999999")
    status.should eq(400)
    body.should eq(%({"error":"bad_request"}))

    status, _, body = dispatch_http(app, "GET", "/api/int/123")
    status.should eq(200)
    body.should eq("123")

    # 5. ArgumentError (CRLF header injection) during write_to falls back to JSON 500 via on_error
    status, _, body = dispatch_http(app, "GET", "/api/bad-response-header")
    status.should eq(500)
    body.should eq(%({"error":"internal_server_error"}))
  end

  it "supports fallthrough to next HTTP::Handler when enabled" do
    app = SingleClassApi.new
    app.fallthrough = true
    app.next = ->(ctx : HTTP::Server::Context) {
      ctx.response.status_code = 200
      ctx.response.print("from_next")
    }

    status, _, body = dispatch_http(app, "GET", "/static/file.txt")
    status.should eq(200)
    body.should eq("from_next")
  end

  it "supports raw Hash/NamedTuple/Nil headers and auto-JSON-serializable bodies" do
    id = "42"

    # Hash(String, String) + NamedTuple (the exact style `{200, {"X-User" => id}, {id: id}}`)
    res1 = Routewig::Response.from({200, {"X-User" => id}, {id: id}})
    res1.status.should eq(200)
    res1.headers.should eq({"X-User" => ["42"]})
    res1.body.should eq(%({"id":"42"}))

    # Mixed Hash(String, String | Array(String)) + Array
    res2 = Routewig::Response.from({200, {"X-Ctrl" => "users", "Set-Cookie" => ["a=1", "b=2"]}, ["alice", "bob"]})
    res2.headers.should eq({"X-Ctrl" => ["users"], "Set-Cookie" => ["a=1", "b=2"]})
    res2.body.should eq(%(["alice","bob"]))

    # NamedTuple headers + Hash body
    res3 = Routewig::Response.from({201, {"X-Custom": "yes", "Set-Cookie": ["c=3", "d=4"]}, {"ok" => true}})
    res3.status.should eq(201)
    res3.headers.should eq({"X-Custom" => ["yes"], "Set-Cookie" => ["c=3", "d=4"]})
    res3.body.should eq(%({"ok":true}))

    # Nil headers + Nil body (e.g. 204 No Content)
    res4 = Routewig::Response.from({204, nil, nil})
    res4.status.should eq(204)
    res4.headers.should be_empty
    res4.body.should eq("")

    # String body is kept as-is without double JSON encoding
    res5 = Routewig::Response.from({200, {"Content-Type" => "text/plain"}, "hello"})
    res5.body.should eq("hello")

    # Union types for headers and body
    maybe_headers : Hash(String, String)? = {"X-Flag" => "1"}
    maybe_body : String | NamedTuple(id: String) = {id: id}
    res6 = Routewig::Response.from({200, maybe_headers, maybe_body})
    res6.headers.should eq({"X-Flag" => ["1"]})
    res6.body.should eq(%({"id":"42"}))

    maybe_body = "plain"
    res7 = Routewig::Response.from({200, nil.as(Hash(String, String)?), maybe_body})
    res7.headers.should be_empty
    res7.body.should eq("plain")

    # 2-element tuple `{status, body}` omitting headers
    res8 = Routewig::Response.from({200, {id: id}})
    res8.status.should eq(200)
    res8.headers.should be_empty
    res8.body.should eq(%({"id":"42"}))

    res9 = Routewig::Response.from({204, nil})
    res9.status.should eq(204)
    res9.body.should eq("")
  end

  it "applies OpenAPI response headers and Content-Type automatically and lets handlers override them" do
    app = OpenApiResponseHeaderApp.new

    # 2-element tuple `{200, "pong"}` gets Cache-Control and text/plain from OpenAPI
    status, headers, body = dispatch_http(app, "GET", "/ping")
    status.should eq(200)
    headers["Content-Type"].should eq("text/plain")
    headers["Cache-Control"].should eq("no-store")
    headers["X-Powered-By"].should eq("Routewig")
    body.should eq("pong")

    # Handler explicit headers override OpenAPI defaults (case-insensitively)
    status, headers, body = dispatch_http(app, "GET", "/ping-override")
    status.should eq(200)
    headers["Content-Type"].should eq("text/html")
    headers["Cache-Control"].should eq("public, max-age=60")
    headers["X-Static"].should eq("from-spec")
    body.should eq("<h1>pong</h1>")

    # 2-element tuple `{200, {id: id}}` with JSON default
    status, headers, body = dispatch_http(app, "GET", "/echo/77")
    status.should eq(200)
    headers["Content-Type"].should eq("application/json")
    headers["X-Api-Version"].should eq("1")
    body.should eq(%({"id":"77"}))

    # Empty body (`{404, nil}`) falls back to OpenAPI JSON default body
    status, headers, body = dispatch_http(app, "GET", "/echo/missing")
    status.should eq(404)
    headers["Content-Type"].should eq("application/json")
    body.should eq(%({"message":"User not found"}))

    # Custom body is NOT overwritten by OpenAPI default body
    status, headers, body = dispatch_http(app, "GET", "/echo/custom404")
    status.should eq(404)
    headers["Content-Type"].should eq("application/json")
    body.should eq(%({"message":"Custom 404"}))

    # text/plain default body is returned as plain text without JSON quotes
    status, headers, body = dispatch_http(app, "GET", "/echo/gone")
    status.should eq(410)
    headers["Content-Type"].should eq("text/plain")
    body.should eq("User not found")

    # Top-level x-default-responses applies to unmatched 404 as well
    status, headers, body = dispatch_http(app, "GET", "/no-such-route")
    status.should eq(404)
    headers["Content-Type"].should eq("application/json")
    body.should eq(%({"error":"route_not_found"}))
  end

  it "enforces OpenAPI securitySchemes (bearer, apiKey, optional auth, scopes, fail-closed)" do
    app = SecurityDemoApp.new
    app.unresolved_security_schemes.should eq(["unregisteredAuth"])

    # 1. Public route (`security: []`) succeeds without credentials
    status, _, body = dispatch_http(app, "GET", "/healthz")
    status.should eq(200)
    body.should eq(%({"status":"ok"}))

    # 2. Protected route (inherits top-level `bearerAuth`) rejects missing/invalid token with 401 + WWW-Authenticate
    status, headers, body = dispatch_http(app, "GET", "/me")
    status.should eq(401)
    headers["WWW-Authenticate"].should eq("Bearer")
    body.should eq(%({"error":"unauthorized"}))

    bad_headers = HTTP::Headers{"Authorization" => "Bearer invalid"}
    status, headers, body = dispatch_http(app, "GET", "/me", headers: bad_headers)
    status.should eq(401)
    headers["WWW-Authenticate"].should eq("Bearer")

    # Token binding failure raises custom error -> routed to on_error
    mismatch_headers = HTTP::Headers{"Authorization" => "Bearer valid-alice", "X-Device" => "wrong"}
    status, _, body = dispatch_http(app, "GET", "/me", headers: mismatch_headers)
    status.should eq(401)
    body.should eq(%({"error":"binding_mismatch"}))

    # Valid bearer token + matching binding header -> populates typed auth & credential
    ok_headers = HTTP::Headers{"Authorization" => "Bearer valid-alice", "X-Device" => "dev1"}
    status, _, body = dispatch_http(app, "GET", "/me", headers: ok_headers)
    status.should eq(200)
    body.should eq(%({"user":"alice","scheme":"bearerAuth","token":"valid-alice"}))

    # 3. Optional auth (`security: [{}, { bearerAuth: [] }]`)
    status, _, body = dispatch_http(app, "POST", "/register/options")
    status.should eq(200)
    body.should eq(%({"user":null}))

    status, _, body = dispatch_http(app, "POST", "/register/options", headers: ok_headers)
    status.should eq(200)
    body.should eq(%({"user":"alice"}))

    status, _, _ = dispatch_http(app, "POST", "/register/options", headers: bad_headers)
    status.should eq(401)

    # 4. Internal API key scheme (`type: apiKey, in: header`)
    status, headers, _ = dispatch_http(app, "POST", "/internal/purge")
    status.should eq(401)
    headers.has_key?("WWW-Authenticate").should be_false

    internal_headers = HTTP::Headers{"X-Internal-Token" => "secret-internal"}
    status, _, body = dispatch_http(app, "POST", "/internal/purge", headers: internal_headers)
    status.should eq(200)
    body.should eq(%({"purged":true,"scheme":"internalAuth"}))

    # 5. Scopes check (`admin` scope)
    status, _, _ = dispatch_http(app, "GET", "/admin", headers: ok_headers)
    status.should eq(401)

    admin_headers = HTTP::Headers{"Authorization" => "Bearer valid-admin", "X-Device" => "dev1"}
    status, _, body = dispatch_http(app, "GET", "/admin", headers: admin_headers)
    status.should eq(200)
    body.should eq(%({"admin":"root"}))

    # 6. Unregistered security scheme fails closed with 401
    status, _, _ = dispatch_http(app, "GET", "/unregistered", headers: ok_headers)
    status.should eq(401)
  end

  it "parses, validates, and rejects unknown OpenAPI parameters and requestBody fields by default" do
    app = ParamValidationDemoApp.new
    json_headers = HTTP::Headers{"Content-Type" => "application/json"}

    # 1. Valid path/query/body with default completion and zero-value normalization
    status, _, body = dispatch_http(
      app,
      "POST",
      "/items/42?verbose=true",
      body: %({"title":"hello","count":3}),
      headers: json_headers
    )
    status.should eq(200)
    parsed = JSON.parse(body)
    parsed["id"].as_i.should eq(42)
    parsed["page"].as_i.should eq(1) # default value from OpenAPI
    parsed["verbose"].as_bool.should be_true
    parsed["title"].as_s.should eq("hello")
    parsed["count"].as_i.should eq(3)

    # 2. Invalid path type / query constraint / missing required body field -> 400
    dispatch_http(app, "POST", "/items/not-an-int", body: %({"title":"hello"}), headers: json_headers).first.should eq(400)
    dispatch_http(app, "POST", "/items/42?page=0", body: %({"title":"hello"}), headers: json_headers).first.should eq(400)
    dispatch_http(app, "POST", "/items/42?order=random", body: %({"title":"hello"}), headers: json_headers).first.should eq(400)
    dispatch_http(app, "POST", "/items/42", body: %({"count":3}), headers: json_headers).first.should eq(400)
    dispatch_http(app, "POST", "/items/42", body: %({"title":"hello","count":"bad"}), headers: json_headers).first.should eq(400)

    # 3. Unknown query or body fields are rejected with 400
    dispatch_http(app, "POST", "/items/42?extra_q=nope", body: %({"title":"hello"}), headers: json_headers).first.should eq(400)
    dispatch_http(app, "POST", "/items/42", body: %({"title":"hello","extra_b":"nope"}), headers: json_headers).first.should eq(400)
    dispatch_http(app, "POST", "/items/42?page=2", body: %({"title":"hello"}), headers: json_headers).first.should eq(200)

    # 4. Per-schema `additionalProperties: false` rejects unknown body fields
    dispatch_http(app, "POST", "/strict", body: %({"name":"ok","extra":1}), headers: json_headers).first.should eq(400)
    status, _, body = dispatch_http(app, "POST", "/strict", body: %({"name":"ok"}), headers: json_headers)
    status.should eq(200)
    JSON.parse(body)["name"].as_s.should eq("ok")
  end
end

class ParamValidationDemoApp
  include Routewig::Router

  def initialize
    load_openapi_yaml(<<-YAML)
      openapi: 3.0.3
      paths:
        /items/{id}:
          post:
            operationId: update_item
            parameters:
              - name: id
                in: path
                required: true
                schema:
                  type: integer
                  minimum: 1
              - name: page
                in: query
                schema:
                  type: integer
                  minimum: 1
                  default: 1
              - name: verbose
                in: query
                schema:
                  type: boolean
                  default: false
              - name: order
                in: query
                schema:
                  type: string
                  enum: ["asc", "desc"]
            requestBody:
              required: true
              content:
                application/json:
                  schema:
                    type: object
                    required: ["title"]
                    properties:
                      title:
                        type: string
                        minLength: 1
                        maxLength: 50
                      count:
                        type: integer
                        minimum: 0
        /strict:
          post:
            operationId: strict_create
            requestBody:
              required: true
              content:
                application/json:
                  schema:
                    type: object
                    additionalProperties: false
                    required: ["name"]
                    properties:
                      name:
                        type: string
    YAML
  end

  def update_item(req : Routewig::Request)
    {
      200,
      {
        id:        req.int("id"),
        page:      req.int("page"),
        verbose:   req.bool("verbose"),
        title:     req.str("title"),
        count:     req.int?("count"),
        keys:      req.input.keys.sort,
        body_keys: req.permitted_body.try(&.as_h?).try(&.keys.sort) || [] of String,
      },
    }
  end

  def strict_create(req : Routewig::Request)
    {200, {name: req.str("name")}}
  end
end

struct TestAuthUser
  getter name : String
  getter scopes : Array(String)

  def initialize(@name : String, @scopes : Array(String) = [] of String)
  end
end

class BindingMismatchError < Exception
end

class SecurityDemoApp
  include Routewig::Router

  def initialize
    load_openapi_yaml(<<-YAML)
      openapi: 3.0.3
      components:
        securitySchemes:
          bearerAuth:
            type: http
            scheme: bearer
            bearerFormat: JWT
          internalAuth:
            type: apiKey
            in: header
            name: X-Internal-Token
          unregisteredAuth:
            type: http
            scheme: bearer
      security:
        - bearerAuth: []
      paths:
        /healthz:
          get:
            operationId: healthz
            security: []
        /me:
          get:
            operationId: get_me
        /register/options:
          post:
            operationId: register_options
            security:
              - {}
              - bearerAuth: []
        /internal/purge:
          post:
            operationId: purge
            security:
              - internalAuth: []
        /admin:
          get:
            operationId: admin_panel
            security:
              - bearerAuth:
                  - admin
        /unregistered:
          get:
            operationId: unregistered_route
            security:
              - unregisteredAuth: []
    YAML

    register_security("bearerAuth") do |req, token, scopes|
      user = case token
             when "valid-alice"
               TestAuthUser.new("alice", ["read"])
             when "valid-admin"
               TestAuthUser.new("root", ["read", "admin"])
             else
               next nil
             end
      if req.headers["X-Device"]? != "dev1"
        raise BindingMismatchError.new("binding_mismatch")
      end
      next nil unless scopes.all? { |s| user.scopes.includes?(s) }
      user
    end

    register_security("internalAuth") do |_req, token, _scopes|
      token == "secret-internal"
    end
  end

  def on_error(req : Routewig::Request, ex : Exception) : Routewig::Response
    case ex
    when BindingMismatchError
      Routewig::Response.new(401, {"Content-Type" => "application/json; charset=utf-8"}, {error: "binding_mismatch"}.to_json)
    else
      super
    end
  end

  @[Routewig::Operation]
  def healthz
    {200, {status: "ok"}}
  end

  def get_me(req : Routewig::Request)
    user = req.auth!(TestAuthUser)
    {200, {user: user.name, scheme: req.auth_scheme, token: req.auth_credential}}
  end

  def register_options(req : Routewig::Request)
    user = req.auth?(TestAuthUser)
    {200, {user: user.try(&.name)}}
  end

  def purge(req : Routewig::Request)
    {200, {purged: true, scheme: req.auth_scheme}}
  end

  def admin_panel(req : Routewig::Request)
    user = req.auth!(TestAuthUser)
    {200, {admin: user.name}}
  end

  @[Routewig::Operation]
  def unregistered_route
    {200, {ok: true}}
  end
end

class OpenApiResponseHeaderApp
  include Routewig::Router

  def initialize
    default_headers["X-Powered-By"] = "Routewig"
    default_headers["Cache-Control"] = "private"
    load_openapi_yaml(<<-YAML)
      openapi: 3.0.3
      components:
        responses:
          GlobalNotFound:
            description: route not found
            content:
              application/json:
                schema:
                  type: object
                  default:
                    error: route_not_found
      x-default-responses:
        "404":
          $ref: "#/components/responses/GlobalNotFound"
      paths:
        /ping:
          get:
            operationId: ping
            responses:
              "200":
                description: ok
                headers:
                  Cache-Control:
                    schema:
                      type: string
                      default: no-store
                content:
                  text/plain:
                    schema:
                      type: string
        /ping-override:
          get:
            operationId: pingOverride
            responses:
              "200":
                description: ok
                headers:
                  Cache-Control:
                    schema:
                      type: string
                      default: no-store
                  X-Static:
                    schema:
                      type: string
                      default: from-spec
                content:
                  text/plain:
                    schema:
                      type: string
        /echo/{id}:
          parameters:
            - name: id
              in: path
              required: true
              schema:
                type: string
          get:
            operationId: echo
            responses:
              "200":
                description: ok
                headers:
                  X-Api-Version:
                    schema:
                      type: integer
                      default: 1
                content:
                  application/json:
                    schema:
                      type: object
              "404":
                description: not found
                content:
                  application/json:
                    schema:
                      type: object
                      properties:
                        message:
                          type: string
                          default: User not found
              "410":
                description: gone
                content:
                  text/plain:
                    schema:
                      type: string
                      default: User not found
    YAML
  end

  @[Routewig::Operation]
  def ping
    {200, "pong"}
  end

  @[Routewig::Operation]
  def ping_override
    {200, {"content-type" => "text/html", "cache-control" => "public, max-age=60"}, "<h1>pong</h1>"}
  end

  def echo(req : Routewig::Request)
    case req.params["id"]
    when "missing"
      {404, nil}
    when "custom404"
      {404, {message: "Custom 404"}}
    when "gone"
      {410, nil}
    else
      {200, {id: req.params["id"]}}
    end
  end
end
