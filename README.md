# Routewig

A lightweight, zero-dependency, OpenAPI-driven Web API router and controller framework for Crystal.

- **Zero external shard dependencies**: Uses only Crystal's standard library (`http/server`, `yaml`, `json`, `uri`).
- **OpenAPI YAML as-is**: Load an OpenAPI 3.x YAML file (or string) at startup. Missing/optional fields are tolerated gracefully (or use `strict: true` to fail fast).
- **In-memory optimized routing**: Static paths resolve in $O(1)$ via `Hash`, and parameterized/templated paths resolve via a segment Trie prioritizing static segments.
- **Just `include` and return `{status, body}` or `{status, headers, body}`**: Write handlers cleanly without boilerplate, with static response headers & `Content-Type` applied automatically from OpenAPI `responses`.
- **Safe defaults**: Unmatched routes and unimplemented operations return `404`, malformed header JSON falls back safely, and unhandled handler exceptions are caught by `on_error` so `after_dispatch` and `default_headers` still apply.

## Installation

Add this to your application's `shard.yml`:

```yaml
dependencies:
  routewig:
    github: minor-mn/routewig
```

## Quick Start (Single-Class Style)

```crystal
require "routewig"

class MyApi
  include Routewig::Router

  def initialize
    load_openapi_file("openapi.yml")
  end

  @[Routewig::Operation]
  def healthz
    {200, {"Cache-Control" => "no-store"}, {status: "ok"}}
  end

  def get_user(req : Routewig::Request)
    id = req.params["id"]
    {200, {"X-User" => id}, {id: id}}
  end
end

server = HTTP::Server.new([MyApi.new])
server.bind_tcp("0.0.0.0", 8080)
server.listen
```

With `openapi.yml`:

```yaml
openapi: 3.0.3
paths:
  /healthz:
    get:
      operationId: healthz
  /users/{id}:
    get:
      operationId: getUser # matches get_user, getUser, or get-user automatically
```

> **Note on handler registration**: For safety, only `public` methods with an explicit `req : Routewig::Request` parameter type or an `@[Routewig::Operation]` annotation are registered as API handlers. Regular public helper methods (e.g. `def format_name(name)`) are safely ignored.

## Splitting Router & Controllers

You can separate your router and controllers using `include Routewig::Controller` (or inheriting `Routewig::BaseController`):

```crystal
class UsersController
  include Routewig::Controller

  def list_users(req : Routewig::Request)
    {200, ["alice", "bob"]}
  end
end

class UserInfoController < Routewig::BaseController
  @[Routewig::Operation("fetchUserInfo")]
  def info(req)
    id = req.params["id"]
    {200, {id: id}}
  end
end

class AppRouter
  include Routewig::Router

  def initialize
    load_openapi_file("openapi.yml", base_path: "/api")
    mount UsersController.new
    mount UserInfoController.new
  end
end
```

## Handler Return Formats

Handlers can return `Routewig::Response`, a 2-element tuple `{status, body}`, or a 3-element tuple `{status, headers, body}`:

- **`status`**: `Int32`
- **`headers`** (optional — omit via `{status, body}` when no dynamic headers are needed):
  - `Hash(String, String)`, `Hash(String, Array(String))`, or `Hash(String, String | Array(String))` (e.g. `{"X-User" => id, "Set-Cookie" => ["a=1", "b=2"]}`)
  - `NamedTuple` (e.g. `{"Cache-Control": "no-store"}`)
  - `String` (JSON object string, e.g. `"{}"` or `{"Set-Cookie" => ["a=1", "b=2"]}.to_json`)
  - `Nil` (no extra headers)
- **`body`**:
  - `String` (written as-is without extra JSON encoding)
  - `Nil` (empty body, e.g. `{204, nil}`)
  - Any JSON-serializable object (`NamedTuple`, `Hash`, `Array`, `JSON::Serializable`, etc.) — automatically serialized via `.to_json`

### OpenAPI Response Headers, `Content-Type` & Default Body

When `responses.<status>` (or `<N>XX` / `default`) is defined in OpenAPI, Routewig automatically applies:
- `Content-Type` from the first media type under `responses.<status>.content`
- Default response headers from `responses.<status>.headers.<Name>.schema.default` (or `const`), including local `$ref`s under `#/components/responses` and `#/components/headers`
- Default response body when the handler returned an empty body (e.g. `{404, nil}`):
  - For `application/json` / `*+json`: serialized as JSON from `schema.default` / `schema.const` (or `schema.properties.<key>.default`)
  - For non-JSON media types (e.g. `text/plain`): written as raw text from `schema.default` / `schema.const`
  - Custom non-empty bodies returned by handlers or `on_error` are never overwritten, and `example` fields are ignored (documentation-only)
- Top-level `x-default-responses` (supporting `$ref: "#/components/responses/..."`) provides shared fallback responses across all routes as well as built-in errors (`400`, `401`, `404`, `413`, `500`)

Header precedence (highest wins): **handler / `after_dispatch` > OpenAPI `responses` > router `default_headers` > fallback `application/json; charset=utf-8`**.

## OpenAPI Security (`securitySchemes` & `security`)

Define `components.securitySchemes` and top-level / per-operation `security` in your OpenAPI YAML, then register verifiers with `register_security`:

```crystal
class AppRouter
  include Routewig::Router

  def initialize(@auth : AuthVerifier)
    load_openapi_file("openapi.yml")

    # Returning a non-nil object stores it on `req` automatically (`req.auth!(AuthenticatedUser)`).
    # Returning `false`/`nil` rejects with 401; raising a custom error routes to `on_error`.
    register_security("bearerAuth") do |req, token, scopes|
      @auth.verify_token(token, req.context.request)
    end
  end

  def get_me(req : Routewig::Request)
    user = req.auth!(AuthenticatedUser)
    {200, {id: user.id}}
  end
end
```

- Supports `type: http` (`bearer`, `basic`), `type: apiKey` (`in: header / query / cookie`), `oauth2`, `openIdConnect`.
- Supports top-level `security` inheritance, `security: []` (public routes), `security: [{}, { bearerAuth: [] }]` (optional auth), AND/OR groups, and scopes.
- Unregistered schemes referenced by routes fail closed with `401` and are reported via `unresolved_security_schemes`.

## OpenAPI Input Parameters & Strong Parameters Policy

Routewig automatically parses, type-coerces, validates, and applies defaults from OpenAPI `parameters` (`path`, `query`, `header`, `cookie`) and JSON `requestBody` schemas before dispatching to your handler (returning `400` on invalid input):

```crystal
class AppRouter
  include Routewig::Router

  def initialize
    self.unknown_param_policy = Routewig::UnknownParamPolicy::Strip # Allow | Strip | Reject
    load_openapi_file("openapi.yml")
  end

  def update_item(req : Routewig::Request)
    # Just read typed, validated values from `req`!
    id    = req.int("id")
    page  = req.int("page")     # populated with OpenAPI schema.default if omitted
    title = req.str("title")
    {200, {id: id, page: page, title: title}}
  end
end
```

- `UnknownParamPolicy::Allow` (default): Keep unknown query/body parameters as-is.
- `UnknownParamPolicy::Strip` (Rails Strong Parameters style): Drop unknown query/body parameters and expose only OpenAPI-declared fields in `req.input` and `req.permitted_body`.
- `UnknownParamPolicy::Reject`: Reject requests containing unknown query/body parameters with `400`.
- Per-schema `additionalProperties: false` / `true` overrides the router policy for that object schema.

## Hooks, Safety & Diagnostics

Override or configure any of these in your `Router` class:

- `before_dispatch(req : Routewig::Request)` — Run authentication/validation; return a response tuple to short-circuit, or `nil` to continue.
- `after_dispatch(req : Routewig::Request, res : Routewig::Response) : Routewig::Response` — Add CORS headers, logging, etc.
- `on_error(req : Routewig::Request, ex : Exception) : Routewig::Response` — Customize error responses (defaults to `413` for `PayloadTooLargeError`, `500` otherwise).
- `not_found_response(req : Routewig::Request) : Routewig::Response` — Customize the default `404` JSON response.
- `payload_too_large_response(req : Routewig::Request) : Routewig::Response` — Customize the default `413` JSON response.
- `max_body_size = 1_048_576_i64` — Limit request body size globally (defaults to 1 MiB; set `nil` for unlimited). Both `Content-Length` pre-check and `LimitedIO` stream counting are enforced even if `req.context.request.body` is read directly. Can be overridden per route in OpenAPI via `x-max-body-size` (e.g. `10485760`, `"10MB"`, or `unlimited`).
- `fallthrough = true` — Forward unmatched requests to `call_next` instead of returning `404`.
- `unresolved_operations` / `openapi_warnings` — Inspect unmapped `operationId`s or parser warnings at startup.

## Annotations

- `@[Routewig::Operation("customOperationId")]` — Explicitly bind a method (0 or 1 arg) to an OpenAPI `operationId`.
- `@[Routewig::Ignore]` — Exclude a public method from being registered as an API handler.

## License

MIT
