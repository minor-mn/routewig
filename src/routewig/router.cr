require "http/server"

module Routewig
  # ルータにマウントされたコントローラ情報。
  struct MountedController
    getter controller : Controller
    getter tag : String?
    getter name : String?

    def initialize(@controller : Controller, @tag : String? = nil, @name : String? = nil)
    end
  end

  # OpenAPI の YAML を読み込み、メモリ上の最適化されたルーティングテーブルへ
  # マウントされたコントローラ（または自身）を結びつけるルータモジュール。
  module Router
    include HTTP::Handler

    macro included
      include ::HTTP::Handler
      include ::Routewig::Controller
    end

    @routewig_table : RouteTable?
    @routewig_entries : Array(RouteEntry)?
    @routewig_controllers : Array(MountedController)?
    @routewig_default_headers : Hash(String, String)?
    @routewig_unresolved : Array(String)?
    @routewig_warnings : Array(String)?
    @routewig_fallthrough : Bool?
    @routewig_max_body_size : Int64?
    @routewig_max_body_size_set : Bool?

    def route_table : RouteTable
      @routewig_table ||= RouteTable.new
    end

    def default_headers : Hash(String, String)
      @routewig_default_headers ||= {} of String => String
    end

    def unresolved_operations : Array(String)
      @routewig_unresolved ||= [] of String
    end

    def openapi_warnings : Array(String)
      @routewig_warnings ||= [] of String
    end

    def fallthrough : Bool
      @routewig_fallthrough == true
    end

    def fallthrough=(value : Bool) : Bool
      @routewig_fallthrough = value
    end

    def max_body_size : Int64?
      if @routewig_max_body_size_set
        @routewig_max_body_size
      else
        Request::DEFAULT_MAX_BODY_SIZE
      end
    end

    def max_body_size=(value : Int64?) : Int64?
      @routewig_max_body_size_set = true
      @routewig_max_body_size = value
    end

    # 初回起動時に OpenAPI YAML ファイルを読み込む。
    def load_openapi_file(path : String, base_path : String = "", strict : Bool = false) : self
      result = OpenApiParser.parse_file_with_warnings(path, base_path, strict)
      @routewig_entries = result.routes
      @routewig_warnings = result.warnings.dup
      __routewig_rebuild_table__
      self
    end

    # 初回起動時に OpenAPI YAML 文字列を読み込む。
    def load_openapi_yaml(yaml : String, base_path : String = "", strict : Bool = false) : self
      result = OpenApiParser.parse_yaml_with_warnings(yaml, base_path, strict)
      @routewig_entries = result.routes
      @routewig_warnings = result.warnings.dup
      __routewig_rebuild_table__
      self
    end

    # コントローラをルータにマウントする。
    def mount(controller : Controller, tag : String? = nil, name : String? = nil) : self
      ctrl_name = name || controller.class.name.split("::").last
      __routewig_controllers__ << MountedController.new(controller, tag, ctrl_name)
      __routewig_rebuild_table__
      self
    end

    # リクエスト処理前のフック（認証チェック等）。レスポンスを返すとハンドラをスキップする。
    def before_dispatch(req : Request)
      nil
    end

    # リクエスト処理後のフック（CORS ヘッダ付与やログ出力等）。
    def after_dispatch(req : Request, res : Response) : Response
      res
    end

    # リクエストが不正な場合の 400 レスポンス（本体側でオーバーライド可能）。
    def bad_request_response(req : Request, ex : BadRequestError? = nil) : Response
      Response.new(400, {"Content-Type" => "application/json; charset=utf-8"}, %({"error":"bad_request"}))
    end

    # ボディサイズが上限を超えた場合の 413 レスポンス（本体側でオーバーライド可能）。
    def payload_too_large_response(req : Request) : Response
      Response.new(413, {"Content-Type" => "application/json; charset=utf-8"}, %({"error":"payload_too_large"}))
    end

    # ハンドラやフック内で例外が発生した場合のフック（デフォルトは 500 JSON）。
    def on_error(req : Request, ex : Exception) : Response
      case ex
      when BadRequestError
        bad_request_response(req, ex)
      when PayloadTooLargeError
        payload_too_large_response(req)
      else
        Response.new(500, {"Content-Type" => "application/json; charset=utf-8"}, %({"error":"internal_server_error"}))
      end
    end

    # ルートが見つからない場合の 404 レスポンス（本体側でオーバーライド可能）。
    def not_found_response(req : Request) : Response
      Response.new(404, {"Content-Type" => "application/json; charset=utf-8"}, %({"error":"not_found"}))
    end

    def call(context : HTTP::Server::Context) : Nil
      req_method = context.request.method
      req_path = context.request.path
      is_head = req_method.upcase == "HEAD"

      base_req = Request.new(context, max_body_size: max_body_size)

      matched = begin
        route_table.match(req_method, req_path)
      rescue ex : Exception
        res = safe_after_dispatch(base_req, on_error(base_req, ex))
        safe_write_response(base_req, res, context.response, is_head)
        return
      end

      unless matched
        if fallthrough && @next
          call_next(context)
          return
        end
        base_req.wrap_body_io!
        res = begin
          if (limit = max_body_size) && cl_exceeded?(context.request.headers, limit)
            payload_too_large_response(base_req)
          else
            not_found_response(base_req)
          end
        rescue ex : Exception
          on_error(base_req, ex)
        end
        res = payload_too_large_response(base_req) if base_req.body_limit_exceeded?
        res = safe_after_dispatch(base_req, res)
        safe_write_response(base_req, res, context.response, is_head)
        return
      end

      entry = matched.route.entry
      effective_limit = entry.has_max_body_size? ? entry.max_body_size : max_body_size
      req = Request.new(context, matched.params, entry, max_body_size: effective_limit)

      # 第1段階: Content-Length が上限を超えていればディスパッチ前に 413 を返す
      if effective_limit && cl_exceeded?(context.request.headers, effective_limit)
        res = safe_after_dispatch(req, payload_too_large_response(req))
        safe_write_response(req, res, context.response, is_head)
        return
      end

      # 第2段階: どこからボディを読まれても制限が効くよう IO をラップする
      req.wrap_body_io!

      res = begin
        if early = before_dispatch(req)
          Response.from(early)
        else
          matched.route.handler.call(req)
        end
      rescue ex : Exception
        on_error(req, ex)
      end

      res = payload_too_large_response(req) if req.body_limit_exceeded?
      res = safe_after_dispatch(req, res)
      safe_write_response(req, res, context.response, is_head)
    end

    private def safe_after_dispatch(req : Request, res : Response) : Response
      after_dispatch(req, res)
    rescue ex : Exception
      on_error(req, ex)
    end

    private def safe_write_response(
      req : Request,
      res : Response,
      http_response : HTTP::Server::Response,
      head_request : Bool
    ) : Nil
      res.write_to(http_response, default_headers, head_request: head_request)
    rescue ex : Exception
      unless http_response.wrote_headers?
        http_response.headers.clear
        fallback = on_error(req, ex)
        fallback.write_to(http_response, default_headers, head_request: head_request)
      end
    end

    private def cl_exceeded?(headers : HTTP::Headers, limit : Int64) : Bool
      if raw = headers["Content-Length"]?
        if len = raw.strip.to_i64?
          return len > limit
        end
      end
      false
    end

    # :nodoc:
    def __routewig_controllers__ : Array(MountedController)
      @routewig_controllers ||= [] of MountedController
    end

    # :nodoc:
    def __routewig_entries__ : Array(RouteEntry)
      @routewig_entries ||= [] of RouteEntry
    end

    # :nodoc:
    def __routewig_rebuild_table__ : Nil
      new_table = RouteTable.new
      unresolved = [] of String
      warnings = openapi_warnings

      __routewig_entries__.each do |entry|
        if target = resolve_controller_for(entry)
          op_id = entry.operation_id
          handler = ->(req : Request) {
            target.__routewig_dispatch__(op_id, req) || not_found_response(req)
          }
          if warn = new_table.add(entry, handler)
            warnings << warn
          end
        else
          unresolved << entry.operation_id
        end
      end

      @routewig_unresolved = unresolved
      @routewig_table = new_table
    end

    private def resolve_controller_for(entry : RouteEntry) : Controller?
      controllers = __routewig_controllers__
      op_id = entry.operation_id

      # 1. x-controller が明示されていれば一致するコントローラを優先
      if target_name = entry.controller_name
        controllers.each do |mc|
          if mc.name == target_name && mc.controller.__routewig_has_operation?(op_id)
            return mc.controller
          end
        end
      end

      # 2. tags が一致するコントローラを優先
      unless entry.tags.empty?
        controllers.each do |mc|
          if (tag = mc.tag) && entry.tags.includes?(tag) && mc.controller.__routewig_has_operation?(op_id)
            return mc.controller
          end
        end
      end

      # 3. マウントされたコントローラを順に検索
      controllers.each do |mc|
        return mc.controller if mc.controller.__routewig_has_operation?(op_id)
      end

      # 4. ルータ自身（1クラス完結スタイル）を検索
      if self.is_a?(Controller) && self.__routewig_has_operation?(op_id)
        return self
      end

      nil
    end
  end
end
