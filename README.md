# Routewig

A lightweight, zero-dependency, OpenAPI 3.1-driven Web API router and controller framework for Crystal.

- **Zero external shard dependencies**: Uses only Crystal's standard library (`http/server`, `http/formdata`, `yaml`, `json`, `uri`).
- **Strict OpenAPI 3.1 by default**: Every route, parameter, and schema must declare explicit OpenAPI 3.1 types (`type: "string"`, `type: ["integer", "null"]`, `type: ["string", "integer"]`). Broken schemas fail fast at compile/startup time with `OpenApiParseError`, and unknown or mistyped request inputs are rejected with `400`.
- **Compile-time typed parameter structs**: `Routewig.define_params("openapi.yml")` generates a strongly-typed `struct <Operation>Params` for each operation directly from your OpenAPI YAML — no manual `req.str("...")` boilerplate or duplicated type annotations.
- **Zero-value normalization**: Omitted optional non-null parameters are automatically normalized to the zero value of their primary type (`""`, `0_i64`, `0.0`, `false`, `[] of T`, `{}`), eliminating `Nil` checks in handlers.
- **Unified binary uploads (`UploadedFile`)**: `application/octet-stream`, `image/*`, and `multipart/form-data` uploads all land in `Routewig::UploadedFile` with direct access to `name`, `body : Bytes`, and `type`.
- **In-memory optimized routing**: Static paths resolve in $O(1)$ via `Hash`, and parameterized paths resolve via a segment Trie prioritizing static segments.
- **Just `include` and return `{status, body}` or `{status, headers, body}`**: Static response headers, `Content-Type`, and default bodies are applied automatically from OpenAPI `responses`.

## Installation

Add this to your application's `shard.yml`:

```yaml
dependencies:
  routewig:
    github: minor-mn/routewig
```

## Quick Start (Single-Class Style with Compile-Time Typed Params)

```crystal
require "routewig"

class MyApi
  include Routewig::Router

  # Generates GetUserParams, ListPostsParams, etc. at compile time from OpenAPI YAML
  Routewig.define_params("openapi.yml")

  def initialize
    load_openapi_file("openapi.yml")
  end

  @[Routewig::Operation]
  def healthz
    {200, {"Cache-Control" => "no-store"}, {status: "ok"}}
  end

  def get_user(params : GetUserParams)
    # params.id is Int64 — validated and typed automatically
    {200, {"X-User" => params.id.to_s}, {id: params.id}}
  end

  def list_posts(params : ListPostsParams)
    # params.tags is Array(String) ([] of String when omitted)
    # params.limit is Int64 (0_i64 when omitted)
    # params.note is String? (nil when omitted or empty)
    {200, {tags: params.tags, limit: params.limit, note: params.note}}
  end
end

server = HTTP::Server.new([MyApi.new])
server.bind_tcp("0.0.0.0", 8080)
server.listen
```

With `openapi.yml`:

```yaml
openapi: 3.1.0
paths:
  /healthz:
    get:
      operationId: healthz
  /users/{id}:
    parameters:
      - name: id
        in: path
        required: true
        schema:
          type: integer
    get:
      operationId: getUser # matches get_user, getUser, or get-user automatically
  /posts:
    get:
      operationId: list_posts
      parameters:
        - name: tags
          in: query
          schema:
            type: array
            items:
              type: string
        - name: limit
          in: query
          schema:
            type: integer
        - name: note
          in: query
          schema:
            type: ["string", "null"]
```

> **Note on handler registration**: Public methods with `(params : SomeParams)`, `(req : Routewig::Request, params : SomeParams)`, `(req : Routewig::Request)`, or an `@[Routewig::Operation]` annotation are automatically registered as API handlers. Regular public helper methods (e.g. `def format_name(name)`) are safely ignored.

## OpenAPI 3.1 Validation, Union Types & Zero-Value Rules

Routewig follows **OpenAPI 3.1 (JSON Schema 2020-12)** strictly:

- The `openapi` field, when present, must be `3.1.x`; other versions raise `OpenApiParseError`.
- Duplicate `operationId`s and unresolvable parameter / `requestBody` `$ref`s raise `OpenApiParseError`. Use `x-handler` to route several operations to one handler; with `define_params`, they must share the same parameter definitions.
- Array parameters: repeat the key in `query` (`?ids=1&ids=2`); use comma-separated values in `path`, `header`, and `cookie` (`1,2`).
- OpenAPI 3.0 `nullable: true` is **not supported** and raises `OpenApiParseError`. Use `type: ["string", "null"]` instead.
- All path placeholders (`{id}`), parameters, array `items`, and JSON / multipart `requestBody` schemas must declare explicit `type` definitions; omissions fail fast with `OpenApiParseError`.
- Unknown query parameters, unknown JSON/multipart fields (unless `additionalProperties: true` is set on the object schema), mismatched `Content-Type`, and unexpected request bodies are rejected with `400`.
- Enforced constraints: `enum`, `const`, `pattern`, `minLength` / `maxLength`, `minimum` / `maximum`, `exclusiveMinimum` / `exclusiveMaximum`, `multipleOf`, `minItems` / `maxItems`, `uniqueItems`, and `additionalProperties` (boolean or schema). Violations are rejected with `400`.
- Request schema keywords that cannot be enforced (`allOf`, `anyOf`, `oneOf`, `not`, `if` / `then` / `else`, `patternProperties`, `minProperties`, `prefixItems`, `contains`, etc.), constraints placed next to a schema `$ref`, malformed constraint values, and invalid `pattern` regexes raise `OpenApiParseError`.
- `application/x-www-form-urlencoded` bodies are parsed and validated against their schema like JSON objects (repeat a key to send an `array`).
- `type: object` **without** `properties` is explicitly allowed as a free-form JSON object (`Hash(String, JSON::Any)`).
- Query/header/cookie parameters also support `content: { application/json: { schema: ... } }`.

### Type Mapping & Zero-Value Normalization

| OpenAPI 3.1 Schema | Crystal Type (`TypedParams`) | Value When Omitted (`required: false`) |
|---|---|---|
| `type: string` | `String` | `""` (or `default`) |
| `type: integer` | `Int64` | `0_i64` (or `default`) |
| `type: number` | `Float64` | `0.0` (or `default`) |
| `type: boolean` | `Bool` | `false` (or `default`) |
| `type: ["integer", "null"]` | `Int64?` | `nil` (or `default`) |
| `type: ["string", "integer"]` | `String \| Int64` | `""` (zero value of first type) |
| `type: array` (`items: { type: string }`) | `Array(String)` | `[] of String` |
| `type: object` (no `properties`) | `Hash(String, JSON::Any)` | `{} of String => JSON::Any` |
| `format: binary` / raw binary body | `Routewig::UploadedFile` | `nil` (if optional) |
| `array` of `format: binary` | `Array(Routewig::UploadedFile)` | `[] of Routewig::UploadedFile` |

### `required` & `null` Matrix

| `required` | `"null"` in `type` | Missing key | JSON `null` | Query / Form `""` |
|---|---|---|---|---|
| `true` | No | `400` | `400` | `400` |
| `true` | Yes | `400` | OK (`nil`) | OK (`nil`) |
| `false` | Yes | OK (`default` or `nil`) | OK (`nil`) | OK (`nil`) |
| `false` | No | OK (`default` or zero value) | `400` | `""` if `"string"` allowed, else `400` |

### Parameter Naming for `TypedParams`

When using `Routewig.define_params` / `Routewig.define_params_yaml`, parameter and property names must be valid Crystal method names (`/^[a-z_][a-z0-9_]*$/`, not a Crystal reserved keyword, and unique per operation). Invalid names fail at compile time rather than being silently renamed.

## Unified File & Binary Uploads (`UploadedFile`)

Whether a client uploads via `application/octet-stream`, `image/*`, or `multipart/form-data`, Routewig always exposes the binary payload as `Routewig::UploadedFile` (`name : String`, `body : Bytes`, `type : String`, `size : Int32`, `empty? : Bool`):

```yaml
openapi: 3.1.0
paths:
  /avatars:
    post:
      operationId: upload_avatar
      x-max-body-size: 2MB
      requestBody:
        required: true
        content:
          image/*: {}
          application/octet-stream: {}
  /mail:
    post:
      operationId: send_mail
      requestBody:
        required: true
        content:
          multipart/form-data:
            schema:
              type: object
              required: [subject]
              properties:
                subject:
                  type: string
                attachments:
                  type: array
                  items:
                    type: string
                    format: binary
```

```crystal
def upload_avatar(params : UploadAvatarParams)
  file = params.file # Routewig::UploadedFile
  {200, {name: file.name, type: file.type, size: file.size}}
end

def send_mail(params : SendMailParams)
  # params.subject is String; params.attachments is Array(Routewig::UploadedFile)
  {200, {subject: params.subject, count: params.attachments.size}}
end
```

You can also access uploaded files directly from `Routewig::Request` without `TypedParams`:
- `req.file` / `req.file?` — Single uploaded file (works for raw binary and single-file multipart)
- `req.file("icon")` / `req.file?("icon")` — Named multipart file field
- `req.files("attachments")` / `req.files` — `Array(Routewig::UploadedFile)` (empty array if none)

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
  def info(req : Routewig::Request)
    id = req.str("id")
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
- Malformed `security` definitions (e.g. a mapping instead of an array) raise `OpenApiParseError` rather than leaving the route public.
- Unregistered schemes referenced by routes fail closed with `401` and are reported via `unresolved_security_schemes`.

## Hooks, Safety & Diagnostics

Override or configure any of these in your `Router` class:

- `before_dispatch(req : Routewig::Request)` — Run authentication/validation; return a response tuple to short-circuit, or `nil` to continue.
- `after_dispatch(req : Routewig::Request, res : Routewig::Response) : Routewig::Response` — Add CORS headers, logging, etc.
- `on_error(req : Routewig::Request, ex : Exception) : Routewig::Response` — Customize error responses (defaults to `400` for `BadRequestError`, `401` for `UnauthorizedError`, `413` for `PayloadTooLargeError`, `500` otherwise). The default `500` path logs the exception to the `routewig` log source.
- `not_found_response(req : Routewig::Request) : Routewig::Response` — Customize the default `404` JSON response.
- `method_not_allowed_response(req : Routewig::Request, allowed : Array(String)) : Routewig::Response` — Customize the default `405` JSON response (path exists, method does not; sets `Allow`).
- `payload_too_large_response(req : Routewig::Request) : Routewig::Response` — Customize the default `413` JSON response.
- `max_body_size = 1_048_576_i64` — Limit request body size globally (defaults to 1 MiB; set `nil` for unlimited). Both `Content-Length` pre-check and `LimitedIO` stream counting are enforced across JSON, multipart, and raw binary uploads. Can be overridden per route in OpenAPI via `x-max-body-size` (e.g. `10485760`, `"10MB"`, or `unlimited`).
- `trusted_proxies = ["10.0.0.0/8"]` — Proxies whose headers `req.client_ip` trusts (defaults to loopback and private networks; `[]` disables). `X-Forwarded-For` is read from the right, skipping trusted hops; `X-Real-IP` is used only when `X-Forwarded-For` yields nothing. Your proxy must append to or overwrite `X-Forwarded-For`, or strip it when it only sets `X-Real-IP`.
- `fallthrough = true` — Forward unmatched requests to `call_next` instead of returning `404`.
- `unresolved_operations` / `openapi_warnings` — Inspect unmapped `operationId`s or parser warnings at startup.

## Annotations

- `@[Routewig::Operation("customOperationId")]` — Explicitly bind a method to an OpenAPI `operationId`.
- `@[Routewig::Ignore]` — Exclude a public method from being registered as an API handler.

## License

MIT
