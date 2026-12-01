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
          get:
            operationId: get-item
        /unimplemented:
          get:
            operationId: notImplementedYet
    YAML
  end

  # public ヘルパーがあってもコンパイルエラーにならない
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

  # public ヘルパー（型注釈なし）は自動で除外される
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
        /upload-raw:
          post:
            operationId: uploadRaw
        /upload-large:
          post:
            operationId: uploadLarge
            x-max-body-size: 64
        /upload-unlimited:
          post:
            operationId: uploadUnlimited
            x-max-body-size: unlimited
        /upload-swallow:
          post:
            operationId: uploadSwallow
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
    {200, "{}", req.body}
  end

  def upload_raw(req : Routewig::Request)
    raw = req.context.request.body.try(&.gets_to_end) || ""
    {200, "{}", raw}
  end

  def upload_large(req : Routewig::Request)
    {200, "{}", req.body}
  end

  def upload_unlimited(req : Routewig::Request)
    {200, "{}", req.body}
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

    # 親クラス・子クラスのハンドラが両方呼べる
    status, _, body = dispatch_http(app, "GET", "/api/parent")
    status.should eq(200)
    body.should eq(%({"from":"parent"}))

    status, _, body = dispatch_http(app, "GET", "/api/child")
    status.should eq(200)
    body.should eq(%({"from":"child"}))

    # 余剰パスは 404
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

    # 例外が発生しても on_error + after_dispatch + default_headers が効く
    status, headers, body = dispatch_http(app, "GET", "/api/boom", headers: auth_headers)
    status.should eq(500)
    headers["X-Powered-By"].should eq("Routewig")
    headers["Access-Control-Allow-Origin"].should eq("*")
    body.should eq(%({"error":"internal_server_error"}))

    # ボディ上限超過時は 413（req.body 経由・context.request.body 直接参照・Content-Length 事前チェック）
    status, _, body = dispatch_http(app, "POST", "/api/upload", body: "0123456789abcdef_too_long", headers: auth_headers)
    status.should eq(413)
    body.should eq(%({"error":"payload_too_large"}))

    status, _, body = dispatch_http(app, "POST", "/api/upload-raw", body: "0123456789abcdef_too_long", headers: auth_headers)
    status.should eq(413)
    body.should eq(%({"error":"payload_too_large"}))

    cl_headers = HTTP::Headers{"Authorization" => "Bearer token", "Content-Length" => "9999"}
    status, _, _ = dispatch_http(app, "POST", "/api/upload", body: "small", headers: cl_headers)
    status.should eq(413)

    # x-max-body-size でルート単位に上限を緩和・無制限化できる
    large_body = "a" * 32
    status, _, body = dispatch_http(app, "POST", "/api/upload-large", body: large_body, headers: auth_headers)
    status.should eq(200)
    body.should eq(large_body)

    huge_body = "b" * 128
    status, _, body = dispatch_http(app, "POST", "/api/upload-unlimited", body: huge_body, headers: auth_headers)
    status.should eq(200)
    body.should eq(huge_body)

    # ルータ全体を nil (無制限) にすることもできる
    app.max_body_size = nil
    status, _, body = dispatch_http(app, "POST", "/api/upload", body: huge_body, headers: auth_headers)
    status.should eq(200)
    body.should eq(huge_body)

    # 不正なヘッダ JSON でもフォールバックする
    status, _, body = dispatch_http(app, "GET", "/api/broken-header", headers: auth_headers)
    status.should eq(201)
    body.should eq(%({"ok":true}))
  end

  it "blocks invalid UTF-8, control characters, swallowed 413, integer overflow, and bad response headers safely" do
    app = SplitAppRouter.new

    # 1. 正規表現制約付きルートへの不正 UTF-8 (%FF) -> 500 ではなく 400
    status, _, body = dispatch_http(app, "GET", "/api/re/%FF")
    status.should eq(400)
    body.should eq(%({"error":"bad_request"}))

    # 2. 制御文字 (NUL %00) を含むパス -> 400
    status, _, body = dispatch_http(app, "GET", "/api/users/a%00b/info")
    status.should eq(400)
    body.should eq(%({"error":"bad_request"}))

    # 3. ハンドラ内で PayloadTooLargeError を rescue して握りつぶしても 413 になる
    status, _, body = dispatch_http(app, "POST", "/api/upload-swallow", body: "0123456789abcdef_too_long")
    status.should eq(413)
    body.should eq(%({"error":"payload_too_large"}))

    # 4. param_i32! の不正文字・オーバーフロー -> 500 ではなく 400
    status, _, body = dispatch_http(app, "GET", "/api/int/99999999999999")
    status.should eq(400)
    body.should eq(%({"error":"bad_request"}))

    status, _, body = dispatch_http(app, "GET", "/api/int/123")
    status.should eq(200)
    body.should eq("123")

    # 5. write_to で ArgumentError (CRLF ヘッダ) が起きても on_error 経由の JSON 500 になる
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
end
